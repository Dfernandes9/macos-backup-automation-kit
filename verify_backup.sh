#!/bin/bash
set -euo pipefail

# Verificacao completa de integridade de todos os destinos de backup.

CONFIG_FILE="${1:-config.json}"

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

STATUS=0

check_dir() {
    local label="$1"
    local dir="$2"

    if [ -z "$dir" ]; then
        echo "[-] $label: nao configurado"
        return
    fi

    dir="${dir/#\~/$HOME}"

    if [ -d "$dir" ]; then
        local count
        count=$(find "$dir" -maxdepth 1 -not -name "." | wc -l)
        if [ "$count" -gt 0 ]; then
            echo "[OK] $label: $dir ($count itens)"
        else
            echo "[!] $label: $dir (vazio)"
            STATUS=1
        fi
    else
        echo "[X] $label: $dir (nao encontrado)"
        STATUS=1
    fi
}

echo "=== Verificacao de Backup ==="
echo "Data: $(date '+%Y-%m-%d %H:%M')"
echo ""

# Time Machine
echo "--- Time Machine ---"
if tmutil latestbackup >/dev/null 2>&1; then
    LATEST_TM=$(tmutil latestbackup)
    echo "[OK] Ultimo backup: $LATEST_TM"
else
    echo "[!] Nenhum backup Time Machine encontrado"
    STATUS=1
fi

echo ""
echo "--- Backups Locais ---"
check_dir "iCloud Backup" "$(get_cfg icloud_backup_dest)"
check_dir "iMazing Backup" "$(get_cfg imazing_backup_dir)"

echo ""
echo "--- SSD Externo ---"
SSD_MOUNT=$(get_cfg ssd_externo_mount)
[ -z "$SSD_MOUNT" ] && SSD_MOUNT="/Volumes/SSD Externo"

if [ -d "$SSD_MOUNT" ]; then
    echo "[OK] SSD montado: $SSD_MOUNT"
    check_dir "  Backups" "$SSD_MOUNT/Backups"
    check_dir "  Acervo" "$SSD_MOUNT/Acervo"
    check_dir "  Acervo/Fotos" "$SSD_MOUNT/Acervo/Fotos"
    check_dir "  Acervo/Videos" "$SSD_MOUNT/Acervo/Videos"
    check_dir "  Ingestao" "$SSD_MOUNT/Ingestao"
    check_dir "  _Sistema" "$SSD_MOUNT/_Sistema"
else
    echo "[X] SSD nao montado: $SSD_MOUNT"
    STATUS=1
fi

echo ""
echo "--- Cloud Sync (rclone) ---"
if command -v rclone &>/dev/null; then
    echo "[OK] rclone instalado: $(rclone version --check 2>/dev/null | head -1 || rclone --version 2>/dev/null | head -1)"
    for remote in onedrive gdrive dropbox; do
        if rclone listremotes 2>/dev/null | grep -q "^${remote}:"; then
            echo "[OK] Remote configurado: $remote"
        else
            echo "[!] Remote nao configurado: $remote"
        fi
    done
else
    echo "[!] rclone nao instalado"
    STATUS=1
fi

echo ""
echo "--- Email ---"
check_dir "Email Backup (Maildir)" "$HOME/Mail"
if command -v mbsync &>/dev/null; then
    echo "[OK] mbsync instalado"
else
    echo "[!] mbsync nao instalado (brew install isync)"
fi

echo ""
echo "--- Disco Interno ---"
if command -v df &>/dev/null; then
    FREE_KB=$(df -k "$HOME" | awk 'NR==2{print $4}')
    FREE_GB=$(( FREE_KB / 1048576 ))
    TARGET_GB=$(get_cfg free_space_target_gb)
    [ -z "$TARGET_GB" ] && TARGET_GB=30
    if [ "$FREE_GB" -ge "$TARGET_GB" ]; then
        echo "[OK] Espaco livre: ${FREE_GB}GB (meta: ${TARGET_GB}GB)"
    else
        echo "[!] Espaco livre: ${FREE_GB}GB (abaixo da meta de ${TARGET_GB}GB)"
        STATUS=1
    fi
fi

echo ""
if [ "$STATUS" -eq 0 ]; then
    echo "=== TODOS OS VERIFICACOES OK ==="
else
    echo "=== ATENCAO: Alguns itens precisam de atencao ==="
fi

echo "Verificacao concluida."
