#!/usr/bin/env bash
# Publishes a local image to one registry reference without ever replacing a
# tag that already holds a different image. Deploys and rollbacks pin the
# short-SHA tag, so the tag has to keep meaning one image.
#
# usage: publish-pds-image.sh check|push <local-image> <registry-ref>
#   check  fails if <registry-ref> exists and is a different image
#   push   does the same check, then pushes unless the same image is there
#
# The caller must already be logged in to the registry with docker. Set
# REGISTRY_AUTH=gcloud for Artifact Registry.
set -euo pipefail

mode="${1:?usage: publish-pds-image.sh check|push <local-image> <registry-ref>}"
local_image="${2:?missing local image}"
ref="${3:?missing registry reference}"

host="${ref%%/*}"
path="${ref#*/}"
name="${path%:*}"
tag="${path##*:}"
base_url="${REGISTRY_SCHEME:-https}://${host}/v2/${name}"
platform_os="${IMAGE_OS:-linux}"
platform_arch="${IMAGE_ARCH:-amd64}"

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT

# Two images are the same image when their configuration blobs have the same
# digest: the configuration covers the layers, the command, the environment
# and the build history, and two builds of one commit never share it. Docker's
# own image ID is not used, because it is this digest in one image store and a
# manifest digest in another. The digest is read from the image archive, which
# names the configuration blob by its digest in both stores.
local_config_digest() {
  local config
  config="$(docker save "$local_image" | tar --extract --to-stdout manifest.json | jq --raw-output '.[0].Config')" || return 1
  if [[ "$config" =~ ([0-9a-f]{64}) ]]; then
    echo "sha256:${BASH_REMATCH[1]}"
  else
    return 1
  fi
}

# Fetches one manifest into $2 and prints the HTTP status. REGISTRY_AUTH=gcloud
# sends the active gcloud identity's access token, read by curl from stdin so
# it never appears in a command line. Every failure is an explicit return:
# callers use this on the left of `||`, where bash ignores errexit, and a
# failed token fetch must not fall through to an unauthenticated request.
fetch_manifest() {
  local reference="$1" output="$2" token=""
  if [[ "${REGISTRY_AUTH:-none}" == "gcloud" ]]; then
    token="$(gcloud auth print-access-token)" || return 1
    [[ -n "$token" ]] || return 1
  fi
  {
    if [[ -n "$token" ]]; then
      printf 'header = "Authorization: Bearer %s"\n' "$token"
    fi
  } | curl --silent --show-error --output "$output" --write-out '%{http_code}' \
    --max-time 30 --retry 2 --config - \
    --header 'Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json' \
    "${base_url}/manifests/${reference}" || return 1
}

# Prints the configuration digest of the image the tag points at. The tag may
# hold a single image manifest or an index. For an index, the one entry for
# this platform is followed. Anything else is an error, never a guess.
remote_config_digest() {
  local manifest="$workdir/manifest.json" status digest child
  digest="$(jq --raw-output '.config.digest // empty' "$workdir/tag.json")" || return 1
  if [[ -z "$digest" ]]; then
    child="$(jq --raw-output --arg os "$platform_os" --arg arch "$platform_arch" \
      '[.manifests[]? | select(.platform.os == $os and .platform.architecture == $arch) | .digest] | if length == 1 then .[0] else empty end' \
      "$workdir/tag.json")" || return 1
    [[ "$child" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
    status="$(fetch_manifest "$child" "$manifest")" || return 1
    [[ "$status" == "200" ]] || return 1
    digest="$(jq --raw-output '.config.digest // empty' "$manifest")" || return 1
  fi
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  echo "$digest"
}

# Fails here if the local image is missing, before anything is compared.
if ! local_digest="$(local_config_digest)"; then
  echo "::error::Could not read the configuration digest of ${local_image}."
  exit 1
fi

# Sets state to absent, same or different. The registry's HTTP status decides
# whether the tag exists: 200 for an existing tag, 404 for a missing tag or
# image. Docker's own error text for a missing tag differs between image
# stores, so it is not parsed. Anything other than a clear 200 or 404 stops
# the script, so a registry or login error is never mistaken for a free tag.
state=""
resolve_state() {
  local status remote_digest
  status="$(fetch_manifest "$tag" "$workdir/tag.json")" || status="unavailable"
  case "$status" in
    404)
      state="absent"
      ;;
    200)
      if ! remote_digest="$(remote_config_digest)"; then
        echo "::error::${ref} exists, but its image configuration could not be read. Nothing was pushed."
        exit 1
      fi
      if [[ "$remote_digest" == "$local_digest" ]]; then
        state="same"
      else
        state="different"
      fi
      ;;
    *)
      echo "::error::Could not tell whether ${ref} exists (registry lookup result: ${status}). Nothing was pushed."
      exit 1
      ;;
  esac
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
