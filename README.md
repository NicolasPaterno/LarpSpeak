# Larpspeak

Sistema distribuído de chamadas de voz em grupo (estilo TeamSpeak/Discord), trabalho final de Sistemas
Distribuídos (FURB).

- **Arquitetura:** três microsserviços em Go e C# que se comunicam por SNS/SQS.
- **Infraestrutura:** DynamoDB, S3 e Secrets Manager, emulados localmente pelo [MiniStack](https://github.com/ministackorg/ministack).
- **Cliente:** um cliente web para conversar pelo navegador.

Além dos requisitos R1–R6 e dos cenários de falha F1–F8, o projeto implementa os cinco bônus do enunciado:
- versionamento de eventos;
- CQRS;
- autoescala pela fila;
- infraestrutura como código (Terraform);
- tracing distribuído com OpenTelemetry.

Veja [Bônus](#bônus).

| Serviço | Linguagem | Papel |
|---|---|---|
| call-signaling | Go | Contas e login (JWT), API das chamadas, saga de criação, vagas, notificações (SSE) |
| media-relay | Go | Encaminha o áudio (UDP no terminal, WebRTC no navegador); réplicas com eleição de líder e failover |
| audit-vault | C# | Trilha de auditoria das chamadas, modelo de leitura (CQRS) e gravações cifradas no S3 |
| web | TypeScript | Interface no navegador (nginx, repassa `/api` ao call-signaling); não conta como microsserviço |

## Requisitos

| Ferramenta | Para quê |
|---|---|
| Docker com Compose v2 | sobe tudo (obrigatório) |
| `git`, `make`, `curl`, `jq`, `perl` | comandos `make` e scripts (obrigatório) |
| Go 1.27 | `make test` e `make test_audit` |
| `sox` | áudio do cliente de terminal |
| `mkcert` | HTTPS para o microfone do navegador em outras máquinas |

Node e o SDK do .NET não são necessários: o cliente web e o audit-vault são compilados dentro do Docker.

## Instalação

**macOS:** instale o [Docker Desktop](https://www.docker.com/products/docker-desktop/) e o [Homebrew](https://brew.sh), e depois rode:

```sh
brew install git jq go sox mkcert
git clone https://github.com/NicolasPaterno/LarpSpeak.git && cd LarpSpeak
make build && make start        # detecta o IP do Wi-Fi sozinho
```

**Windows 10/11 (WSL 2):** os comandos `make` são Bash e rodam no Ubuntu do WSL.

1. No PowerShell como administrador, rode `wsl --install -d Ubuntu` e reinicie o computador.
2. Instale o Docker Desktop. Ative *Use the WSL 2 based engine* e a integração com o **Ubuntu**.
3. No terminal Ubuntu, instale as ferramentas:
   ```sh
   sudo apt update && sudo apt install -y git make curl jq perl sox libsox-fmt-pulse mkcert libnss3-tools
   ```
4. Instale o Go 1.27 (o pacote do `apt` é antigo):
   ```sh
   curl -LO https://go.dev/dl/go1.27.1.linux-amd64.tar.gz
   sudo rm -rf /usr/local/go && sudo tar -C /usr/local -xzf go1.27.1.linux-amd64.tar.gz
   echo 'export PATH=$PATH:/usr/local/go/bin' >> ~/.bashrc && source ~/.bashrc
   ```
5. Clone o repositório dentro do Ubuntu (por exemplo em `~`, não em `C:\`) e suba o sistema. Informe o IP do Windows na rede: `ipconfig`, linha *Endereço IPv4*.
   ```sh
   cd ~ && git clone https://github.com/NicolasPaterno/LarpSpeak.git && cd LarpSpeak
   make build && make start RELAY_HOST=192.168.0.10     # só nesta máquina: RELAY_HOST=127.0.0.1
   ```
6. Para outras máquinas entrarem, libere o firewall (PowerShell como administrador):
   ```powershell
   New-NetFirewallRule -DisplayName larpspeak-tcp -Direction Inbound -Protocol TCP -LocalPort 8080,8081,8443 -Action Allow
   New-NetFirewallRule -DisplayName larpspeak-udp -Direction Inbound -Protocol UDP -LocalPort 40000,40001,50000,50001 -Action Allow
   ```

No Windows 10, use o navegador: o áudio do cliente de terminal depende do WSLg, que só existe no Windows 11.

## Uso

| Comando | O que faz |
|---|---|
| `make build` | imagens dos serviços e o cliente de voz (`bin/voice-client`) |
| `make start` | sobe tudo; a voz fica acessível no IP da máquina (`RELAY_HOST=<ip>` para escolher outro) |
| `make stop` / `make start` | recria o ambiente do zero (o MiniStack guarda tudo em memória) |
| `make clean` | apaga volumes, imagens e o binário do cliente |
| `make ps`, `make logs [SERVICE=...]` | estado e logs dos contêineres |
| `make test` | testes unitários (Go e C#) |
| `make help` | lista todos os comandos |

As outras configurações ficam no `.env`, que você cria copiando o `.env.example`: latência e taxa de falha do relay, tamanho da chamada e número de réplicas.

Os recursos AWS são criados pelo `infra/init/init.sh` a cada subida, nunca à mão. O comando `docker compose up --build` sozinho também sobe o sistema, mas sem as portas UDP de voz.

| Endpoint | URL |
|---|---|
| cliente web | http://localhost:8080 (HTTPS em `https://<RELAY_HOST>:8443` depois de `make certs`) |
| call-signaling | http://localhost:8081/health |
| audit-vault | http://localhost:8083/health e :8084, uma porta por réplica (o autoescalador usa :8085 a :8087) |
| Jaeger (traces) | http://localhost:16686 |
| voz, terminal (UDP) | `<RELAY_HOST>:40000`, `:40001` |
| voz, navegador (WebRTC) | `<RELAY_HOST>:50000`, `:50001` |

Não exponha a porta 4566 (MiniStack): ela dá acesso total aos dados, sem senha.

A porta 8081 usa HTTP sem criptografia, então a senha do cliente de terminal trafega aberta na rede.

## Chamadas

**Login:** toda chamada exige conta.
- **Criação:** a conta é criada na tela de cadastro do cliente web. Nos comandos `make`, é criada automaticamente no primeiro uso, com a senha de `LARPSPEAK_PASSWORD` (padrão `larpspeak-demo`).
- **Tokens:** o token de acesso é um JWT Ed25519. A chave fica no Secrets Manager. O token dura 5 min e é renovado por um cookie httpOnly.

**Navegador:**
1. Abra http://localhost:8080 e crie uma conta.
2. Clique em **Abrir canal** e permita o microfone.
3. Envie o link ou convide alguém pelo nome de usuário.

Para testar com dois usuários na mesma máquina, abra o segundo em http://127.0.0.1:8080 ou numa janela anônima.

Atalhos na chamada:
- `M`: microfone;
- `D`: ensurdecer;
- Espaço: apertar para falar;
- `I`: convidar;
- `O`: painel de operação (RTT, jitter, perda e eventos).

Para pessoas em outras máquinas, o navegador exige HTTPS:
1. Rode `make certs`.
2. Rode `docker compose up -d --force-recreate web`.
3. Nas outras máquinas, abra `https://<RELAY_HOST>:8443`.

**Terminal** (use fones de ouvido, porque não há cancelamento de eco):

```sh
make call   ME=ana INVITE=bob,carl MAX=5   # cria e convida
make listen ME=bob                          # espera o convite e entra
make join   ME=carl CALL=<callId>           # entra direto
```

Dentro da chamada, digite um comando e tecle Enter:
- `m`: microfone;
- `d`: deafen;
- `i <usuário>`: convidar;
- `q`: sair.

De outro terminal: `make mute`, `make deafen`, `make invite`, `make leave` e `make status`, com `ME=` e `CALL=`.

Opções do cliente:
- `MUTE=1` e `DEAFEN=1`: já entra assim;
- `NOMIC=1`: só ouve;
- `LOSS=0.1`: descarta 10% dos pacotes;
- `SERVER=http://<ip>:8081`: cliente rodando em outra máquina.

O cliente de terminal (PCM) e o navegador (Opus) não se ouvem na mesma chamada.

## Cenários de falha (F1–F8)

Cada script provoca a falha, mostra logs e o estado dos bancos, e restaura a configuração ao terminar. Rode com `make start` no ar.

No macOS, evite que a máquina durma durante os cenários longos (por exemplo, `caffeinate -i make test_case8`).

| Comando | Cenário | Resultado demonstrado |
|---|---|---|
| `make test_case1` | Compensação | relay falhando 100%: chamada FAILED, vaga liberada, cliente notificado (SSE) |
| `make test_case2` | Serviço morre no meio | `docker kill` na réplica que processa: reentrega, uma única alocação |
| `make test_case3` | Mensagem duplicada | mesmo `messageId` 5×: 1 efeito |
| `make test_case4` | Mensagem venenosa | 5 tentativas e DLQ (~2,5 min); as demais mensagens seguem |
| `make test_case5` | Corrida pelo recurso | 100 joins em 10 vagas: exatamente 10 aceitos |
| `make test_case6` | Broker fora do ar | MiniStack pausado 30 s: reconexão sozinha, outbox drena, nada perdido |
| `make test_case7` | Resposta tardia | relay mais lento que o timeout: saga compensa e libera o relay atrasado |
| `make test_case8` | Escala horizontal | 3 réplicas na mesma fila: carga dividida, sem duplicidade |

`make test_audit` roda os mesmos cenários no audit-vault, com chamadas WebRTC reais.

`make kill_relay` derruba o pod que hospeda uma chamada para mostrar o failover: a chamada muda de relay em ~3 s.

## Bônus

Cada comando provoca o cenário, imprime a evidência e termina com código 0 quando passa. Rode com o sistema no ar.

`make bonus-all` roda os cinco em sequência. O de IaC vai por último, porque apaga o ambiente (`down -v`).

As decisões estão em [ARCHITECTURE.md](ARCHITECTURE.md), D27 a D31.

| Comando | Bônus | Evidência |
|---|---|---|
| `make bonus-versioning` | Versionamento de eventos | `ParticipantJoined` v1 e v2 na mesma chamada; o media-relay, sem mudança no código, e o audit-vault consomem as duas versões; DLQs sem mudança |
| `make bonus-cqrs` | CQRS | `GET /audit/calls` lê só a tabela `audit-call-view` (modelo de leitura), separada do log `audit-records`; 5 reentregas do mesmo evento deixam a view idêntica |
| `make bonus-autoscale` | Autoescala pela fila | backlog de 3000 mensagens: o audit-vault vai de 2 para 5 réplicas em ~20 s e volta a 2 depois de 60 s com a fila vazia; `audit-processed` cresce exatamente 3000 |
| `make bonus-iac` | Infraestrutura como código | Terraform recria os 35 recursos do zero; o `init.sh` rodado depois não muda nada; o segundo `apply` dá `No changes`; health e F3 passam |
| `make bonus-tracing` | Tracing (OpenTelemetry) | um `POST /calls` gera 1 trace com 8 spans nos 3 serviços, propagado pelo outbox e por SQS/SNS; o script imprime o link do Jaeger |

Observações:

- **Versionamento:**
  - `PARTICIPANT_JOINED_VERSION` escolhe a versão publicada (padrão 2; com 1 volta o payload antigo).
  - Uma mudança aditiva mantém o tipo e soma 1 na versão.
  - Consumidores ignoram campos desconhecidos.
- **Autoescala:**
  - `make autoscale` liga o autoescalador. A cada 5 s ele usa 1 réplica a cada 50 mensagens na fila, de 2 a 5.
  - Sem uma queda, 2 réplicas drenam a fila tão rápido quanto o envio (~170 msg/s). Por isso a demo para o audit-vault primeiro, para acumular o backlog.
  - **Atenção:** o autoescalador monta `/var/run/docker.sock`, o que equivale a acesso root à máquina. Use só na demo local. Ele não sobe com `make start`.
- **IaC:**
  - O Terraform (`infra/terraform`) é um caminho paralelo; o `make start` continua usando o `init.sh`.
  - Os providers vêm na imagem, então o `apply` funciona sem internet.
  - Os segredos ficam no estado do Terraform (volume `tfstate`, apagado por `down -v`). Isso só é aceitável no emulador.
  - A demo termina sem as portas de voz. Rode `make start` para voltar ao modo de voz.
- **Tracing:** sem `OTEL_EXPORTER_OTLP_ENDPOINT` o tracing fica desligado. Com o Jaeger fora do ar, os serviços continuam funcionando.

## Documentação

- [ARCHITECTURE.md](ARCHITECTURE.md): arquitetura completa (serviços, mensagens, decisões D1–D31, R1–R6, F1–F8)
- [docs/architecture.md](docs/architecture.md): resumo da arquitetura
- [presentation/COMO-FUNCIONA.md](presentation/COMO-FUNCIONA.md): explicação didática do projeto
- [presentation/DEMO-LAN.md](presentation/DEMO-LAN.md): chamada real entre dois computadores
- [contracts/](contracts/): esquemas das mensagens (envelope e eventos)
