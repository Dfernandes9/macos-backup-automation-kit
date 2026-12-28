#!/bin/bash
set -euo pipefail

# Backup para SSD Externo — estrutura de 4 pilares.
# Garante estrutura do SSD, sincroniza dados locais e gera journal.
#
# Estrutura do SSD Externo:
#   Backups/     — Time Machine, iMazing, snapshots
#   Acervo/      — Fotos, Videos, Documentos, Musica (unico, deduplicado)
#   Ingestao/    — area de entrada para triagem
#   _Sistema/    — Journal, logs, checksums
#
# DRY_RUN=1 por padrao.

CONFIG_FILE="${1:-config.json}"
DRY_RUN="${DRY_RUN:-1}"

JOURNAL_DIR="$HOME/_Sistema/Journal"
mkdir -p "$JOURNAL_DIR"
LOG_FILE="$JOURNAL_DIR/ssd-backup-$(date +%Y%m%d-%H%M%S).log"

log() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$LOG_FILE"; }

get_cfg() {
    python3 -c "
import json, sys
cfg = json.load(open('$CONFIG_FILE'))
keys = sys.argv[1].split('.')
v = cfg
for k in keys:
    if isinstance(v, dict):
        v = v.get(k, '')
    else:
        v = ''
        break
    if not v: break
print(v if isinstance(v, str) else '')
" "$1"
}

SSD_MOUNT=$(get_cfg "ssd_externo_mount")
[ -z "$SSD_MOUNT" ] && SSD_MOUNT="/Volumes/SSD Externo"

if [ ! -d "$SSD_MOUNT" ]; then
    log "ERRO: SSD Externo nao montado em $SSD_MOUNT"
    log "Conecte o SSD e tente novamente."
    exit 1
fi

log "=== Backup para SSD Externo ==="
log "Montado em: $SSD_MOUNT"

ensure_structure() {
    log "Verificando estrutura de 4 pilares..."
    local dirs=(
        "Backups"
        "Backups/TimeMachine"
        "Backups/iMazing"
        "Backups/Snapshots"
        "Acervo"
        "Acervo/Fotos"
        "Acervo/Videos"
        "Acervo/Documentos"
        "Acervo/Musica"
        "Ingestao"
        "_Sistema"
        "_Sistema/Journal"
        "_Sistema/Checksums"
        "_QUARENTENA"
    )

    for d in "${dirs[@]}"; do
        if [ ! -d "$SSD_MOUNT/$d" ]; then
            if [ "$DRY_RUN" = "1" ]; then
                log "[SIMULACAO] Criaria: $SSD_MOUNT/$d"
            else
                mkdir -p "$SSD_MOUNT/$d"
                log "Criado: $d"
            fi
        fi
    done
    log "Estrutura verificada."
}

sync_documents() {
    log "Sincronizando Documentos do Mac para SSD..."
    local src="$HOME/Documents"
    local dest="$SSD_MOUNT/Acervo/Documentos"

    if [ ! -d "$src" ]; then
        log "AVISO: ~/Documents nao encontrado"
        return 0
    fi

    local rsync_flags="-av --exclude .DS_Store --exclude .Trash --exclude '*.photoslibrary'"
    if [ "$DRY_RUN" = "1" ]; then
        rsync_flags="$rsync_flags --dry-run"
    fi

    rsync $rsync_flags "$src/" "$dest/" 2>&1 | tee -a "$LOG_FILE" || true
    log "Documentos sincronizados."
}

sync_photos() {
    log "Verificando fotos para sincronizar..."
    local photos_export="$HOME/Pictures/PhotosExport"

    if [ -d "$photos_export" ]; then
        local dest="$SSD_MOUNT/Acervo/Fotos"
        local rsync_flags="-av --exclude .DS_Store"
        if [ "$DRY_RUN" = "1" ]; then
            rsync_flags="$rsync_flags --dry-run"
        fi

        rsync $rsync_flags "$photos_export/" "$dest/" 2>&1 | tee -a "$LOG_FILE" || true
        log "Fotos exportadas sincronizadas."
    else
        log "Nenhum export de fotos encontrado em ~/Pictures/PhotosExport"
        log "Use Photos.app → File → Export para exportar fotos antes de sincronizar."
    fi
}

generate_checksum_log() {
    log "Gerando checksums do Acervo..."
    local checksum_file="$SSD_MOUNT/_Sistema/Checksums/acervo-$(date +%Y%m%d).sha256"

    if [ "$DRY_RUN" = "1" ]; then
        log "[SIMULACAO] Geraria checksums em $checksum_file"
        return 0
    fi

    find "$SSD_MOUNT/Acervo" -type f -not -name ".DS_Store" -exec shasum -a 256 {} \; > "$checksum_file" 2>/dev/null || true
    local count
    count=$(wc -l < "$checksum_file" 2>/dev/null || echo 0)
    log "Checksums gerados: $count arquivos → $checksum_file"
}

ensure_structure
sync_documents
sync_photos
generate_checksum_log

log "Backup SSD Externo concluido. Log: $LOG_FILE"
