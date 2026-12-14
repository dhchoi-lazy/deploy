#!/usr/bin/env bash
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
runner="$repo/verify/run/run.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

make_workspace() {
  local dir
  dir="$(mktemp -d "$tmp/ws.XXXXXX")"
  (cd "$dir" && pwd -P)
}

install_fake_verify() {
  local target="$1"
  mkdir -p "$(dirname "$target")"
  cat > "$target" <<'BIN'
#!/usr/bin/env bash
set -euo pipefail
printf 'cwd=%s\nargs=%s\n' "$PWD" "$*" > "$VERIFY_TRACE"
exit "${FAKE_VERIFY_EXIT:-0}"
BIN
  chmod +x "$target"
}

# 1. No verify config at repository root -> skips cleanly without invoking verify.
ws="$(make_workspace)"
trace="$tmp/no-config.trace"
install_fake_verify "$ws/node_modules/.bin/verify"
out="$(WORKSPACE="$ws" VERIFY_TRACE="$trace" bash "$runner")"
[[ "$out" == *"no feature map found, skipped"* ]]
[[ ! -e "$trace" ]]

# 2. All 4 config filenames detected at repo root in priority order.
for cfg in \
  ".verify/features.yaml" \
  ".verify/features.yml" \
  "verify.features.yaml" \
  "verify.features.yml"; do
  ws="$(make_workspace)"
  mkdir -p "$(dirname "$ws/$cfg")"
  printf 'schemaVersion: verify.features/v1\n' > "$ws/$cfg"
  install_fake_verify "$ws/node_modules/.bin/verify"
  trace="$tmp/cfg-$(tr '/.' '__' <<< "$cfg").trace"
  WORKSPACE="$ws" VERIFY_TRACE="$trace" bash "$runner" >/dev/null
  grep -Fx "cwd=$ws" "$trace" >/dev/null
  grep -Fx "args=run --config $cfg --project-root $ws" "$trace" >/dev/null
done

# Priority test when multiple config files exist simultaneously (and non-file directory is ignored).
ws="$(make_workspace)"
mkdir -p "$ws/.verify/features.yaml"
printf 'schemaVersion: verify.features/v1\n' > "$ws/verify.features.yml"
printf 'schemaVersion: verify.features/v1\n' > "$ws/verify.features.yaml"
printf 'schemaVersion: verify.features/v1\n' > "$ws/.verify/features.yml"
install_fake_verify "$ws/node_modules/.bin/verify"
trace="$tmp/priority-dir.trace"
WORKSPACE="$ws" VERIFY_TRACE="$trace" bash "$runner" >/dev/null
grep -Fx "args=run --config .verify/features.yml --project-root $ws" "$trace" >/dev/null

rmdir "$ws/.verify/features.yaml"
printf 'schemaVersion: verify.features/v1\n' > "$ws/.verify/features.yaml"
trace="$tmp/priority.trace"
WORKSPACE="$ws" VERIFY_TRACE="$trace" bash "$runner" >/dev/null
grep -Fx "args=run --config .verify/features.yaml --project-root $ws" "$trace" >/dev/null

# Explicit VERIFY_CONFIG (passed from steps.pm.outputs.verify_config) is honored.
trace="$tmp/explicit.trace"
WORKSPACE="$ws" VERIFY_CONFIG=".verify/features.yml" VERIFY_TRACE="$trace" bash "$runner" >/dev/null
grep -Fx "args=run --config .verify/features.yml --project-root $ws" "$trace" >/dev/null

# 3. Non-zero exit codes (1, 2, 130, 143) propagate and fail the job.
for code in 1 2 130 143; do
  rc=0
  WORKSPACE="$ws" VERIFY_TRACE="$trace" FAKE_VERIFY_EXIT="$code" bash "$runner" >/dev/null || rc=$?
  [[ "$rc" == "$code" ]]
done

# 4. Repo-installed verify inside nested verify_dir is discovered when root has none.
ws="$(make_workspace)"
printf 'schemaVersion: verify.features/v1\n' > "$ws/verify.features.yaml"
install_fake_verify "$ws/apps/web/node_modules/.bin/verify"
trace="$tmp/nested-bin.trace"
WORKSPACE="$ws" VERIFY_DIR="apps/web" INSTALL_DIR="apps/web" VERIFY_TRACE="$trace" bash "$runner" >/dev/null
grep -Fx "cwd=$ws" "$trace" >/dev/null
grep -Fx "args=run --config verify.features.yaml --project-root $ws" "$trace" >/dev/null

