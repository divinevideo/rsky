#!/usr/bin/env bash
# Publishes a local image to one registry reference without ever replacing a
# tag that already holds a different image. Deploys and rollbacks pin the
# short-SHA tag, so the tag has to keep meaning one image.
#
# usage: publish-pds-image.sh check|push <local-image> <registry-ref>
#   check  fails if <registry-ref> exists and is a different image
#   push   does the same check, then pushes unless the same image is there
#
# The caller must already be logged in to the registry.
set -euo pipefail

mode="${1:?usage: publish-pds-image.sh check|push <local-image> <registry-ref>}"
local_image="${2:?missing local image}"
ref="${3:?missing registry reference}"

# The creation time, layer list and runtime configuration (command, entrypoint,
# environment, labels) identify one build and survive a save, load, push and
# pull unchanged. Two builds of the same commit differ.
fingerprint() {
  docker image inspect --format '{{.Created}} {{json .RootFS.Layers}} {{json .Config}}' "$1"
}

# Fails here if the local image is missing, before anything is compared.
local_fingerprint="$(fingerprint "$local_image")"

# Sets state to absent, same or different. Any pull failure that is not a
# plain "no such tag" stops the script, so a registry or login error is never
# mistaken for a free tag.
state=""
resolve_state() {
  local output
  if output="$(docker pull "$ref" 2>&1)"; then
    local remote_fingerprint
    remote_fingerprint="$(fingerprint "$ref")"
    if [[ "$remote_fingerprint" == "$local_fingerprint" ]]; then
      state="same"
    else
      state="different"
    fi
  elif grep -Eqi 'manifest unknown|name unknown|manifest for .* not found' <<<"$output"; then
    state="absent"
  else
    echo "$output"
    echo "::error::Could not tell whether ${ref} exists. Nothing was pushed."
    exit 1
  fi
}

resolve_state
if [[ "$state" == "different" ]]; then
  echo "::error::${ref} already holds a different image. It was not replaced. Re-run the failed publish job to reuse the original image, or remove the tag from every registry before publishing a rebuild."
  exit 1
fi

case "$mode" in
  check)
    echo "${ref}: ${state}"
    ;;
  push)
    if [[ "$state" == "same" ]]; then
      echo "${ref} already holds this image. Nothing to push."
    else
      docker tag "$local_image" "$ref"
      docker push "$ref"
      echo "Pushed ${ref}"
    fi
    ;;
  *)
    echo "::error::Unknown mode '${mode}'"
    exit 1
    ;;
esac
