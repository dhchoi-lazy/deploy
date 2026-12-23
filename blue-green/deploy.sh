#!/usr/bin/env bash
# Contract: host-network app service accepts APP_PORT and APP_CONTAINER_NAME.
# Bootstrap the gateway and point external/local callers at PORT before opting in.
set -Eeuo pipefail
: "${APP_NAME:?}" "${APP_DIR:?}" "${PORT:?}" "${BLUE_PORT:?}" "${GREEN_PORT:?}"
HEALTH_PATH="${HEALTH_PATH:-/}"
GATEWAY_IMAGE="${GATEWAY_IMAGE:-nginx@sha256:970364228b1e4f932abc22d321932816782cca8a20b85a77552a7cfe9acfb3b5}"
# How long a retired nginx worker may finish its requests. Keep it above the
# 900s proxy timeouts, so only streams that never go quiet reach the limit.
DRAIN_SECONDS="${DRAIN_SECONDS:-930}"
HEALTH_ATTEMPTS="${HEALTH_ATTEMPTS:-45}"
[[ "$APP_NAME" =~ ^[a-z0-9][a-z0-9-]*$ ]]
for number in "$PORT" "$BLUE_PORT" "$GREEN_PORT" "$DRAIN_SECONDS" "$HEALTH_ATTEMPTS"; do
  [[ "$number" =~ ^[1-9][0-9]*$ ]]
done
[[ "$PORT" != "$BLUE_PORT" && "$PORT" != "$GREEN_PORT" && "$BLUE_PORT" != "$GREEN_PORT" ]]
cd "$APP_DIR"
state_dir="$APP_DIR/.deploy"
mkdir -p "$state_dir"
# Shared with bootstrap/manual invocations; the host-mounted path works in runners.
exec 9>"$state_dir/lock"
flock -n 9 || { echo 'Another deployment owns the lock'; exit 1; }
gateway="$APP_NAME-gateway"
config="$state_dir/nginx.conf"
healthy() {
  local port="$1" attempt
  for ((attempt=1; attempt<=HEALTH_ATTEMPTS; attempt++)); do
    if curl -fsS -o /dev/null --max-time 5 "http://127.0.0.1:$port$HEALTH_PATH"; then return 0; fi
    sleep 2
  done
  return 1
}
write_config() {
  local slot="$1" backend="$2" target="$3"
  cat > "$target" <<NGINX
# active-slot: $slot
worker_processes 2;
worker_shutdown_timeout ${DRAIN_SECONDS}s;
pid /tmp/nginx.pid;
error_log /dev/stderr notice;
events { worker_connections 1024; }
http {
  access_log /dev/stdout;
  map \$http_x_forwarded_proto \$forwarded_proto { default \$http_x_forwarded_proto; '' \$scheme; }
  map \$http_upgrade \$connection_upgrade { default upgrade; '' ''; }
  server {
    listen $PORT;
    add_header X-Deployment-Slot $slot always;
    location / {
      proxy_pass http://127.0.0.1:$backend;
      proxy_http_version 1.1;
      proxy_set_header Host \$http_host;
      proxy_set_header X-Forwarded-Host \$http_host;
      proxy_set_header X-Forwarded-Proto \$forwarded_proto;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header Upgrade \$http_upgrade;
      proxy_set_header Connection \$connection_upgrade;
      proxy_buffering off;
      proxy_read_timeout 900s;
      proxy_send_timeout 900s;
      client_max_body_size 20m;
    }
  }
}
NGINX
}
reload() {
  docker exec "$gateway" nginx -t -c /etc/blue-green/nginx.conf
  docker exec "$gateway" nginx -s reload -c /etc/blue-green/nginx.conf
}
drained() {
  # Old nginx workers exit only after their in-flight requests finish.
  local processes
  # Docker top requires the PID column, even when only args are inspected.
  processes="$(docker top "$gateway" -eo pid,args)" || return 1
  [[ "$processes" != *'worker process is shutting down'* ]]
}
drained_within() {
  local limit="$1" start=$SECONDS
  while ! drained; do
    if ((SECONDS - start >= limit)); then return 1; fi
    sleep 2
  done
}
close_retired() {
  docker exec -i "$gateway" sh -s <<'SH'
for process in /proc/[0-9]*; do
  case "$(tr '\0' ' ' 2>/dev/null < "$process/cmdline")" in
    'nginx: worker process is shutting down'*) kill -TERM "${process#/proc/}" ;;
  esac
