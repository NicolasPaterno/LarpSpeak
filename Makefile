# Larpspeak: atalhos para subir o ambiente, entrar em chamadas e rodar os cenários F1-F8.
# `make help` lista tudo.

# Endereço que os clientes de voz usam para alcançar esta máquina (IP da LAN).
RELAY_HOST ?= $(shell ipconfig getifaddr en0 2>/dev/null || hostname -I 2>/dev/null | awk '{print $$1}')
export RELAY_HOST

COMPOSE := docker compose -f docker-compose.yml -f compose.voice.yml
SERVER  ?= http://localhost:8081
CLIENT  := bin/voice-client
# Senha das contas (registradas no primeiro uso). Só o call-signaling cria tokens.
LARPSPEAK_PASSWORD ?= larpspeak-demo
export LARPSPEAK_PASSWORD
# Comando que imprime um token de acesso para $(ME) (registra a conta se não existir).
TOKEN = curl -s -o /dev/null -XPOST $(SERVER)/auth/register -d '{"username":"$(ME)","password":"$(LARPSPEAK_PASSWORD)"}'; \
	curl -s -XPOST $(SERVER)/auth/login -d '{"username":"$(ME)","password":"$(LARPSPEAK_PASSWORD)"}' | jq -r .accessToken

# Opções do cliente de voz: MUTE=1 DEAFEN=1 NOMIC=1 LOSS=0.1 RELAY=<host>
CLIENT_FLAGS = -server $(SERVER) -user $(ME) $(if $(MUTE),-mute) $(if $(DEAFEN),-deafen) \
	$(if $(NOMIC),-nomic) $(if $(LOSS),-loss $(LOSS)) $(if $(RELAY),-relay $(RELAY))

.PHONY: help build start stop clean certs logs ps call join listen invite leave status mute deafen test test_audit recording kill_relay queues dlq queue_logs tables call_state autoscale bonus-versioning bonus-cqrs bonus-tracing bonus-autoscale bonus-iac bonus-all

help: ## lista os comandos
	@grep -E '^[a-z_%0-9-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  make %-14s %s\n", $$1, $$2}'

# --- ambiente ---

build: ## compila as imagens dos serviços e o cliente de voz (bin/voice-client)
	$(COMPOSE) build
	@mkdir -p bin
	@if command -v go >/dev/null; then cd tools/voice-client && go build -o ../../bin/voice-client .; \
	else docker run --rm -v "$$PWD/tools/voice-client:/src" -v "$$PWD/bin:/out" -w /src \
		-e CGO_ENABLED=0 -e GOOS=$$(uname -s | tr A-Z a-z) -e GOARCH=$$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/') \
		golang:1.27-alpine3.23 go build -o /out/voice-client .; fi
	@echo "pronto: make start"

start: _need_host ## sobe todos os serviços (voz acessível em $RELAY_HOST)
	$(COMPOSE) up -d
	@echo "call-signaling: $(SERVER)  |  relays de voz: $(RELAY_HOST):40000 e :40001 (UDP)"

stop: ## derruba os serviços (o MiniStack guarda estado em memória: tudo zera)
	$(COMPOSE) down

clean: ## derruba tudo e apaga volumes, imagens locais e o binário do cliente
	$(COMPOSE) down -v --rmi local --remove-orphans
	rm -rf bin

certs: _need_host ## gera certificado HTTPS local (mkcert) para localhost e $RELAY_HOST: https://$RELAY_HOST:8443
	@command -v mkcert >/dev/null || { echo "instale o mkcert: brew install mkcert"; exit 1; }
	mkcert -install
	@mkdir -p web/certs
	mkcert -cert-file web/certs/cert.pem -key-file web/certs/key.pem localhost 127.0.0.1 $(RELAY_HOST)
	@echo "reinicie o web: docker compose up -d --force-recreate web"

logs: ## acompanha os logs (SERVICE=media-relay para um serviço só)
	$(COMPOSE) logs -f $(SERVICE)

ps: ## estado dos contêineres
	$(COMPOSE) ps

_need_host:
	@test -n "$(RELAY_HOST)" || { echo "defina RELAY_HOST=<IP desta máquina na rede>"; exit 1; }

# --- chamadas (cliente de voz no terminal; precisa do sox) ---

call: _need_me ## cria uma chamada: ME=ana [INVITE=bob,carl] [MAX=5]
	exec $(CLIENT) $(CLIENT_FLAGS) -create $(if $(MAX),-max $(MAX)) $(if $(INVITE),-invite $(INVITE))

join: _need_me ## entra numa chamada: ME=bob CALL=<callId>
	@test -n "$(CALL)" || { echo "informe CALL=<callId>"; exit 1; }
	exec $(CLIENT) $(CLIENT_FLAGS) -join $(CALL)

listen: _need_me ## espera um convite e entra: ME=carl
	exec $(CLIENT) $(CLIENT_FLAGS) -listen

mute: _need_me ## liga/desliga o microfone de quem está na chamada: ME=ana
	@pkill -USR1 -f -- "-user $(ME)( |$$)" && echo "mute alternado para $(ME)" || echo "$(ME) não está em chamada nesta máquina"

