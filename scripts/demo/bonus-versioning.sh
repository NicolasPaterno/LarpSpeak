#!/usr/bin/env bash
# Bônus B1 Versionamento de eventos: ParticipantJoined v1 e v2 na mesma chamada.
# Esperado: o audit-vault registra as duas versões (capacity vem da v2), o media-relay
# (código inalterado) aplica as duas, e nenhuma mensagem vai para DLQ.
source "$(dirname "$0")/lib.sh"
require_stack

AUDIT=${AUDIT:-http://localhost:8083}
AUDIT_TOKEN=${AUDIT_API_TOKEN:-larpspeak-audit-demo}
audit() { curl -s -H "Authorization: Bearer $AUDIT_TOKEN" "$AUDIT$1"; }
# dlq_total: messages waiting in every -dlq queue.
dlq_total() {
  local n=0 u
  for u in $($AWS sqs list-queues --query QueueUrls | tr '\t' '\n' | grep -- '-dlq$'); do
    n=$((n + $($AWS sqs get-queue-attributes --queue-url "$u" --attribute-names ApproximateNumberOfMessages --query Attributes.ApproximateNumberOfMessages)))
  done
  echo "$n"
}
members() { $AWS dynamodb get-item --table-name relay-sessions --key "{\"pk\":{\"S\":\"$1\"}}" --consistent-read --output json | jq -r '.Item.participants.SS // [] | sort | join(",")'; }

ana="ana-$RUN" bob="bob-$RUN" carl="carl-$RUN"
dlq_before=$(dlq_total)
trap 'unfollow; api "$ana" POST "/calls/${id:-}/leave" >/dev/null; api "$bob" POST "/calls/${id:-}/leave" >/dev/null' EXIT

step "B1: chamada ativa de $ana (convida $bob)"
id=$(new_call "$ana" 0 "$bob"); wait_status "$id" ACTIVE 15
cap=$($AWS dynamodb get-item --table-name signaling-calls --key "{\"pk\":{\"S\":\"$id\"}}" --query Item.capacity.N)
info "capacity da chamada (signaling-calls): $cap"

step "Produtor antigo: ParticipantJoined v1 de $carl publicado direto no SNS call-events"
topic=$($AWS sns list-topics --query 'Topics[].TopicArn' | tr '\t' '\n' | grep ':call-events$')
v1=$(envelope ParticipantJoined "$id" "{\"callId\":\"$id\",\"userId\":\"$carl\"}")
at "SNS MessageId=$($AWS sns publish --topic-arn "$topic" --message "$v1" --query MessageId) envelope=$(echo "$v1" | jq -c '{type, version, payload}')"

step "Produtor novo: $bob entra de verdade (call-signaling emite v2)"
api "$bob" POST "/calls/$id/join" >/dev/null

step "Evidência"
for _ in $(seq 1 30); do # async: outbox -> SNS -> SQS -> consumers
  t=$(audit "/audit/calls/$id")
  [ "$(echo "$t" | jq -r '[.events[]? | select(.type == "ParticipantJoined") | .version] | sort | join(",")')" = "1,2" ] &&
    [ "$(members "$id")" = "$(printf '%s\n' "$ana" "$bob" "$carl" | sort | paste -sd, -)" ] && break
  sleep 1
done
echo "$t" | jq -r '.events[] | select(.type == "ParticipantJoined") | "   │ \(.type) v\(.version) payload=\(.payload | tostring)"'
kv banco "audit trail: $(echo "$t" | jq -c '{status, capacity, participants}')"
kv banco "relay-sessions participants: $(members "$id")"
tail_logs "call-signaling media-relay audit-vault" "(participant joined|participants updated|audit recorded).*$id"

[ "$(echo "$t" | jq -r '[.events[] | select(.type == "ParticipantJoined") | .version] | sort | join(",")')" = "1,2" ] ||
  fail "trilha sem ParticipantJoined v1 e v2: $(echo "$t" | jq -c '[.events[]? | {type, version}]')"
[ "$(echo "$t" | jq -r .capacity)" = "$cap" ] || fail "capacity na trilha: $(echo "$t" | jq -r .capacity) (esperado $cap, vem da v2)"
m=$(members "$id")
[[ ",$m," == *",$bob,"* && ",$m," == *",$carl,"* ]] || fail "relay-sessions sem $bob e $carl: $m"
dlq_after=$(dlq_total)
[ "$dlq_after" = "$dlq_before" ] || fail "DLQs: $dlq_before -> $dlq_after mensagens"
kv banco "DLQs: $dlq_before antes, $dlq_after depois"
ok "B1: v1 e v2 consumidas pelo media-relay (inalterado) e pelo audit-vault; capacity=$cap da v2"