done
SH
}
wait_drain() {
  # nginx closes what is left at DRAIN_SECONDS; allow a little longer to see it.
  if drained_within "$((DRAIN_SECONDS + 10))"; then return 0; fi
  # A worker keeps the config it started with, so one from before
  # worker_shutdown_timeout never closes a stream. Apply the same limit here.
  echo "Closing requests still open after ${DRAIN_SECONDS}s"
  close_retired || return 1
  drained_within 10
}
if [[ "${1:-}" == bootstrap ]]; then
  if docker inspect "$gateway" >/dev/null 2>&1; then
    healthy "$PORT"
    exit
  fi
  healthy "$BLUE_PORT"
  write_config blue "$BLUE_PORT" "$config"
  docker run --rm --network host -v "$state_dir:/etc/blue-green:ro" "$GATEWAY_IMAGE" nginx -t -c /etc/blue-green/nginx.conf
  docker run -d --name "$gateway" --network host --restart unless-stopped \
    --memory 128m --pids-limit 128 --security-opt no-new-privileges:true \
    --log-opt max-size=10m --log-opt max-file=3 \
    -v "$state_dir:/etc/blue-green:ro" "$GATEWAY_IMAGE" nginx -g 'daemon off;' -c /etc/blue-green/nginx.conf
  healthy "$PORT"
  echo "Gateway ready on $PORT; route all callers here before enabling blue-green deploy."
  exit
fi
: "${IMAGE_TAG:?}"
[[ -f "$config" ]] || { echo 'Bootstrap and route the gateway first'; exit 1; }
healthy "$PORT"
wait_drain || { echo 'Previous requests are still draining; both slots preserved'; exit 1; }
active="$(sed -n 's/^# active-slot: //p' "$config")"
case "$active" in
  blue) next=green; next_port="$GREEN_PORT"; old_container="$APP_NAME-app"; next_container="$APP_NAME-green"; project="$APP_NAME-green" ;;
  green) next=blue; next_port="$BLUE_PORT"; old_container="$APP_NAME-green"; next_container="$APP_NAME-app"; project="$APP_NAME" ;;
  *) echo 'Invalid active slot'; exit 1 ;;
esac
curl -fsS --max-time 5 -D "$state_dir/headers" -o /dev/null "http://127.0.0.1:$PORT$HEALTH_PATH"
grep -qi "^X-Deployment-Slot: $active" "$state_dir/headers" || { echo 'Gateway config and running workers disagree; preserve both slots'; exit 1; }
prev_image="$(docker inspect -f '{{.Config.Image}}' "$old_container")"
[[ "$(docker inspect -f '{{.State.Running}}' "$old_container")" == true ]]
cp "$config" "$state_dir/previous.conf"
switched=false
committed=false
rollback() {
  local result=$?
  trap - EXIT INT TERM
  if [[ "$committed" == false && "$switched" == true ]]; then
    echo "Restoring $active after failed cutover"
    cp "$state_dir/previous.conf" "$state_dir/restore.conf"
    mv "$state_dir/restore.conf" "$config"
    reload || echo 'ERROR: gateway rollback reload failed; both app slots retained'
  fi
  exit "$result"
}
trap rollback EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
export APP_PORT="$next_port" APP_CONTAINER_NAME="$next_container"
# Pull and migrate without touching the serving slot. Additive schemas only.
docker compose -p "$project" --profile migrate pull --quiet
if [[ -n "${MIGRATE_SERVICE:-}" ]]; then
  docker compose -p "$project" run --rm --no-deps "$MIGRATE_SERVICE"
fi
docker compose -p "$project" up -d --no-deps app
healthy "$next_port"
write_config "$next" "$next_port" "$state_dir/candidate.conf"
docker exec "$gateway" nginx -t -c /etc/blue-green/candidate.conf
switched=true
mv "$state_dir/candidate.conf" "$config"
reload
# nginx reload is asynchronous; prove a new worker serves the selected slot.
selected=false
for ((attempt=1; attempt<=20; attempt++)); do
  if curl -fsS --max-time 5 -D "$state_dir/headers" -o /dev/null "http://127.0.0.1:$PORT$HEALTH_PATH" &&
    grep -qi "^X-Deployment-Slot: $next" "$state_dir/headers"; then
    selected=true; break
  fi
  sleep 1
done
[[ "$selected" == true ]]
healthy "$PORT"
# Publish operational defaults only after the gateway has confirmed cutover.
python3 - "$IMAGE_TAG" "$next_port" "$next_container" "$project" <<'PY'
import os, pathlib, sys
path = pathlib.Path('.env')
keys = dict(zip(('IMAGE_TAG', 'APP_PORT', 'APP_CONTAINER_NAME', 'COMPOSE_PROJECT_NAME'), sys.argv[1:]))
lines = [line for line in path.read_text().splitlines() if line.split('=', 1)[0] not in keys]
path.write_text('\n'.join(lines + [f'{key}={value}' for key, value in keys.items()]) + '\n')
os.chmod(path, 0o600)
PY
committed=true
if wait_drain; then
  docker stop --time 30 "$old_container"
else
  echo 'Requests still draining; previous slot remains running and cannot be reused yet'
fi
printf 'Deployed %s to %s; previous image: %s\n' "$IMAGE_TAG" "$next" "$prev_image"
