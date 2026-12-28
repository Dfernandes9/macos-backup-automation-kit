#!/bin/bash
set -euo pipefail

# Backup de email: Gmail, Hotmail/Outlook, fernandes.host
# Metodos: mbsync (IMAP local), Google Takeout (manual), Outlook export
#
# DRY_RUN=1 por padrao.

CONFIG_FILE="${1:-config.json}"
DRY_RUN="${DRY_RUN:-1}"

JOURNAL_DIR="$HOME/_Sistema/Journal"
mkdir -p "$JOURNAL_DIR"
LOG_FILE="$JOURNAL_DIR/email-backup-$(date +%Y%m%d-%H%M%S).log"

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

BACKUP_BASE=$(get_cfg "email_backup_dir")
[ -z "$BACKUP_BASE" ] && BACKUP_BASE="$HOME/_Sistema/Email-Backup"

log "=== Backup de Email ==="
log "Destino base: $BACKUP_BASE"

setup_mbsync() {
    local mbsyncrc="$HOME/.mbsyncrc"

    if [ -f "$mbsyncrc" ]; then
        log "mbsyncrc ja existe em $mbsyncrc"
        return 0
    fi

    log "Gerando template mbsyncrc..."

    if [ "$DRY_RUN" = "1" ]; then
        log "[SIMULACAO] Geraria $mbsyncrc"
        return 0
    fi

    cat > "$mbsyncrc" << 'MBSYNC'
# Gmail — App Password via Keychain
IMAPAccount gmail
Host imap.gmail.com
Port 993
User GMAIL_USER@gmail.com
PassCmd "security find-generic-password -s mbsync-gmail -a GMAIL_USER@gmail.com -w"
SSLType IMAPS
AuthMechs LOGIN

IMAPStore gmail-remote
Account gmail

MaildirStore gmail-local
Subfolders Verbatim
Path ~/Mail/Gmail/
Inbox ~/Mail/Gmail/Inbox

Channel gmail
Far :gmail-remote:
Near :gmail-local:
Patterns *
Create Both
Expunge None
SyncState *

# fernandes.host — IMAP
IMAPAccount fernandes
Host mail.fernandes.host
Port 993
User USER@fernandes.host
PassCmd "security find-generic-password -s mbsync-fernandes -a USER@fernandes.host -w"
SSLType IMAPS

IMAPStore fernandes-remote
Account fernandes

MaildirStore fernandes-local
Subfolders Verbatim
Path ~/Mail/Fernandes/
Inbox ~/Mail/Fernandes/Inbox

Channel fernandes
Far :fernandes-remote:
Near :fernandes-local:
Patterns *
Create Both
Expunge None
SyncState *
MBSYNC

    log "Template mbsyncrc gerado em $mbsyncrc"
    log "IMPORTANTE: edite $mbsyncrc com seus dados reais e configure App Passwords no Keychain."
}

run_mbsync() {
    if ! command -v mbsync &>/dev/null; then
        log "mbsync nao instalado. Instale com: brew install isync"
        return 0
    fi

    if [ ! -f "$HOME/.mbsyncrc" ]; then
        log "mbsyncrc nao encontrado. Execute setup_mbsync primeiro."
        setup_mbsync
        return 0
    fi

    mkdir -p "$HOME/Mail/Gmail" "$HOME/Mail/Fernandes"

    if [ "$DRY_RUN" = "1" ]; then
        log "[SIMULACAO] Executaria: mbsync -a"
        return 0
    fi

    log "Executando mbsync (todas as contas)..."
    mbsync -a 2>&1 | tee -a "$LOG_FILE" || log "AVISO: mbsync retornou erro"

    log "Copiando Maildir para backup..."
    if [ -d "$HOME/Mail" ]; then
        rsync -av "$HOME/Mail/" "$BACKUP_BASE/Maildir/" 2>&1 | tee -a "$LOG_FILE"
    fi
}

check_takeout() {
    log "=== Google Takeout ==="
    local takeout_dir="$HOME/Downloads"
    local found=0

    for f in "$takeout_dir"/takeout-*.zip "$takeout_dir"/Takeout/ ; do
        if [ -e "$f" ]; then
            log "Takeout encontrado: $f"
            found=1
        fi
    done

    if [ "$found" = "0" ]; then
        log "Nenhum Google Takeout encontrado em Downloads/."
        log "Para exportar: https://takeout.google.com → selecione Gmail → exportar"
    fi
}

check_outlook_export() {
    log "=== Outlook/Hotmail Export ==="
    log "Para exportar Hotmail/Outlook:"
    log "  1. Outlook.com → Configuracoes → Exibir todas as configuracoes"
    log "  2. Geral → Privacidade e dados → Exportar caixa de correio"
    log "  3. Salvar .pst em $BACKUP_BASE/Outlook/"
    mkdir -p "$BACKUP_BASE/Outlook"

    if ls "$BACKUP_BASE/Outlook/"*.pst 1>/dev/null 2>&1; then
        log "Arquivos .pst encontrados em $BACKUP_BASE/Outlook/"
    fi
}

log "Inicio do backup de email"

setup_mbsync
run_mbsync
check_takeout
check_outlook_export

log "Backup de email concluido. Log: $LOG_FILE"
