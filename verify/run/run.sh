#!/usr/bin/env bash
set -euo pipefail

workspace="${WORKSPACE:-${GITHUB_WORKSPACE:-$PWD}}"
workspace="$(cd "$workspace" && pwd -P)"
install_dir="${INSTALL_DIR:-.}"
verify_dir="${VERIFY_DIR:-.}"
pm="${PM:-}"
verify_config="${VERIFY_CONFIG:-}"
verify_package="${VERIFY_PACKAGE:-@dhchoi-lazy/verify@0.1.0}"
verify_registry="${VERIFY_REGISTRY:-https://npm.pkg.github.com}"
verify_matrix="${VERIFY_MATRIX:-}"
matrix_script="${MATRIX_SCRIPT:-}"

detect_verify_config() {
  local candidate
  for candidate in \
    ".verify/features.yaml" \
    ".verify/features.yml" \
    "verify.features.yaml" \
    "verify.features.yml"; do
    if [[ -f "$workspace/$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

if [[ -n "$verify_config" ]]; then
  if [[ "$verify_config" == /* || "/$verify_config/" == *"/../"* ]]; then
    printf '::error::verify_config must stay inside workspace: %s\n' "$verify_config" >&2
    exit 2
  fi
  if [[ ! -f "$workspace/$verify_config" ]]; then
    printf '::error::verify_config not found: %s\n' "$verify_config" >&2
    exit 2
  fi
else
  if ! verify_config="$(detect_verify_config)"; then
    echo "verify: no feature map found, skipped"
    exit 0
  fi
fi

if [[ -n "$verify_matrix" ]]; then
  first_script="$(
    jq -r '([.include[]? | select((.browser_dir // "") != "" or .stable_chromium == true) | .script][0]) // .include[0].script // .script[0] // ""' \
      <<< "$verify_matrix"
  )"
  if [[ -n "$first_script" && "$matrix_script" != "$first_script" ]]; then
    printf 'verify: delegated to matrix entry %s, skipped in %s\n' "$first_script" "${matrix_script:-<default>}"
    exit 0
  fi
fi

find_local_verify_bin() {
  local dir candidate
  for dir in "." "$install_dir" "$verify_dir"; do
    [[ -n "$dir" ]] || continue
    if [[ "$dir" == "." ]]; then
      candidate="$workspace/node_modules/.bin/verify"
    else
      candidate="$workspace/$dir/node_modules/.bin/verify"
    fi
    if [[ -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

run_args=(run --config "$verify_config" --project-root "$workspace")
cd "$workspace"

if local_bin="$(find_local_verify_bin)"; then
  echo "::group::$local_bin ${run_args[*]}"
  rc=0
  "$local_bin" "${run_args[@]}" || rc=$?
  echo "::endgroup::"
  exit "$rc"
fi

local_copy_dir="$workspace/.verify/local-copy"
local_copy_cli="$local_copy_dir/runtime/cli.js"
if [[ -f "$local_copy_cli" ]]; then
  if [[ ! -d "$local_copy_dir/node_modules" && -f "$local_copy_dir/package.json" ]]; then
    echo "::group::Install .verify/local-copy dependencies"
    if [[ "$pm" == "pnpm" ]] && command -v pnpm >/dev/null 2>&1; then
      pnpm --dir "$local_copy_dir" install --ignore-workspace --no-frozen-lockfile --registry=https://registry.npmjs.org/
    else
      npm --prefix "$local_copy_dir" install --no-audit --no-fund --registry=https://registry.npmjs.org/
    fi
    echo "::endgroup::"
  fi
  echo "::group::node $local_copy_cli ${run_args[*]}"
  rc=0
  node "$local_copy_cli" "${run_args[@]}" || rc=$?
  echo "::endgroup::"
  exit "$rc"
fi

tmp_dir="$(mktemp -d)"
chmod 700 "$tmp_dir"
trap 'rm -rf "$tmp_dir"' EXIT
tmp_npmrc="$tmp_dir/npmrc"
: > "$tmp_npmrc"
chmod 600 "$tmp_npmrc"

if [[ -f "${HOME:-}/.npmrc" ]]; then
  cat "${HOME}/.npmrc" > "$tmp_npmrc"
  printf '\n' >> "$tmp_npmrc"
fi
if [[ "$verify_package" == @*/* ]]; then
  pkg_scope="${verify_package%%/*}"
  printf '%s:registry=%s\n' "$pkg_scope" "$verify_registry" >> "$tmp_npmrc"
fi
if [[ -n "${NODE_AUTH_TOKEN:-}" ]]; then
  registry_host="${verify_registry#https://}"
  registry_host="${registry_host#http://}"
  registry_host="${registry_host%/}"
  printf '//%s/:_authToken=%s\n' "$registry_host" "$NODE_AUTH_TOKEN" >> "$tmp_npmrc"
elif ! grep -qs 'npm\.pkg\.github\.com/:_authToken=' "$tmp_npmrc" 2>/dev/null; then
  echo "::warning::Running fallback $verify_package without gh_packages_token; private GitHub Packages require secrets.gh_packages_token or a repo-installed @dhchoi-lazy/verify"
fi

rc=0
if [[ "$pm" == "pnpm" ]] && command -v pnpm >/dev/null 2>&1; then
  echo "::group::pnpm dlx --package=$verify_package verify ${run_args[*]}"
  NPM_CONFIG_USERCONFIG="$tmp_npmrc" npm_config_userconfig="$tmp_npmrc" \
    pnpm dlx --package="$verify_package" verify "${run_args[@]}" || rc=$?
  echo "::endgroup::"
else
  echo "::group::npx --yes --package=$verify_package -- verify ${run_args[*]}"
  NPM_CONFIG_USERCONFIG="$tmp_npmrc" npm_config_userconfig="$tmp_npmrc" \
    npx --yes --package="$verify_package" -- verify "${run_args[@]}" || rc=$?
  echo "::endgroup::"
fi
exit "$rc"
