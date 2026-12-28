# WhatsApp iOS — kit forense do ChatStorage.sqlite

| Arquivo | Função |
|---|---|
| `wa_carve.py` | Recupera registros apagados (freelist, área não alocada, freeblocks, frames do WAL) e decodifica recibos de entrega/leitura |
| `whatsapp_forensics.sql` | Esquema, threads, mídia → backup, status de entrega, vestígios de exclusão, chamadas |

## Ordem de execução

1. Localize no backup (Finder/iTunes, sem criptografia ou já decifrado):
   - `7c/7c7fba66680ef796b916b067077cc246adacf01d` → ChatStorage.sqlite
   - `5c/5c4d7de09390070f38417f9be6946bcc823e1b2f` → ChatStorage.sqlite-wal (pode não existir)
   - `1b/1b432994e958845fffe8e2f190f26d1511534088` → CallHistory.sqlite
2. Copie os arquivos para uma pasta de evidência com os nomes reais. **Não abra o banco antes do passo 3**: abrir com o -wal ao lado faz checkpoint e apaga as versões antigas.
3. `python3 wa_carve.py carve ChatStorage.sqlite -o saida/`
4. `python3 wa_carve.py receipts ChatStorage.sqlite -o saida/`
5. Abra uma **cópia** no DB Browser e rode `whatsapp_forensics.sql` seção por seção (comece pela 0 e ajuste as colunas marcadas `[V]`).

Saídas: `recuperados.csv` (status APAGADA / APAGADA_PROVAVEL / VERSAO_ANTERIOR), `strings_nao_alocadas.csv`, `recibos.csv`, `relatorio.txt` (SHA-256 da origem).
