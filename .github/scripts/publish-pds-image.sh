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

# The image ID is the digest of the whole image configuration, including its
# layers and build history. It survives a save, load, push and pull unchanged,
# and two builds of the same commit never share one. If a Docker image store
# ever reported it differently after a pull, the comparison would fail and
# nothing would be pushed.
fingerprint() {
  docker image inspect --format '{{.Id}}' "$1"
}

# Fails here if the local image is missing, before anything is compared.
local_fingerprint="$(fingerprint "$local_image")"

# Asks the registry itself whether the tag exists and returns the HTTP status:
# 200 for an existing tag, 404 for a missing tag or image. Docker's own error
# text for a missing tag differs between image stores, so it is not parsed.
# REGISTRY_AUTH=gcloud sends the active gcloud identity's access token, read
# by curl from stdin so it never appears in a command line.
tag_status() {
  local host="${ref%%/*}" path="${ref#*/}" token=""
  local name="${path%:*}" tag="${path##*:}"
  # Explicit returns: this function is called on the left of `||`, where bash
  # ignores errexit, so a failed token fetch must not fall through to an
  # unauthenticated request.
  if [[ "${REGISTRY_AUTH:-none}" == "gcloud" ]]; then
    token="$(gcloud auth print-access-token)" || return 1
    [[ -n "$token" ]] || return 1
  fi
  {
    if [[ -n "$token" ]]; then
      printf 'header = "Authorization: Bearer %s"\n' "$token"
    fi
  } | curl --silent --show-error --output /dev/null --write-out '%{http_code}' \
    --max-time 30 --retry 2 --config - \
    --header 'Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json' \
    "${REGISTRY_SCHEME:-https}://${host}/v2/${name}/manifests/${tag}"
}

# Sets state to absent, same or different. Anything other than a clear 200 or
# 404 stops the script, so a registry or login error is never mistaken for a
# free tag.
state=""
resolve_state() {
  local status remote_fingerprint
  status="$(tag_status)" || status="unreachable"
  case "$status" in
    404)
      state="absent"
      ;;
    200)
      docker pull --quiet "$ref" >/dev/null || exit 1
      remote_fingerprint="$(fingerprint "$ref")" || exit 1
      if [[ "$remote_fingerprint" == "$local_fingerprint" ]]; then
        state="same"
      else
        state="different"
      fi
      ;;
    *)
      echo "::error::Could not tell whether ${ref} exists (registry answered '${status}'). Nothing was pushed."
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
