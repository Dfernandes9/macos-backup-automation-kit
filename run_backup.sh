#!/bin/bash
set -euo pipefail

# Orquestrador mestre de backup.
# Executa todos os modulos na ordem correta.
# Uso: ./run_backup.sh [config.json] [modulo]
# Modulos: all (padrao), local, cloud, email, ssd, verify

CONFIG_FILE="${1:-config.json}"
MODULE="${2:-all}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

run_module() {
    local name="$1"
    local script="$2"
    shift 2

    if [ -f "$SCRIPT_DIR/$script" ]; then
        echo ""
        echo "=========================================="
        echo "  $name"
        echo "=========================================="
        bash "$SCRIPT_DIR/$script" "$@" || echo "AVISO: $name retornou erro."
    else
        echo "AVISO: $script nao encontrado, pulando $name."
    fi
}

case "$MODULE" in
    all)
        run_module "Time Machine Backup"      time_machine_backup.sh "$CONFIG_FILE"
        run_module "iCloud Consolidation"      icloud_consolidate.sh  "$CONFIG_FILE"
        run_module "iMazing Backup"            imazing_backup.sh      "$CONFIG_FILE"
        run_module "SSD Externo Backup"        ssd_backup.sh          "$CONFIG_FILE"
        run_module "Cloud Sync (rclone)"       cloud_sync.sh          "$CONFIG_FILE"
        run_module "Email Backup"              email_backup.sh        "$CONFIG_FILE"
        run_module "Verificacao"               verify_backup.sh       "$CONFIG_FILE"
        ;;
    local)
        run_module "Time Machine Backup"      time_machine_backup.sh "$CONFIG_FILE"
        run_module "iCloud Consolidation"      icloud_consolidate.sh  "$CONFIG_FILE"
        run_module "iMazing Backup"            imazing_backup.sh      "$CONFIG_FILE"
        ;;
    cloud)
        run_module "Cloud Sync (rclone)"       cloud_sync.sh          "$CONFIG_FILE"
        ;;
    email)
        run_module "Email Backup"              email_backup.sh        "$CONFIG_FILE"
        ;;
    ssd)
        run_module "SSD Externo Backup"        ssd_backup.sh          "$CONFIG_FILE"
        ;;
    verify)
        run_module "Verificacao"               verify_backup.sh       "$CONFIG_FILE"
        ;;
    *)
        echo "Modulo desconhecido: $MODULE"
        echo "Uso: $0 [config.json] [all|local|cloud|email|ssd|verify]"
        exit 1
        ;;
esac

echo ""
echo "=========================================="
echo "  Backup concluido — $(date '+%Y-%m-%d %H:%M')"
echo "=========================================="