deafen: _need_me ## liga/desliga o áudio recebido (e o microfone): ME=ana
	@pkill -USR2 -f -- "-user $(ME)( |$$)" && echo "deafen alternado para $(ME)" || echo "$(ME) não está em chamada nesta máquina"

invite: _need_me ## convida alguém para a chamada: ME=ana CALL=<callId> TO=bob
	@curl -s -XPOST -H "Authorization: Bearer $$($(TOKEN))" $(SERVER)/calls/$(CALL)/invite -d '{"inviteeId":"$(TO)"}'; echo

leave: _need_me ## sai da chamada: ME=ana CALL=<callId>
	@curl -s -XPOST -H "Authorization: Bearer $$($(TOKEN))" $(SERVER)/calls/$(CALL)/leave; echo

status: _need_me ## estado de uma chamada: ME=ana CALL=<callId>
	@curl -s -H "Authorization: Bearer $$($(TOKEN))" $(SERVER)/calls/$(CALL); echo

_need_me:
	@test -n "$(ME)" || { echo "informe ME=<seu usuário>"; exit 1; }

# --- demo da apresentação (chamada real pelo navegador; roteiro em presentation/DEMO-LAN.md) ---

recording: ## prova que a gravação está cifrada no S3 e abre o áudio de cada participante: [CALL=<callId>]
	@scripts/demo/call-recording.sh $(CALL)

kill_relay: ## derruba o pod do relay que hospeda a chamada e mostra o failover: [CALL=<callId>]
	@scripts/demo/kill-call-relay.sh $(CALL)

# --- consultas (só leem; servem durante a demo) ---

queues: ## filas SQS e DLQs: visíveis / em processamento [W=1 atualiza a cada 2 s]
	@scripts/demo/queues.sh $(if $(W),-w)

dlq: ## mensagens envenenadas nas DLQs [Q=audio-chunks]
	@scripts/demo/dlq.sh $(Q)

queue_logs: ## logs de fila de todos os serviços (publicado, consumido, duplicata, poison) [F=1 ao vivo] [GREP=<callId|regex>]
	@scripts/demo/queue-logs.sh $(if $(F),-f) $(GREP)

tables: ## tabelas DynamoDB: contagem; [TABLE=relay-sessions] itens; [TABLE=... PK=...] um item
	@scripts/demo/tables.sh $(TABLE) $(PK)

call_state: ## uma chamada em todos os serviços (tabelas, auditoria, S3, outbox) [CALL=<callId>]
	@scripts/demo/call-state.sh $(CALL)

# --- bônus (cada um prova um item extra do enunciado) ---

autoscale: ## liga o autoescalador do audit-vault (escala pelo tamanho da fila)
	docker compose --profile autoscale up -d --build autoscaler

bonus-versioning: ## B1: ParticipantJoined v1 e v2 convivendo
	@scripts/demo/bonus-versioning.sh

bonus-cqrs: ## B2: consultas pelo modelo de leitura audit-call-view
	@scripts/demo/bonus-cqrs.sh

bonus-tracing: ## B5: um trace OpenTelemetry atravessando os 3 serviços (Jaeger)
	@scripts/demo/bonus-tracing.sh

bonus-autoscale: ## B3: inunda a fila e mostra o audit-vault escalando e voltando
	@scripts/demo/bonus-autoscale.sh

bonus-iac: ## B4: recria o ambiente do zero com Terraform (faz down -v)
	@scripts/demo/bonus-iac.sh

bonus-all: ## todos os bônus em sequência (o de IaC por último, porque recria tudo)
	@failed=; for s in versioning cqrs tracing autoscale iac; do scripts/demo/bonus-$$s.sh || failed="$$failed $$s"; done; \
	if [ -n "$$failed" ]; then echo "FAIL:$$failed"; exit 1; else echo "PASS: todos os bônus"; fi

# --- testes ---

test: ## testes unitários Go (os 3 módulos)
	cd services/call-signaling && go test ./...
	cd services/media-relay && go test ./...
	cd tools/voice-client && go test ./...
	@if command -v dotnet >/dev/null && dotnet --list-sdks | grep -q '^10\.'; then cd services && dotnet test audit-vault.Tests; \
	else docker run --rm -v "$$PWD/services:/src" -w /src mcr.microsoft.com/dotnet/sdk:10.0 dotnet test audit-vault.Tests; fi

test_case%: ## cenário de falha da especificação (todos os serviços): make test_case1 ... make test_case8
	@test -x scripts/demo/f$*.sh || { echo "cenários: test_case1 a test_case8"; exit 1; }
	@scripts/demo/f$*.sh
	@if [ -x scripts/demo/audit-f$*.sh ]; then scripts/demo/audit-f$*.sh; fi

test_audit: ## audit-vault ponta a ponta com chamadas WebRTC reais (gravação, trilha, F2 F3 F4 F6 F8)
	@mkdir -p bin && cd tools/webrtc-probe && go build -o ../../bin/webrtc-probe .
	@failed=; for s in recording trail f2 f3 f4 f6 f8; do scripts/demo/audit-$$s.sh || failed="$$failed $$s"; done; \
	if [ -n "$$failed" ]; then echo "FAIL:$$failed"; exit 1; else echo "PASS: todos os cenários do audit-vault"; fi
