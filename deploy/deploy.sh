#!/usr/bin/env bash
set -euo pipefail
cd "$APP_DIR"
echo "== deploy $APP_NAME $IMAGE_TAG -> $APP_DIR"
if [[ "$(git rev-parse HEAD)" != "$GITHUB_SHA" ]]; then
  echo "::error::server checkout is at $(git rev-parse --short HEAD), expected ${GITHUB_SHA:0:12} (build job did not run here?)"
  exit 1
fi
# Every port here has to answer before the release counts as healthy.
urls=()
for candidate in $PORT ${ALSO_PORTS:-}; do
  if [[ ! "$candidate" =~ ^[1-9][0-9]*$ ]]; then
    echo "::error::not a port: $candidate"
    exit 1
  fi
  urls+=("http://127.0.0.1:${candidate}${HEALTH_PATH}")
done
# The tag serving now, for the rollback below. The running containers
# are the truth;
# .env is the fallback when nothing runs.
touch .env; chmod 600 .env
prev_tag=""
for c in $(docker compose ps -q 2>/dev/null); do
  t="$(docker inspect -f '{{.Config.Image}}' "$c")"
  if [[ "${t##*:}" == sha-* ]]; then prev_tag="${t##*:}"; break; fi
done
[[ -n "$prev_tag" ]] || prev_tag="$(sed -n 's/^IMAGE_TAG=//p' .env | tail -n 1)"
echo "serving before: ${prev_tag:-none}"

# Pin the deployed artifact for plain compose commands and rollbacks.
pin_tag() {
  python3 - "$1" <<'PYENV'
from pathlib import Path
import sys
from tempfile import NamedTemporaryFile

env = Path(".env")
lines = env.read_text().splitlines(keepends=True)
settings = "".join(line for line in lines if not line.startswith("IMAGE_TAG="))
if settings and not settings.endswith("\n"):
    settings += "\n"
with NamedTemporaryFile(dir=env.parent, delete=False, mode="w") as pending:
    path = Path(pending.name)
    try:
        pending.write(settings + f"IMAGE_TAG={sys.argv[1]}\n")
        pending.close()
        path.replace(env)
    finally:
        path.unlink(missing_ok=True)
PYENV
}
docker compose --profile migrate pull --quiet
# Migrations run from the built image, before cutover, so new code
# never meets an old schema. Idempotent, never at container start.
if [[ -n "$MIGRATE_SERVICE" ]]; then
  docker compose run --rm --no-deps "$MIGRATE_SERVICE"
fi
pin_tag "$IMAGE_TAG"

healthy() {
  local i url waiting
  for i in $(seq 1 45); do
    waiting=()
    for url in "${urls[@]}"; do
      curl -sf -o /dev/null --max-time 5 "$url" || waiting+=("$url")
    done
    if [[ ${#waiting[@]} -eq 0 ]]; then
      echo "healthy after ${i} attempt(s): ${urls[*]}"
      return 0
    fi
    sleep 2
  done
  echo "::error::not healthy: ${waiting[*]}"
  return 1
}
if ! docker compose up -d --remove-orphans || ! healthy; then
  echo "::error::$APP_NAME $IMAGE_TAG did not become healthy; recent logs:"
  docker compose logs --tail=80 || true
  if [[ -n "$prev_tag" && "$prev_tag" != "$IMAGE_TAG" ]]; then
    # Migrations already ran; schema rollbacks stay manual.
    echo "== rolling back $APP_NAME to $prev_tag"
    pin_tag "$prev_tag"
    # The job env sets IMAGE_TAG, which outranks .env for compose.
    IMAGE_TAG="$prev_tag" docker compose up -d --remove-orphans
    if healthy; then
      echo "::error::rolled back to $prev_tag, which is serving; $IMAGE_TAG is not deployed"
    else
      echo "::error::rollback to $prev_tag is not healthy either"
    fi
  else
    echo "::error::no earlier tag to roll back to"
  fi
  exit 1
fi
docker image prune -af --filter "until=168h" | tail -n 1
echo "== deploy $APP_NAME done"
