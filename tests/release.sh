#!/usr/bin/env bash
# Exercise the real publish and deploy scripts with a disposable Compose app.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
export APP_DIR="$tmp/app"
export APP_NAME="fleet-release-test-$$" PORT=19693 HEALTH_PATH=/health MIGRATE_SERVICE=migrate
export COMPOSE_PROJECT_NAME="$APP_NAME"
export GITHUB_OUTPUT="$tmp/output" GITHUB_STEP_SUMMARY="$tmp/summary"
export GITHUB_RUN_ID=99 GITHUB_RUN_ATTEMPT=1
export DOCKER_REAL
DOCKER_REAL="$(command -v docker)"
registry_name="$APP_NAME-registry"
registry=127.0.0.1:12003
first="" second=""

cleanup() {
  (cd "$APP_DIR" && IMAGE_TAG="${first:-test}" "$DOCKER_REAL" compose down --remove-orphans) >/dev/null 2>&1 || true
  "$DOCKER_REAL" rm -f "$registry_name" >/dev/null 2>&1 || true
  for name in "$APP_NAME" "$APP_NAME-migrate"; do
    for tag in "$first" "$second"; do
      if [[ -n "$tag" ]]; then
        "$DOCKER_REAL" image rm "$registry/$name:$tag" >/dev/null 2>&1 || true
      fi
    done
  done
  rm -rf "$tmp"
}
trap cleanup EXIT

mkdir "$APP_DIR" "$tmp/bin"
cat > "$tmp/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
printf '%s\t%s\n' "${IMAGE_TAG:-}" "$*" >> "$DOCKER_TRACE"
if [[ "$*" == "image prune "* ]]; then exit 0; fi
exec "$DOCKER_REAL" "$@"
DOCKER
cat > "$tmp/bin/sleep" <<'SLEEP'
#!/usr/bin/env bash
exec /bin/sleep .1
SLEEP
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH" DOCKER_TRACE="$tmp/docker.trace"
cd "$APP_DIR"

cat > Dockerfile <<'DOCKERFILE'
FROM busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
ARG SITE
RUN mkdir /site && if [ "$SITE" = good ]; then echo previous-release > /site/health; fi
CMD ["httpd", "-f", "-p", "8080", "-h", "/site"]
DOCKERFILE
cat > compose.yml <<'COMPOSE'
services:
  app:
    image: 127.0.0.1:12003/${APP_NAME}:${IMAGE_TAG:-latest}
    build:
      context: .
      args:
        SITE: ${SITE:-good}
    ports: ["127.0.0.1:${PORT}:8080"]
  migrate:
    profiles: [migrate]
    image: 127.0.0.1:12003/${APP_NAME}-migrate:${IMAGE_TAG:-latest}
    build:
      context: .
      args:
        SITE: migration
    command: [echo, migration-run]
COMPOSE

git init -q
git -c user.name=Fixture -c user.email=fixture@example.invalid commit --quiet --allow-empty -m Fixture
export GITHUB_SHA
GITHUB_SHA="$(git rev-parse HEAD)"
first="sha-$GITHUB_SHA-$GITHUB_RUN_ID-1"
second="sha-$GITHUB_SHA-$GITHUB_RUN_ID-2"

docker run -d --name "$registry_name" --label docker-fleet=shared-pipeline-regression \
  -p 127.0.0.1:12003:5000 registry:3@sha256:82f6ff4a7f982960c8aa51617fea3aabc485df6e55cce80d22deb1de36f1bc3c
for _ in {1..20}; do
  if curl -fsS "http://$registry/v2/" >/dev/null 2>&1; then break; fi
  /bin/sleep .2
done

export IMAGE_TAG="$first" SITE=good
bash "$repo/publish/publish.sh"
first_digests="$(sed -n 's/^digests=//p' "$GITHUB_OUTPUT")"
[[ "$(jq length <<< "$first_digests")" == 2 ]]
DIGESTS="$first_digests" bash "$repo/publish/verify.sh"
ALSO_PORTS="$PORT" bash "$repo/deploy/deploy.sh"
[[ "$(curl -fsS "http://127.0.0.1:$PORT/health")" == "previous-release" ]]

export IMAGE_TAG="$second" SITE=bad GITHUB_RUN_ATTEMPT=2
: > "$GITHUB_OUTPUT"
bash "$repo/publish/publish.sh"
second_digests="$(sed -n 's/^digests=//p' "$GITHUB_OUTPUT")"
DIGESTS="$second_digests" bash "$repo/publish/verify.sh"
IMAGE_TAG="$first" DIGESTS="$first_digests" bash "$repo/publish/verify.sh"

first_digest="$(jq -r --arg image "$registry/$APP_NAME:$first" '.[$image]' <<< "$first_digests")"
second_digest="$(jq -r --arg image "$registry/$APP_NAME:$second" '.[$image]' <<< "$second_digests")"
[[ "$first_digest" != "$second_digest" ]]
if DIGESTS="$(jq -cn --arg image "$registry/$APP_NAME:$second" --arg digest "$first_digest" '{($image):$digest}')" \
  bash "$repo/publish/verify.sh"; then
  echo 'Expected a preflight digest mismatch to fail' >&2
  exit 1
fi
if bash "$repo/deploy/deploy.sh"; then
  echo 'Expected unhealthy release to fail after rollback' >&2
  exit 1
fi

[[ "$(curl -fsS "http://127.0.0.1:$PORT/health")" == "previous-release" ]]
[[ "$(cat .env)" == "IMAGE_TAG=$first" ]]
[[ "$(docker inspect -f '{{.Config.Image}}' "$(docker compose ps -q app)")" == "$registry/$APP_NAME:$first" ]]
python3 - "$DOCKER_TRACE" "$first" "$second" <<'PY'
from pathlib import Path
import sys

trace, first, second = sys.argv[1:]
entries = [line.split("\t", 1) for line in Path(trace).read_text().splitlines()]
assert [tag for tag, cmd in entries if cmd == "compose --profile migrate build"] == [first, second]
cutover = [
    (tag, cmd) for tag, cmd in entries
    if cmd in {"compose run --rm --no-deps migrate", "compose up -d --remove-orphans"}
]
assert cutover == [
    (first, "compose run --rm --no-deps migrate"),
    (first, "compose up -d --remove-orphans"),
    (second, "compose run --rm --no-deps migrate"),
    (second, "compose up -d --remove-orphans"),
    (first, "compose up -d --remove-orphans"),
], cutover
PY

if IMAGE_TAG="$first" ALSO_PORTS=19694 bash "$repo/deploy/deploy.sh"; then
  echo 'Expected a release whose second app does not answer to fail' >&2
  exit 1
fi
echo 'Single-build publishing, digest preflight, migration order, and live rollback passed.'
