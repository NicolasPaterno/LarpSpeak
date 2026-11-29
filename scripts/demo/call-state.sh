#!/usr/bin/env bash
# Uma chamada em todos os serviços: tabela do call-signaling, sessão no media-relay,
# trilha do audit-vault, gravação no S3 e outboxes pendentes.
# Uso: scripts/demo/call-state.sh [callId]   (sem callId: a chamada mais recente da auditoria)
source "$(dirname "$0")/lib.sh"
require_stack

AUDIT=${AUDIT:-http://localhost:8083}
audit() { curl -s -H "Authorization: Bearer ${AUDIT_API_TOKEN:-larpspeak-audit-demo}" "$AUDIT$1"; }
id=${1:-$(audit '/audit/calls?limit=1' | jq -r '.[0].callId // empty')}
[ -n "$id" ] || fail "nenhuma chamada na auditoria; informe o callId"

step "Chamada $id"
kv signaling "$(db signaling-calls "$id")"
kv relay "$(db relay-sessions "$id")"
kv audit "$(audit "/audit/calls/$id" | jq -r '"\(.status // "sem trilha") \(.eventCount // 0) eventos: \([.events[]?.type] | join(" -> "))"')"
kv s3 "$($AWS s3 ls "s3://larpspeak-audio/audio/$id/" --recursive | grep -c . || true) trechos cifrados em s3://larpspeak-audio/audio/$id/"
kv outbox "signaling-outbox=$(count signaling-outbox) relay-outbox=$(count relay-outbox) (pendentes de publicar; normal: 0)"