# 5. Local-copy CLI (.verify/local-copy/runtime/cli.js) is used when node_modules bin is absent.
ws="$(make_workspace)"
mkdir -p "$ws/.verify/local-copy/runtime" "$ws/.verify/local-copy/node_modules"
printf 'schemaVersion: verify.features/v1\n' > "$ws/.verify/features.yaml"
cat > "$ws/.verify/local-copy/runtime/cli.js" <<'JS'
const fs = require("node:fs");
fs.writeFileSync(process.env.VERIFY_TRACE, `cwd=${process.cwd()}\nargs=${process.argv.slice(2).join(" ")}\n`);
process.exit(Number(process.env.FAKE_VERIFY_EXIT || "0"));
JS
trace="$tmp/local-copy.trace"
WORKSPACE="$ws" VERIFY_TRACE="$trace" bash "$runner" >/dev/null
grep -Fx "cwd=$ws" "$trace" >/dev/null
grep -Fx "args=run --config .verify/features.yaml --project-root $ws" "$trace" >/dev/null

rc=0
WORKSPACE="$ws" VERIFY_TRACE="$trace" FAKE_VERIFY_EXIT=2 bash "$runner" >/dev/null || rc=$?
[[ "$rc" == "2" ]]

# 6. Pinned fallback via pnpm dlx and npx configures scoped registry + auth token safely and cleans up temp npmrc.
fake_bin="$tmp/fake-bin"
mkdir -p "$fake_bin"
cat > "$fake_bin/pnpm" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'tool=pnpm\nargs=%s\nuserconfig=%s\n' "$*" "${npm_config_userconfig:-}" > "$FALLBACK_TRACE"
cat "$npm_config_userconfig" > "$CAPTURED_NPMRC"
exit "${FAKE_VERIFY_EXIT:-0}"
SH
cat > "$fake_bin/npx" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'tool=npx\nargs=%s\nuserconfig=%s\n' "$*" "${NPM_CONFIG_USERCONFIG:-}" > "$FALLBACK_TRACE"
cat "$NPM_CONFIG_USERCONFIG" > "$CAPTURED_NPMRC"
exit "${FAKE_VERIFY_EXIT:-0}"
SH
chmod +x "$fake_bin/pnpm" "$fake_bin/npx"

ws="$(make_workspace)"
fake_home="$tmp/fake-home"
mkdir -p "$fake_home"
printf 'schemaVersion: verify.features/v1\n' > "$ws/verify.features.yml"

trace="$tmp/fallback-pnpm.trace"
captured="$tmp/fallback-pnpm.npmrc"
PATH="$fake_bin:$PATH" HOME="$fake_home" WORKSPACE="$ws" PM="pnpm" NODE_AUTH_TOKEN="tok_test_123" \
  FALLBACK_TRACE="$trace" CAPTURED_NPMRC="$captured" bash "$runner" >/dev/null
grep -Fx "tool=pnpm" "$trace" >/dev/null
grep -Fx "args=dlx --package=@dhchoi-lazy/verify@0.1.0 verify run --config verify.features.yml --project-root $ws" "$trace" >/dev/null
grep -Fx "@dhchoi-lazy:registry=https://npm.pkg.github.com" "$captured" >/dev/null
grep -Fx "//npm.pkg.github.com/:_authToken=tok_test_123" "$captured" >/dev/null
temp_npmrc_path="$(sed -n 's/^userconfig=//p' "$trace")"
[[ -n "$temp_npmrc_path" && ! -e "$temp_npmrc_path" ]]

trace="$tmp/fallback-npm.trace"
captured="$tmp/fallback-npm.npmrc"
PATH="$fake_bin:$PATH" HOME="$fake_home" WORKSPACE="$ws" PM="npm" NODE_AUTH_TOKEN="tok_npm_456" \
  FALLBACK_TRACE="$trace" CAPTURED_NPMRC="$captured" bash "$runner" >/dev/null
