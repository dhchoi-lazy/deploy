#!/usr/bin/env bash
set -euo pipefail

: "${APP_DIR:?}" "${IMAGE_TAG:?}" "${GITHUB_SHA:?}" "${GITHUB_OUTPUT:?}" "${GITHUB_STEP_SUMMARY:?}"
cd "$APP_DIR"
export IMAGE_TAG

# shellcheck source=registry.sh
source "$(dirname "${BASH_SOURCE[0]}")/registry.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Read only built image names from Compose. External service images are never
# tagged or pushed by the workflow.
docker compose --profile migrate config --format json |
  jq -er '[.services[] | select(.build != null) | .image // ""] | unique | .[]' > "$tmp/images"

while IFS= read -r image; do
  if [[ "$image" != "$registry/"*":$IMAGE_TAG" ]]; then
    printf '::error::Built image %s must use %s and interpolate IMAGE_TAG\n' "$image" "$registry"
    exit 1
  fi
done < "$tmp/images"

# Private @dhchoi-lazy packages: Compose files map NPMRC_FILE to the `npmrc`
# build secret. Without the token it stays unset, as before.
if [[ -n "${GH_PACKAGES_TOKEN:-}" ]]; then
  chmod 700 "$tmp"
  printf '//npm.pkg.github.com/:_authToken=%s\n' "$GH_PACKAGES_TOKEN" > "$tmp/npmrc"
  chmod 600 "$tmp/npmrc"
  export NPMRC_FILE="$tmp/npmrc"
  # Compose builds through Bake, which refuses to read a secret file outside
  # the build context unless the fs entitlement is granted.
  export BUILDX_BAKE_ENTITLEMENTS_FS=0
fi

docker compose --profile migrate build
# shellcheck disable=SC2016
printf '### Images for `%s`\n\nBuild run `%s`, attempt `%s`\n\n' \
  "$GITHUB_SHA" "$GITHUB_RUN_ID" "$GITHUB_RUN_ATTEMPT" >> "$GITHUB_STEP_SUMMARY"

while IFS= read -r image; do
  docker image push --quiet "$image"
done < "$tmp/images"

while IFS= read -r image; do
  url="$(manifest_url "$image")"
  curl -fsS -H "Accept: $accept" -D "$tmp/headers" -o "$tmp/manifest" "$url/$IMAGE_TAG"
  digest="$(header docker-content-digest "$tmp/headers")"
  media_type="$(header content-type "$tmp/headers")"
  if [[ ! "$digest" =~ ^sha256:[a-f0-9]{64}$ || -z "$media_type" ]]; then
    printf '::error::Registry returned incomplete manifest metadata for %s\n' "$image"
    exit 1
  fi

  # Assign latest to the exact manifest bytes the registry stored. This is
  # valid for both a single image and an index with several platforms.
  curl -fsS -X PUT -H "Content-Type: $media_type" --data-binary "@$tmp/manifest" "$url/latest" > /dev/null
  if [[ "$(registry_digest "${image%:*}:latest")" != "$digest" ]]; then
    printf '::error::Registry digest for %s:latest differs from %s\n' "${image%:*}" "$image"
    exit 1
  fi
  # shellcheck disable=SC2016
  printf -- '- `%s` and `:latest` -> `%s`\n' "$image" "$digest" >> "$GITHUB_STEP_SUMMARY"
  printf '%s\t%s\n' "$image" "$digest" >> "$tmp/digests"
done < "$tmp/images"

printf 'image_tag=%s\n' "$IMAGE_TAG" >> "$GITHUB_OUTPUT"
printf 'digests=%s\n' "$(jq -Rn '[inputs | split("\t") | {(.[0]): .[1]}] | add' -c < "$tmp/digests")" >> "$GITHUB_OUTPUT"
