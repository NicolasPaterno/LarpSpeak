#!/usr/bin/env bash
# Consulta as tabelas DynamoDB direto no MiniStack.
# Uso: scripts/demo/tables.sh                  quantos itens tem cada tabela
#      scripts/demo/tables.sh TABELA           itens da tabela (até ${LIMIT:-20})
#      scripts/demo/tables.sh TABELA PK        um item (audit-records usa pk "call#<callId>")
source "$(dirname "$0")/lib.sh"
require_stack

if [ -z "${1:-}" ]; then
  for t in $($AWS dynamodb list-tables --query 'TableNames[]' | tr '\t' '\n' | sort); do
    printf '%-22s %s itens\n' "$t" "$(count "$t")"
  done
elif [ -n "${2:-}" ]; then
  db "$1" "$2"
else
  $AWS dynamodb scan --table-name "$1" --max-items "${LIMIT:-20}" --output json |
    jq -r "$JQ_SHORT"'.Items[]? | to_entries | sort_by(.key != "pk")
      | map("\(.key)=" + if .key == "pk" then .value.S
          else .value | (.S // .N // .BOOL // ((.L // []) | map(.S // .N // "{…}") | join(","))) | tostring | short end)
      | join(" ")'
fi
