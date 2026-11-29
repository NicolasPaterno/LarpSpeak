# Queue-depth autoscaler: Docker CLI + Compose (docker:cli) plus the AWS CLI. Needs the Docker socket.
FROM docker:29.10.1-cli
RUN apk add --no-cache aws-cli bash
COPY scale.sh /scale.sh
ENTRYPOINT ["bash", "/scale.sh"]
