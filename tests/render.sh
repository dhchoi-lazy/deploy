#!/usr/bin/env bash
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export APP_DIR
APP_DIR="$(mktemp -d)"
trap 'rm -rf "$APP_DIR"' EXIT
cd "$APP_DIR"
export INFISICAL_PROJECT_ID=fixture
cat > fake-render <<'RENDER'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == fixture && "$2" == prod ]]
printf 'CUSTOM_VALUE=updated\nIMAGE_TAG=ignore\nAPP_PORT=9999\n' > "$3"
if [[ "${RENDER_FAIL:-}" == 1 ]]; then exit 1; fi
RENDER
chmod +x fake-render

printf 'CUSTOM_VALUE=previous\nIMAGE_TAG=sha-previous\nAPP_PORT=1234\nAPP_CONTAINER_NAME=still-serving\nCOMPOSE_PROJECT_NAME=existing-slot' > .env
cp .env expected-backup
if RENDER_FAIL=1 bash "$repo/publish/render.sh" "$APP_DIR/fake-render"; then
  echo 'Expected failed renderer to fail the action' >&2
  exit 1
fi
cmp .env expected-backup

bash "$repo/publish/render.sh" "$APP_DIR/fake-render"
cmp expected-backup .env.pre-infisical
diff -u <(printf 'CUSTOM_VALUE=updated\nIMAGE_TAG=sha-previous\nAPP_PORT=1234\nAPP_CONTAINER_NAME=still-serving\nCOMPOSE_PROJECT_NAME=existing-slot\n') .env
bash "$repo/publish/render.sh" "$APP_DIR/fake-render"
cmp expected-backup .env.pre-infisical
echo 'Atomic render preserved the active release and original backup.'
