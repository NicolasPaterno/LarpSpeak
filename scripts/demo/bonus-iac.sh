#!/usr/bin/env bash
# Bônus IaC: apaga tudo e recria todos os recursos do MiniStack só com Terraform (infra/terraform).
# Esperado: o init.sh rodado depois não muda nada (inventário idêntico), o segundo apply diz "No changes",
# e o sistema sobe saudável nesse ambiente.
source "$(dirname "$0")/lib.sh"
AUDIT=${AUDIT:-http://localhost:8083}
SNAP=$(mktemp -d)
trap 'unfollow; rm -rf "$SNAP"' EXIT

# inventory: every resource name (and queue attributes), sorted, straight from MiniStack.
inventory() {
  {
    $AWS sqs list-queues --query 'QueueUrls[]' | tr '\t' '\n' | sed 's/^/queue /'
    for u in $($AWS sqs list-queues --query 'QueueUrls[]'); do
      echo "attrs ${u##*/} $($AWS sqs get-queue-attributes --queue-url "$u" --attribute-names VisibilityTimeout RedrivePolicy \
        --query 'Attributes.[VisibilityTimeout,RedrivePolicy]')"
    done
    $AWS sns list-topics --query 'Topics[].TopicArn' | tr '\t' '\n' | sed 's/^/topic /'
    $AWS sns list-subscriptions --query 'Subscriptions[].[TopicArn,Protocol,Endpoint]' | sed 's/^/sub /'
    $AWS dynamodb list-tables --query 'TableNames[]' | tr '\t' '\n' | sed 's/^/table /'
    $AWS s3api list-buckets --query 'Buckets[].Name' | tr '\t' '\n' | sed 's/^/bucket /'
    $AWS secretsmanager list-secrets --query 'SecretList[].Name' | tr '\t' '\n' | sed 's/^/secret /'
  } | sort
}
apply() { # output kept in $SNAP/apply.log; the caller checks it
  docker compose --profile iac run --rm --build infra-tf >"$SNAP/apply.log" 2>&1 || true
  grep -E 'Apply complete|No changes|Error' "$SNAP/apply.log" | sed 's/^/   /' || true
}

step "Apagando tudo (docker compose down -v): containers, MiniStack e o estado do Terraform"
docker compose --profile iac --profile autoscale down -v --remove-orphans >/dev/null 2>&1
docker compose up -d --wait ministack >/dev/null 2>&1 || fail "MiniStack não subiu"
ok "MiniStack vazio no ar"
[ -z "$($AWS sqs list-queues --query 'QueueUrls[]' 2>/dev/null | grep -v None)" ] || fail "MiniStack não está vazio"

step "terraform apply (infra-tf, perfil iac): cria todos os recursos do zero (~1 min)"
apply
grep -q 'Apply complete' "$SNAP/apply.log" || { tail -20 "$SNAP/apply.log"; fail "terraform apply falhou"; }
inventory >"$SNAP/tf.txt"
info "inventário criado pelo Terraform: $(grep -c '^queue ' "$SNAP/tf.txt") filas, $(grep -c '^topic ' "$SNAP/tf.txt") tópico," \
  "$(grep -c '^sub ' "$SNAP/tf.txt") assinaturas, $(grep -c '^table ' "$SNAP/tf.txt") tabelas," \
  "$(grep -c '^bucket ' "$SNAP/tf.txt") bucket, $(grep -c '^secret ' "$SNAP/tf.txt") segredos"

step "Rodando o caminho antigo (infra/init/init.sh) por cima do ambiente do Terraform"
docker compose run --rm infra-init >/dev/null 2>&1 || fail "init.sh falhou sobre o ambiente do Terraform"
inventory >"$SNAP/init.txt"
if diff -u "$SNAP/tf.txt" "$SNAP/init.txt" | sed 's/^/   /'; then
  ok "inventário idêntico antes e depois do init.sh: o Terraform já criou tudo ($(wc -l <"$SNAP/tf.txt" | tr -d ' ') linhas)"
else
  fail "o init.sh mudou o inventário: o Terraform não cobre tudo"
fi

step "terraform apply de novo: deve dizer No changes"
apply
grep -q 'No changes' "$SNAP/apply.log" || fail "segundo apply quis mudar algo"
ok "No changes: a infraestrutura bate com a configuração"

step "Subindo o sistema inteiro sobre o ambiente do Terraform"
docker compose up -d >/dev/null 2>&1 || fail "docker compose up falhou"
for _ in $(seq 1 120); do curl -sf "$API/health" >/dev/null && curl -sf "$AUDIT/health" >/dev/null && break; sleep 1; done
info "call-signaling $API/health: $(curl -s "$API/health")"
info "audit-vault $AUDIT/health: $(curl -s "$AUDIT/health")"
curl -sf "$API/health" >/dev/null && curl -sf "$AUDIT/health" >/dev/null || fail "serviços não ficaram saudáveis"
ok "health verde"

step "Smoke: F3 (mensagem duplicada) no ambiente criado pelo Terraform"
bash scripts/demo/f3.sh || fail "F3 falhou no ambiente do Terraform"
ok "IaC: ambiente recriado do zero só com Terraform, init.sh sem diferença, segundo apply sem mudanças"
