#!/usr/bin/env bash
# Mensagens nas DLQs (envenenadas: falharam 5 recebimentos). Só lê: a DLQ não tem redrive,
# então receber com visibilidade 0 não move nada e a mensagem continua lá.
# Uso: scripts/demo/dlq.sh [fila]   (ex.: audio-chunks; sem argumento: todas as DLQs)
source "$(dirname "$0")/lib.sh"
require_stack

qs=${1:+${1%-dlq}-dlq}
qs=${qs:-$($AWS sqs list-queues --query 'QueueUrls[]' | tr '\t' '\n' | sed 's#.*/##' | grep -- '-dlq$' | sort)}
for q in $qs; do
  url=$(queue_url "$q")
  step "$q ($(depth "$url" | cut -d' ' -f1))"
  $AWS sqs receive-message --queue-url "$url" --max-number-of-messages 10 --visibility-timeout 0 \
    --attribute-names ApproximateReceiveCount SentTimestamp --output json |
    jq -r '.Messages[]? | "   recebida \(.Attributes.ApproximateReceiveCount)x | \(.Attributes.SentTimestamp | tonumber / 1000 | strflocaltime("%H:%M:%S")) | \(.Body | .[0:150])"'
done
