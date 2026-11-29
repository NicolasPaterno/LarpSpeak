#!/usr/bin/env bash
# Bônus B2 CQRS: o audit-vault grava o log de eventos (audit-records, modelo de escrita) e projeta
# um resumo por chamada (audit-call-view, modelo de leitura) que serve GET /audit/calls.
# Esperado: a listagem vem da view com eventCount real; reentregar 5x o mesmo envelope não muda a view.
source "$(dirname "$0")/lib.sh"
require_stack

AUDIT=${AUDIT:-http://localhost:8083}
AUDIT_TOKEN=${AUDIT_API_TOKEN:-larpspeak-audit-demo}
audit() { curl -s -H "Authorization: Bearer $AUDIT_TOKEN" "$AUDIT$1"; }
item() { $AWS dynamodb get-item --table-name "$1" --key "{\"pk\":{\"S\":\"call#$2\"}}" --consistent-read --output json | jq -S '.Item // {}'; }
listed() { audit "/audit/calls?limit=200" | jq -c --arg id "$1" '.[] | select(.callId == $id) | {status, eventCount}'; }

ana="ana-$RUN"
step "B2: chamada de $ana criada e encerrada (ela sai sozinha)"
id=$(new_call "$ana"); wait_status "$id" ACTIVE 15
api "$ana" POST "/calls/$id/leave" >/dev/null
wait_status "$id" ENDED 15
n=0
for _ in $(seq 1 30); do # async: outbox -> SNS -> SQS -> record + project
  n=$(audit "/audit/calls/$id" | jq -r '.eventCount // 0')
  [ "$n" -ge 3 ] && [ "$(listed "$id")" = "{\"status\":\"ENDED\",\"eventCount\":$n}" ] && break
  sleep 1
done

step "Modelo de escrita x modelo de leitura"
kv banco "audit-records:   $(db audit-records "call#$id" callId updatedAt) events=$(item audit-records "$id" | jq '.events.L | length')"
kv banco "audit-call-view: $(db audit-call-view "call#$id")"
kv api "GET /audit/calls -> $(listed "$id")"
[ "$(listed "$id")" = "{\"status\":\"ENDED\",\"eventCount\":$n}" ] || fail "GET /audit/calls: '$(listed "$id")' (esperado ENDED com eventCount=$n)"
[ "$n" -gt 0 ] || fail "eventCount=0"

step "Reentregando 5x um envelope real (o primeiro da trilha) na fila audit-vault-call-events"
before=$(item audit-call-view "$id")
env=$(item audit-records "$id" | jq -r '.events.L[0].M.envelope.S')
msg=$(echo "$env" | jq -r .messageId)
[ -n "$msg" ] && [ "$msg" != null ] || fail "envelope original não encontrado em audit-records"
url=$(queue_url audit-vault-call-events)
for i in 1 2 3 4 5; do at "envio $i/5 -> SQS MessageId=$($AWS sqs send-message --queue-url "$url" --message-body "$env" --query MessageId) (envelope messageId=$(short "$msg"))"; done
for _ in $(seq 1 30); do
  [ "$(logs audit-vault "duplicate ignored messageId=$msg" | wc -l | tr -d ' ')" -ge 5 ] && break; sleep 1
done

step "Evidência"
dups=$(logs audit-vault "duplicate ignored messageId=$msg" | wc -l | tr -d ' ')
after=$(item audit-call-view "$id")
kv log "'duplicate ignored' messageId=$(short "$msg"): $dups"
kv banco "audit-call-view depois: $(db audit-call-view "call#$id" status eventCount updatedAt)"
[ "$dups" -ge 5 ] || fail "esperado 5 'duplicate ignored', veio $dups"
[ "$before" = "$after" ] || fail "a view mudou: $(diff <(echo "$before") <(echo "$after") || true)"
[ "$(audit "/audit/calls/$id" | jq -r .eventCount)" = "$n" ] || fail "trilha mudou de eventCount"
ok "B2: listagem servida pela view (eventCount=$n); 5 reentregas, view idêntica"
