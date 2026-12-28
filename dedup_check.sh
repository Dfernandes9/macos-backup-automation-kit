#!/bin/bash
set -euo pipefail

# Verificacao de duplicatas por SHA-256.
# Varre um diretorio, identifica arquivos duplicados e gera relatorio.
# NAO apaga nada — apenas reporta. Duplicatas podem ser movidas manualmente
# para _QUARENTENA.

TARGET_DIR="${1:-}"
JOURNAL_DIR="$HOME/_Sistema/Journal"
mkdir -p "$JOURNAL_DIR"
REPORT="$JOURNAL_DIR/dedup-report-$(date +%Y%m%d-%H%M%S).md"

if [ -z "$TARGET_DIR" ]; then
    echo "Uso: $0 <diretorio>"
    echo "Exemplo: $0 /Volumes/SSD\\ Externo/Acervo"
    exit 1
fi

if [ ! -d "$TARGET_DIR" ]; then
    echo "ERRO: Diretorio nao encontrado: $TARGET_DIR"
    exit 1
fi

echo "# Relatorio de Duplicatas" > "$REPORT"
echo "" >> "$REPORT"
echo "**Data:** $(date '+%Y-%m-%d %H:%M')" >> "$REPORT"
echo "**Diretorio:** $TARGET_DIR" >> "$REPORT"
echo "" >> "$REPORT"

echo "Calculando hashes SHA-256 de $TARGET_DIR ..."

TEMP_HASHES=$(mktemp)
find "$TARGET_DIR" -type f -not -name ".DS_Store" -not -path "*/_QUARENTENA/*" -print0 | \
    xargs -0 shasum -a 256 2>/dev/null | \
    sort > "$TEMP_HASHES"

TOTAL=$(wc -l < "$TEMP_HASHES")
echo "Total de arquivos: $TOTAL"

TEMP_DUPES=$(mktemp)
awk '{print $1}' "$TEMP_HASHES" | sort | uniq -d > "$TEMP_DUPES"
DUPE_HASHES=$(wc -l < "$TEMP_DUPES")

if [ "$DUPE_HASHES" -eq 0 ]; then
    echo "## Resultado" >> "$REPORT"
    echo "" >> "$REPORT"
    echo "Nenhuma duplicata encontrada em $TOTAL arquivos." >> "$REPORT"
    echo "Nenhuma duplicata encontrada."
else
    echo "## Duplicatas Encontradas" >> "$REPORT"
    echo "" >> "$REPORT"
    echo "Total de hashes duplicados: $DUPE_HASHES" >> "$REPORT"
    echo "" >> "$REPORT"

    WASTED_BYTES=0

    while IFS= read -r hash; do
        files=$(grep "^$hash " "$TEMP_HASHES" | sed 's/^[a-f0-9]*  //')
        count=$(echo "$files" | wc -l)
        first_file=$(echo "$files" | head -1)
        file_size=$(stat -f%z "$first_file" 2>/dev/null || stat --printf="%s" "$first_file" 2>/dev/null || echo 0)
        waste=$(( (count - 1) * file_size ))
        WASTED_BYTES=$(( WASTED_BYTES + waste ))

        echo "### Hash: ${hash:0:16}..." >> "$REPORT"
        echo "- Copias: $count" >> "$REPORT"
        echo "- Tamanho por copia: $(numfmt --to=iec "$file_size" 2>/dev/null || echo "${file_size} bytes")" >> "$REPORT"
        echo "- Arquivos:" >> "$REPORT"
        echo "$files" | while IFS= read -r f; do
            echo "  - \`$f\`" >> "$REPORT"
        done
        echo "" >> "$REPORT"
    done < "$TEMP_DUPES"

    echo "## Resumo" >> "$REPORT"
    echo "" >> "$REPORT"
    echo "- Arquivos totais: $TOTAL" >> "$REPORT"
    echo "- Hashes duplicados: $DUPE_HASHES" >> "$REPORT"
    echo "- Espaco desperdicado: $(numfmt --to=iec "$WASTED_BYTES" 2>/dev/null || echo "${WASTED_BYTES} bytes")" >> "$REPORT"
    echo "" >> "$REPORT"
    echo "> Para remover duplicatas, mova manualmente para _QUARENTENA." >> "$REPORT"

    echo "Encontradas $DUPE_HASHES duplicatas. Espaco desperdicado: $(numfmt --to=iec "$WASTED_BYTES" 2>/dev/null || echo "${WASTED_BYTES} bytes")"
fi

rm -f "$TEMP_HASHES" "$TEMP_DUPES"

echo ""
echo "Relatorio salvo em: $REPORT"
