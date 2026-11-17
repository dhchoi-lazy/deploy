#!/usr/bin/env bash

registry=127.0.0.1:12003
accept='application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json'

manifest_url() {
  local repository="${1#"$registry/"}"
  printf 'http://%s/v2/%s/manifests' "$registry" "${repository%:*}"
}

header() {
  awk -v key="$1" 'tolower($1) == key ":" {gsub(/\r/, "", $2); print $2}' "${2:-/dev/stdin}"
}

registry_digest() {
  curl -fsSI -H "Accept: $accept" "$(manifest_url "$1")/${1##*:}" |
    header docker-content-digest
}
