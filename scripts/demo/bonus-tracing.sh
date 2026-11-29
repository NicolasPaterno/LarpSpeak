#!/usr/bin/env bash
# B5 Tracing distribuído: um POST /calls vira um único trace no Jaeger, com spans do
# call-signaling, do media-relay e do audit-vault (outbox -> SQS/SNS -> consumidores).
source "$(dirname "$0")/lib.sh"
require_stack

JAEGER=${JAEGER:-http://localhost:16686}
curl -sf "$JAEGER/api/v3/services" >/dev/null || fail "Jaeger fora do ar em $JAEGER"

step "B5: criando uma chamada"
id=$(new_call "ana-$RUN" 0 "bob-$RUN")
wait_status "$id" ACTIVE 20
info "chamada $id ACTIVE"

# Jaeger 2.x serves only the v3 query API (OTLP JSON). The trace of this call is the audit-vault
# trace whose consumer span carries correlationId=<callId>.
trace_id() {
  local from to
  from=$(jq -rn 'now - 300 | strftime("%Y-%m-%dT%H:%M:%SZ")')
  to=$(jq -rn 'now + 60 | strftime("%Y-%m-%dT%H:%M:%SZ")')
  curl -s "$JAEGER/api/v3/traces?query.service_name=audit-vault&query.start_time_min=$from&query.start_time_max=$to&query.num_traces=50" |
    jq -r --arg c "$id" '[.result.resourceSpans[]?.scopeSpans[].spans[]
      | select(any(.attributes[]?; .key == "correlationId" and .value.stringValue == $c)) | .traceId][0] // empty'
}
# spans TRACE: one line per span, "startNanos service name", in start order.
spans() {
  curl -s "$JAEGER/api/v3/traces/$1" | jq -r '.result.resourceSpans[]?
    | (.resource.attributes[] | select(.key == "service.name") | .value.stringValue) as $svc
    | .scopeSpans[].spans[] | "\(.startTimeUnixNano) \($svc) \(.name)"' | sort -n
}
# summary TRACE: "services=a,b,c spans=N" (spans are exported in batches, so this grows for a few seconds).
summary() {
  local l; l=$(spans "$1")
  echo "services=$(awk '{print $2}' <<<"$l" | sort -u | paste -sd, -) spans=$(grep -c . <<<"$l")"
}

step "Procurando o trace no Jaeger (até 30 s)"
tid= s=
for _ in $(seq 1 30); do
  tid=${tid:-$(trace_id)}
  if [ -n "$tid" ]; then
    s=$(summary "$tid")
    [[ $s =~ audit-vault,call-signaling,media-relay\ spans=([0-9]+) ]] && [ "${BASH_REMATCH[1]}" -ge 8 ] && break
  fi
  sleep 1
done
[ -n "$tid" ] || fail "nenhum trace encontrado no Jaeger"
kv trace "$tid"
kv resumo "$s"

step "Evidência: spans em ordem de início"
spans "$tid" | while read -r _ svc name; do printf '   │ %-15s %s\n' "$svc" "$name"; done

[[ $s =~ audit-vault,call-signaling,media-relay ]] || fail "trace sem os 3 serviços: $s"
[[ $s =~ spans=([0-9]+) ]] && [ "${BASH_REMATCH[1]}" -ge 8 ] || fail "esperado pelo menos 8 spans: $s"
ok "B5: um trace atravessa os 3 serviços"
info "abra $JAEGER/trace/$tid"
api "ana-$RUN" POST "/calls/$id/leave" >/dev/null