grep -Fx "tool=npx" "$trace" >/dev/null
grep -Fx "args=--yes --package=@dhchoi-lazy/verify@0.1.0 -- verify run --config verify.features.yml --project-root $ws" "$trace" >/dev/null
grep -Fx "@dhchoi-lazy:registry=https://npm.pkg.github.com" "$captured" >/dev/null
grep -Fx "//npm.pkg.github.com/:_authToken=tok_npm_456" "$captured" >/dev/null
temp_npmrc_path="$(sed -n 's/^userconfig=//p' "$trace")"
[[ -n "$temp_npmrc_path" && ! -e "$temp_npmrc_path" ]]

trace="$tmp/fallback-yarn.trace"
captured="$tmp/fallback-yarn.npmrc"
PATH="$fake_bin:$PATH" HOME="$fake_home" WORKSPACE="$ws" PM="yarn" NODE_AUTH_TOKEN="tok_yarn_789" \
  FALLBACK_TRACE="$trace" CAPTURED_NPMRC="$captured" bash "$runner" >/dev/null
grep -Fx "tool=npx" "$trace" >/dev/null
grep -Fx "args=--yes --package=@dhchoi-lazy/verify@0.1.0 -- verify run --config verify.features.yml --project-root $ws" "$trace" >/dev/null
grep -Fx "//npm.pkg.github.com/:_authToken=tok_yarn_789" "$captured" >/dev/null
temp_npmrc_path="$(sed -n 's/^userconfig=//p' "$trace")"
[[ -n "$temp_npmrc_path" && ! -e "$temp_npmrc_path" ]]

# Fallback failure propagates non-zero exit and still deletes temporary npmrc.
rc=0
PATH="$fake_bin:$PATH" HOME="$fake_home" WORKSPACE="$ws" PM="pnpm" NODE_AUTH_TOKEN="tok_fail_789" \
  FAKE_VERIFY_EXIT=1 FALLBACK_TRACE="$trace" CAPTURED_NPMRC="$captured" bash "$runner" >/dev/null || rc=$?
[[ "$rc" == "1" ]]
temp_npmrc_path="$(sed -n 's/^userconfig=//p' "$trace")"
[[ -n "$temp_npmrc_path" && ! -e "$temp_npmrc_path" ]]

# 7. verify_matrix delegates verify run to one leg only (preferring browser leg if present).
ws="$(make_workspace)"
mkdir -p "$ws/.verify"
printf 'schemaVersion: verify.features/v1\n' > "$ws/.verify/features.yaml"
install_fake_verify "$ws/node_modules/.bin/verify"
matrix='{"include":[{"script":"typecheck"},{"script":"test","browser_dir":"web"}]}'

trace="$tmp/matrix-skip.trace"
WORKSPACE="$ws" VERIFY_MATRIX="$matrix" MATRIX_SCRIPT="typecheck" VERIFY_TRACE="$trace" bash "$runner" >/dev/null
[[ ! -e "$trace" ]]

trace="$tmp/matrix-run.trace"
WORKSPACE="$ws" VERIFY_MATRIX="$matrix" MATRIX_SCRIPT="test" VERIFY_TRACE="$trace" bash "$runner" >/dev/null
grep -Fx "args=run --config .verify/features.yaml --project-root $ws" "$trace" >/dev/null

plain_matrix='{"include":[{"script":"typecheck"},{"script":"lint"}]}'
trace="$tmp/plain-matrix-run.trace"
WORKSPACE="$ws" VERIFY_MATRIX="$plain_matrix" MATRIX_SCRIPT="typecheck" VERIFY_TRACE="$trace" bash "$runner" >/dev/null
grep -Fx "args=run --config .verify/features.yaml --project-root $ws" "$trace" >/dev/null

trace="$tmp/plain-matrix-skip.trace"
WORKSPACE="$ws" VERIFY_MATRIX="$plain_matrix" MATRIX_SCRIPT="lint" VERIFY_TRACE="$trace" bash "$runner" >/dev/null
[[ ! -e "$trace" ]]

# 8. Invalid explicit verify_config fails closed with exit 2.
rc=0
WORKSPACE="$ws" VERIFY_CONFIG="../escape.yaml" bash "$runner" >/dev/null 2>&1 || rc=$?
[[ "$rc" == "2" ]]

rc=0
WORKSPACE="$ws" VERIFY_CONFIG=".verify/missing.yaml" bash "$runner" >/dev/null 2>&1 || rc=$?
[[ "$rc" == "2" ]]

echo 'Feature verification config detection, invocation, fallback, matrix delegation, and failure propagation passed.'
