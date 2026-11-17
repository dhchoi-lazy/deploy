#!/usr/bin/env bash
# Use a sibling file so failed renders leave the current release pins intact.
set -euo pipefail
: "${APP_DIR:?}" "${INFISICAL_PROJECT_ID:?}"
cd "$APP_DIR"
umask 077
temp="$(mktemp -d .env.render.XXXXXXXX)"
trap 'rm -rf "$temp"' EXIT
renderer="${1:-/home/dhchoi/infra/scripts/render-env-infisical.sh}"
"$renderer" "$INFISICAL_PROJECT_ID" prod "$temp/new"

python3 - "$temp/new" <<'PY'
from pathlib import Path
import sys

pins = {b"IMAGE_TAG", b"APP_PORT", b"APP_CONTAINER_NAME", b"COMPOSE_PROJECT_NAME"}
current = Path(".env")
rendered = Path(sys.argv[1])

# Deployment settings are owned by cutover, even when Infisical defines them.
if current.is_file():
    old_lines = current.read_bytes().splitlines(keepends=True)
    old_pins = [line.rstrip(b"\r\n") + b"\n" for line in old_lines if line.partition(b"=")[0] in pins]
else:
    old_pins = []
new_lines = rendered.read_bytes().splitlines(keepends=True)
new_settings = b"".join(line for line in new_lines if line.partition(b"=")[0] not in pins)
if new_settings and not new_settings.endswith(b"\n"):
    new_settings += b"\n"
rendered.write_bytes(new_settings + b"".join(old_pins))
PY

if [[ -f .env && ! -e .env.pre-infisical ]]; then
  cp .env .env.pre-infisical
fi
chmod 600 "$temp/new"
mv "$temp/new" .env
