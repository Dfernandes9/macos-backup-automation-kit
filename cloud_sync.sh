#!/bin/bash
set -euo pipefail

# Sincronizacao cruzada de nuvem via rclone.
# iCloud Drive → OneDrive (espelho unidirecional)
# iCloud Drive → Google Drive (espelho unidirecional, exclui RIONEST)
# SSD Externo Acervo → Dropbox (midia: fotos e videos)
#
# DRY_RUN=1 por padrao (simulacao). DRY_RUN=0 para executar de verdade.

CONFIG_FILE="${1:-config.json}"
DRY_RUN="${DRY_RUN:-1}"
TARGET="${2:-all}"  # all | onedrive | gdrive | dropbox

JOURNAL_DIR="$HOME/_Sistema/Journal"
mkdir -p "$JOURNAL_DIR"
LOG_FILE="$JOURNAL_DIR/cloud-sync-$(date +%Y%m%d-%H%M%S).log"

log() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$LOG_FILE"; }

get_cfg() {
    python3 -c "
import json, sys
cfg = json.load(open('$CONFIG_FILE'))
keys = sys.argv[1].split('.')
v = cfg
for k in keys:
    v = v.get(k, '')
    if not v: break
print(v if isinstance(v, str) else '')
" "$1"
}

if ! command -v rclone &>/dev/null; then
    log "ERRO: rclone nao instalado. Execute rclone-setup.sh primeiro."
    exit 1
fi

ICLOUD_DIR=$(get_cfg "icloud_source_dir")
[ -z "$ICLOUD_DIR" ] && ICLOUD_DIR="$HOME/Library/Mobile Documents/com~apple~CloudDocs"

RCLONE_FLAGS="--verbose --transfers 4 --checkers 8 --contimeout 60s --timeout 300s --retries 3 --low-level-retries 10"

if [ "$DRY_RUN" = "1" ]; then
    RCLONE_FLAGS="$RCLONE_FLAGS --dry-run"
    log "MODO SIMULACAO (DRY_RUN=1). Nenhum arquivo sera copiado."
fi

EXCLUDES_BASE="--exclude .DS_Store --exclude .Trash/** --exclude *.photoslibrary/** --exclude .*.icloud"

sync_onedrive() {
    log "=== iCloud → OneDrive ==="
    local remote
    remote=$(get_cfg "rclone_remotes.onedrive")
    [ -z "$remote" ] && remote="onedrive"

    local excludes="$EXCLUDES_BASE --exclude *.mov --exclude *.mp4 --exclude *.avi --exclude *.mkv"

    log "Fonte: $ICLOUD_DIR"
    log "Destino: ${remote}:iCloud-Mirror/"

    rclone sync "$ICLOUD_DIR" "${remote}:iCloud-Mirror/" \
        $RCLONE_FLAGS $excludes \
        --log-file="$LOG_FILE" --log-level INFO 2>&1 | tee -a "$LOG_FILE" || true

    log "OneDrive sync concluido."
}

sync_gdrive() {
    log "=== iCloud → Google Drive ==="
    local remote
    remote=$(get_cfg "rclone_remotes.gdrive")
    [ -z "$remote" ] && remote="gdrive"

    local excludes="$EXCLUDES_BASE --exclude RIONEST/** --exclude *.mov --exclude *.mp4 --exclude *.avi --exclude *.mkv"

    log "Fonte: $ICLOUD_DIR"
    log "Destino: ${remote}:iCloud-Mirror/"

    rclone sync "$ICLOUD_DIR" "${remote}:iCloud-Mirror/" \
        $RCLONE_FLAGS $excludes \
        --log-file="$LOG_FILE" --log-level INFO 2>&1 | tee -a "$LOG_FILE" || true

    log "Google Drive sync concluido."
}

sync_dropbox() {
    log "=== SSD Externo Acervo → Dropbox ==="
    local remote
    remote=$(get_cfg "rclone_remotes.dropbox")
    [ -z "$remote" ] && remote="dropbox"

    local ssd_path
    ssd_path=$(get_cfg "ssd_externo_mount")
    [ -z "$ssd_path" ] && ssd_path="/Volumes/SSD Externo"

    if [ ! -d "$ssd_path/Acervo" ]; then
        log "AVISO: SSD Externo nao montado ou Acervo/ nao encontrado em $ssd_path"
        return 0
    fi

    for media_type in Videos Fotos; do
        local src="$ssd_path/Acervo/$media_type"
        if [ -d "$src" ]; then
            log "Sincronizando $media_type para Dropbox..."
            rclone sync "$src" "${remote}:Acervo/$media_type/" \
                $RCLONE_FLAGS --exclude .DS_Store \
                --log-file="$LOG_FILE" --log-level INFO 2>&1 | tee -a "$LOG_FILE" || true
        else
            log "AVISO: $src nao encontrado, pulando."
        fi
    done

    log "Dropbox sync concluido."
}

log "Inicio da sincronizacao de nuvem — alvo: $TARGET"

case "$TARGET" in
    all)
        sync_onedrive
        sync_gdrive
        sync_dropbox
        ;;
    onedrive)  sync_onedrive ;;
    gdrive)    sync_gdrive ;;
    dropbox)   sync_dropbox ;;
    *)
        log "Alvo desconhecido: $TARGET (use: all, onedrive, gdrive, dropbox)"
        exit 1
        ;;
esac

log "Sincronizacao completa. Log: $LOG_FILE"
