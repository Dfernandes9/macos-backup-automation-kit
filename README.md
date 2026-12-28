# macOS Backup Automation Kit

Automacao completa de backup: Time Machine, iCloud, iMazing, SSD Externo, sincronizacao de nuvem (OneDrive, Google Drive, Dropbox) e email.

## Arquitetura

```
Mac local → SSD Externo (cofre primario)
         → Time Machine (versionamento)
         → iMazing (iOS devices)

iCloud Drive → OneDrive (espelho via rclone)
            → Google Drive (espelho via rclone)

SSD Externo/Acervo → Dropbox (midia em circulacao via rclone)

Email (Gmail, Hotmail, fernandes.host) → Maildir local → SSD
```

## Scripts

| Script                 | Funcao                                            |
|------------------------|---------------------------------------------------|
| `run_backup.sh`        | Orquestrador mestre — executa todos os modulos    |
| `time_machine_backup.sh` | Configura e dispara Time Machine               |
| `icloud_consolidate.sh`  | Consolida iCloud Drive para backup local        |
| `imazing_backup.sh`   | Backup de iOS via iMazing CLI                     |
| `ssd_backup.sh`       | Estrutura e sincroniza para SSD Externo           |
| `cloud_sync.sh`       | Sincronizacao rclone: OneDrive, GDrive, Dropbox   |
| `email_backup.sh`     | Backup de email via mbsync + guia Takeout/Outlook |
| `dedup_check.sh`      | Verificacao de duplicatas por SHA-256             |
| `verify_backup.sh`    | Verificacao de integridade de todos os destinos   |

## QuickStart

```bash
# 1. Clonar e configurar
git clone https://github.com/Dfernandes9/macos-backup-automation-kit.git
cd macos-backup-automation-kit
cp config.sample.json config.json
nano config.json

# 2. Tornar executavel
chmod +x *.sh

# 3. Executar tudo (modo simulacao por padrao)
./run_backup.sh config.json

# 4. Executar modulos individuais
./run_backup.sh config.json local    # Time Machine + iCloud + iMazing
./run_backup.sh config.json cloud    # rclone sync
./run_backup.sh config.json email    # backup de email
./run_backup.sh config.json ssd      # SSD Externo
./run_backup.sh config.json verify   # verificacao

# 5. Executar de verdade (sem simulacao)
DRY_RUN=0 ./run_backup.sh config.json

# 6. Verificar duplicatas
./dedup_check.sh /Volumes/SSD\ Externo/Acervo
```

## Configuracao

Editar `config.json` (baseado em `config.sample.json`):

| Campo                   | Descricao                                |
|-------------------------|------------------------------------------|
| `time_machine_destination` | Volume de destino do Time Machine     |
| `icloud_backup_dest`    | Destino local do backup iCloud           |
| `imazing_backup_dir`    | Diretorio de backups iMazing             |
| `ssd_externo_mount`     | Ponto de montagem do SSD Externo         |
| `rclone_remotes`        | Nomes dos remotes rclone configurados    |
| `email_backup_dir`      | Destino do backup de email               |
| `free_space_target_gb`  | Meta de espaco livre no disco interno    |
| `dropbox_media_path`    | Pasta raiz de midia no Dropbox           |
| `hash_index_path`       | Indice SHA-256 do acervo (para dedup)    |
| `google_takeout_staging`| Pasta de staging do Google Takeout        |

## SSD Externo — Estrutura de 4 Pilares

```
SSD Externo/
  Backups/          TimeMachine/, iMazing/, Snapshots/
  Acervo/           Fotos/, Videos/, Documentos/, Musica/
  Ingestao/         area de entrada para triagem
  _Sistema/         Journal/, Checksums/
  _QUARENTENA/      arquivos movidos (nunca apagados por scripts)
```

## Regras

1. **DRY_RUN=1 por padrao** — tudo simula antes de executar
2. **Nada e apagado** — scripts movem para _QUARENTENA
3. **Journal reversivel** — toda operacao gera log
4. **Deduplicacao por SHA-256** — merge em pasta unica
5. **Nao separar por maquina** — um acervo so
6. **Credenciais no Keychain** — nunca no codigo

## Dependencias

- macOS (Tahoe ou superior)
- python3 (incluido no macOS)
- [rclone](https://rclone.org/) — `brew install rclone` (para sync de nuvem)
- [isync/mbsync](https://isync.sourceforge.io/) — `brew install isync` (para email)
- [iMazing CLI](https://imazing.com/cli) (para backup iOS)

## Scheduling (launchd)

Editar `com.macos.backupautomation.plist` e copiar para `~/Library/LaunchAgents/`:

```bash
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.macos.backupautomation.plist
launchctl kickstart -k gui/$(id -u)/com.macos.backupautomation
```

## Projetos Relacionados

- [Mac-iCloud-Developer-System](https://github.com/Dfernandes9/Mac-iCloud-Developer-System) — arquitetura e scripts de sincronizacao do ecossistema de nuvem

## Forense WhatsApp (iOS)

Kit de extração e recuperação do `ChatStorage.sqlite` a partir de backups iPhone: [`forensics/whatsapp/`](forensics/whatsapp/README.md).
