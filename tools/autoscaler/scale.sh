#!/usr/bin/env bash
# Queue-depth autoscaler for audit-vault (B3). Every SCALE_INTERVAL_S: read the backlog of SCALE_QUEUES,
# compute the replicas it needs and apply them with `docker compose --scale`. Up at once, down after a cooldown.
# `scale.sh --selftest` checks the decision logic without Docker or AWS.
set -euo pipefail

INTERVAL=${SCALE_INTERVAL_S:-5}
QUEUES=${SCALE_QUEUES:-audit-vault-call-events audio-chunks}
TARGET=${SCALE_TARGET_PER_REPLICA:-50}
MIN=${SCALE_MIN:-2}
MAX=${SCALE_MAX:-5}
COOLDOWN=${SCALE_DOWN_COOLDOWN_S:-60}
SERVICE=audit-vault

# desired DEPTH: clamp(ceil(DEPTH / TARGET), MIN, MAX)
desired() {
  local n=$((($1 + TARGET - 1) / TARGET))
  ((n < MIN)) && n=$MIN
  ((n > MAX)) && n=$MAX
  echo "$n"
}

# decide CURRENT DESIRED BELOW_SINCE NOW -> "ACTION TARGET BELOW_SINCE"
# BELOW_SINCE is when desired < current started to hold (- = not holding).
decide() {
  local cur=$1 want=$2 since=$3 now=$4
  if ((want > cur)); then echo "up $want -"
  elif ((want == cur)); then echo "hold $cur -"
  elif [ "$since" = - ]; then echo "hold $cur $now"
  elif ((now - since >= COOLDOWN)); then echo "down $want -"
  else echo "hold $cur $since"
  fi
}

selftest() {
  local TARGET=50 MIN=2 MAX=5 COOLDOWN=60 fails=0
  check() { [ "$2" = "$3" ] && echo "ok   $1" || { echo "FAIL $1: got '$2' want '$3'"; fails=$((fails + 1)); }; }
  check "empty queue -> min"           "$(desired 0)"    2
  check "ceil 101/50 = 3"              "$(desired 101)"  3
  check "exact 150/50 = 3"             "$(desired 150)"  3
  check "flood -> max"                 "$(desired 3000)" 5
  check "up at once"                   "$(decide 2 5 - 100)"   "up 5 -"
  check "steady -> hold"               "$(decide 3 3 40 100)"  "hold 3 -"
  check "below starts the cooldown"    "$(decide 5 2 - 100)"   "hold 5 100"
  check "below inside the cooldown"    "$(decide 5 2 100 159)" "hold 5 100"
  check "below after the cooldown"     "$(decide 5 2 100 160)" "down 2 -"
  check "load back resets the cooldown" "$(decide 5 5 100 130)" "hold 5 -"
  ((fails == 0)) && echo "selftest passed" || { echo "selftest: $fails failed"; return 1; }
}
[ "${1:-}" = --selftest ] && { selftest; exit; }

aws() { command aws --endpoint-url "$AWS_ENDPOINT_URL" --output text "$@"; }
compose() { docker compose -f /project/docker-compose.yml -f /project/tools/autoscaler/ports.yml -p "$COMPOSE_PROJECT_NAME" "$@"; }

depth() { # visible + in flight, summed over QUEUES
  local total=0 q url vals v
  for q in $QUEUES; do # explicit returns: errexit is off inside `if d=$(depth)`, and a failed read must not look like an empty queue
    url=$(aws sqs get-queue-url --queue-name "$q" --query QueueUrl) || return 1
    vals=$(aws sqs get-queue-attributes --queue-url "$url" \
      --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible \
      --query 'Attributes.[ApproximateNumberOfMessages,ApproximateNumberOfMessagesNotVisible]') || return 1
    for v in $vals; do
      total=$((total + v))
    done
  done
  echo "$total"
}

echo "autoscaler: service=$SERVICE queues=[$QUEUES] target=$TARGET/replica min=$MIN max=$MAX cooldown=${COOLDOWN}s every ${INTERVAL}s"
since=-
while true; do
  if d=$(depth) && cur=$(compose ps -q "$SERVICE" | wc -l); then
    want=$(desired "$d")
    read -r action target since < <(decide "$cur" "$want" "$since" "$(date +%s)")
    echo "depth=$d current=$cur desired=$want action=$action"
    if [ "$action" != hold ]; then
      compose up -d --no-deps --no-build --no-recreate --scale "$SERVICE=$target" "$SERVICE" >/dev/null 2>&1 ||
        echo "WARN: scaling $SERVICE to $target failed"
    fi
  else
    echo "WARN: could not read queue depth or replica count; retrying"
  fi
  sleep "$INTERVAL"
done
