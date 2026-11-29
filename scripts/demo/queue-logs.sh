#!/usr/bin/env bash
# Logs de fila de todos os serviços: publicações do outbox, consumos, duplicatas ignoradas,
# mensagens envenenadas, reentregas e broker fora do ar. Formato: hora contêiner mensagem.
# Uso: scripts/demo/queue-logs.sh [-f] [filtro]
#   -f       acompanha ao vivo (Ctrl-C para sair); sem -f mostra os últimos ${SINCE:-10m} e sai
#   filtro   regex extra, ex.: um callId, um messageId ou "duplicate|poison"
source "$(dirname "$0")/lib.sh"
require_stack

follow=; [ "${1:-}" = -f ] && { follow=-f; shift; }
filter=${1:-.}
pat='published|duplicate ignored|poison|will be redelivered|broker unreachable|receive failed|outbox|audit recorded|audio stored|call requested|call active|call ended|call failed|call compensated|relay (allocated|released|moved)|participant (joined|left|invited|moved|timed out)'

logs() {
  for c in $(docker ps --filter label=com.docker.compose.project=larpspeak --format '{{.Names}}' | grep -E 'signaling|relay|audit'); do
    docker logs $follow -t --since "${SINCE:-10m}" "$c" 2>&1 | sed -u "s/^/${c#larpspeak-} | /" \
      | grep --line-buffered -E "$pat" | grep --line-buffered -E -- "$filter" | fmt_logs &
  done
  wait
}
if [ -n "$follow" ]; then logs; else logs | sort -s -k2,2; fi # live lines arrive in order; history is merged by time
