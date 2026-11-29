#!/usr/bin/env bash
# Estado das filas SQS e das DLQs, lido direto do MiniStack.
# Uso: scripts/demo/queues.sh        (uma vez)
#      scripts/demo/queues.sh -w     (atualiza a cada 2 s; Ctrl-C para sair)
source "$(dirname "$0")/lib.sh"
require_stack

show() {
  printf '%-26s %-22s %s\n' FILA PRINCIPAL DLQ
  for q in $($AWS sqs list-queues --query 'QueueUrls[]' | tr '\t' '\n' | sed 's#.*/##' | grep -v -- '-dlq$'); do
    printf '%-26s %-22s %s\n' "$q" "$(depth "$(queue_url "$q")")" "$(depth "$(queue_url "$q-dlq")" | cut -d' ' -f1)" &
  done | sort # one aws-cli container per call: query the queues in parallel
  echo "visible = esperando consumidor | inflight = recebida, ainda não apagada (volta após 30 s se o consumidor morrer)"
}

if [ "${1:-}" = -w ]; then
  while :; do out=$(show); clear; date +%T; echo "$out"; sleep 2; done
fi
show
