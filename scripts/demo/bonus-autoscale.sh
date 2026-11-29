#!/usr/bin/env bash
# Bônus autoscaling: com o audit-vault parado (queda do consumidor), a fila acumula um backlog de N mensagens.
# O autoscaler (perfil autoscale) liga, lê a profundidade da fila e dimensiona o serviço (até 5 réplicas);
# elas drenam o backlog e, com a fila vazia e passado o cooldown, o serviço volta a 2.
# Sem a parada, 2 réplicas drenam tão rápido quanto o envio (~170 msg/s) e a fila nunca cresce.
# Esperado: réplicas > 2, depois 2; audit-processed cresce exatamente N; nada novo na DLQ.
source "$(dirname "$0")/lib.sh"
require_stack
N=${N:-3000} # 300 send-message-batch calls of 10
TIMEOUT=${TIMEOUT:-300}
QUEUE=audit-vault-call-events
trap 'unfollow; docker compose --profile autoscale stop autoscaler >/dev/null 2>&1; docker compose up -d --no-deps --no-recreate --scale audit-vault=2 audit-vault >/dev/null 2>&1 || true' EXIT

replicas() { docker compose ps -q audit-vault | wc -l | tr -d ' '; }
backlog() { $AWS sqs get-queue-attributes --queue-url "$1" --attribute-names ApproximateNumberOfMessages \
  ApproximateNumberOfMessagesNotVisible --query 'Attributes.[ApproximateNumberOfMessages,ApproximateNumberOfMessagesNotVisible]' |
  awk '{print $1 + $2}'; }

# flood URL N: N valid ParticipantJoined v2 envelopes (unique messageId and callId each) from one aws-cli
# container, 10 per send-message-batch, 20 in parallel. Prints how many SQS accepted.
flood() {
  docker run --rm -i --network larpspeak_default -e URL="$1" -e BATCHES=$(($2 / 10)) \
    -e AWS_ACCESS_KEY_ID=test -e AWS_SECRET_ACCESS_KEY=test -e AWS_REGION=us-east-1 \
    --entrypoint bash amazon/aws-cli:2.39.0 -s <<'EOF' | awk '{s += $1} END {print s + 0}'
set -euo pipefail
batch() {
  local f i id call now
  f=$(mktemp); now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  for i in 1 2 3 4 5 6 7 8 9 10; do
    id=$(cat /proc/sys/kernel/random/uuid); call=$(cat /proc/sys/kernel/random/uuid)
    printf '%s{"Id":"m%s","MessageBody":"{\\"messageId\\":\\"%s\\",\\"correlationId\\":\\"%s\\",\\"type\\":\\"ParticipantJoined\\",\\"version\\":2,\\"occurredAt\\":\\"%s\\",\\"payload\\":{\\"callId\\":\\"%s\\",\\"userId\\":\\"flood-%s\\",\\"joinedAt\\":\\"%s\\",\\"capacity\\":10}}"}' \
      "$([ $i = 1 ] && echo '[' || echo ',')" "$i" "$id" "$call" "$now" "$call" "$id" "$now"
  done >"$f"; echo ']' >>"$f"
  aws --endpoint-url http://ministack:4566 --output text sqs send-message-batch --queue-url "$URL" \
    --entries "file://$f" --query 'length(Successful)'
}
export -f batch
seq "$BATCHES" | xargs -P 20 -I{} bash -c batch
EOF
}

docker compose --profile autoscale stop autoscaler >/dev/null 2>&1 || true
url=$(queue_url $QUEUE); dlq=$(queue_url $QUEUE-dlq)
c0=$(count audit-processed); dlq0=$(depth "$dlq")
kv banco "audit-processed antes: C0=$c0 | réplicas do audit-vault: $(replicas)"

step "Parando o audit-vault (queda do consumidor): a fila vai acumular"
docker compose stop audit-vault >/dev/null 2>&1 || fail "não consegui parar o audit-vault"
kv docker "réplicas do audit-vault rodando: $(replicas)"

step "Inundando $QUEUE com $N ParticipantJoined v2 válidos (callId único cada)"
t0=$SECONDS
sent=$(flood "$url" "$N") || fail "o envio das mensagens falhou"
[ "$sent" = "$N" ] || fail "SQS aceitou $sent de $N mensagens"
at "$sent mensagens enviadas em $((SECONDS - t0))s"
kv sqs "$QUEUE: backlog=$(backlog "$url")"

step "Subindo o autoscaler (perfil autoscale): ele dimensiona o audit-vault pela fila"
t0=$SECONDS
docker compose --profile autoscale up -d --build autoscaler >/dev/null 2>&1 || fail "autoscaler não subiu"

step "Profundidade da fila e réplicas a cada 5 s (sobe pela fila; desce após fila vazia + cooldown)"
peak=0 up_at= end=$((SECONDS + TIMEOUT))
while [ $SECONDS -lt $end ]; do
  d=$(backlog "$url"); r=$(replicas)
  at "fila=$d réplicas=$r"
  ((r > peak)) && peak=$r
  [ -z "$up_at" ] && ((r > 2)) && up_at=$((SECONDS - t0))
  [ -n "$up_at" ] && ((d == 0 && r == 2)) && break
  sleep 5
done
info "log do autoscaler (decisões com ação):"
docker compose logs --no-log-prefix --since "$STARTED" autoscaler 2>/dev/null | grep -E 'action=(up|down)' | sed 's/^/   │ /' || true
[ -n "$up_at" ] || fail "réplicas nunca passaram de 2"
ok "réplicas subiram para $peak (passou de 2 em ${up_at}s após o autoscaler ligar)"
[ "$(replicas)" = 2 ] || fail "réplicas não voltaram para 2 em ${TIMEOUT}s (estão $(replicas))"
ok "réplicas voltaram para 2"

step "Evidência: nenhuma mensagem perdida nem duplicada"
for _ in $(seq 1 30); do c1=$(count audit-processed); [ "$c1" -ge $((c0 + N)) ] && break; sleep 2; done
kv banco "audit-processed: antes=$c0 depois=$c1 (+$((c1 - c0)), esperado +$N)"
kv sqs "$QUEUE-dlq: antes $dlq0 | depois $(depth "$dlq")"
[ "$c1" = $((c0 + N)) ] || fail "audit-processed cresceu $((c1 - c0)), esperado $N"
[ "$(depth "$dlq")" = "$dlq0" ] || fail "mensagens novas na DLQ"
ok "autoscaling: $N mensagens processadas exatamente uma vez, réplicas 2 -> $peak -> 2, nada novo na DLQ"
