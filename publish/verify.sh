#!/usr/bin/env bash
set -euo pipefail
: "${DIGESTS:?}" "${IMAGE_TAG:?}"

# shellcheck source=registry.sh
source "$(dirname "${BASH_SOURCE[0]}")/registry.sh"
entries="$(jq -er 'to_entries[] | [.key, .value] | @tsv' <<< "$DIGESTS")"
while IFS=$'\t' read -r image expected; do
  if [[ "$image" != "$registry/"*":$IMAGE_TAG" || ! "$expected" =~ ^sha256:[a-f0-9]{64}$ ]]; then
    echo "::error::Invalid release image record: $image"
    exit 1
  fi
  actual="$(registry_digest "$image")"
  if [[ "$actual" != "$expected" ]]; then
    echo "::error::Digest changed for $image: expected $expected, registry returned $actual"
    exit 1
  fi
  printf '%s -> %s\n' "$image" "$actual"
done <<< "$entries"
