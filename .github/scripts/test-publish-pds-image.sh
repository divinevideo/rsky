#!/usr/bin/env bash
# Exercises publish-pds-image.sh against a throwaway local registry, with a
# stubbed gcloud for the token cases. It runs in CI so the comparison is
# checked on the runner's own Docker image store.
#
# usage: test-publish-pds-image.sh <local-image>
set -euo pipefail

image="${1:?usage: test-publish-pds-image.sh <local-image>}"
script="$(cd "$(dirname "$0")" && pwd)/publish-pds-image.sh"
other="publish-test-other:local"
workdir="$(mktemp -d)"
registry=""
dead_registry=""
ref=""

cleanup() {
  [[ -n "$registry" ]] && docker rm -f "$registry" >/dev/null 2>&1
  [[ -n "$dead_registry" ]] && docker rm -f "$dead_registry" >/dev/null 2>&1
  [[ -n "$ref" ]] && docker rmi "$ref" >/dev/null 2>&1
  docker rmi "$other" >/dev/null 2>&1
  rm -rf "$workdir"
  return 0
}
trap cleanup EXIT

export REGISTRY_SCHEME=http
failures=0

# expect <description> <exit code> <text the output must contain> <command...>
expect() {
  local description="$1" want_code="$2" want_text="$3" output code=0
  shift 3
  output="$("$@" 2>&1)" || code=$?
  if [[ "$code" == "$want_code" && "$output" == *"$want_text"* ]]; then
    echo "ok   ${description}"
  else
    echo "FAIL ${description}: exit ${code} (wanted ${want_code}), output:"
    echo "$output"
    failures=$((failures + 1))
  fi
}

start_registry() {
  docker run -d -p 127.0.0.1::5000 registry:2
}

registry_address() {
  docker port "$1" 5000/tcp | head -n 1
}

registry="$(start_registry)"
address="$(registry_address "$registry")"
for _ in $(seq 1 30); do
  curl --silent --fail --output /dev/null "http://${address}/v2/" && break
  sleep 1
done
ref="${address}/test/rsky-pds:abc1234"

# A second image that differs from the first only in its start command, so it
# shares every layer and the creation time with the image under test.
container="$(docker create "$image")"
docker commit --change 'CMD ["./rsky-pds", "--collect-all"]' "$container" "$other" >/dev/null
docker rm "$container" >/dev/null

expect "a missing tag is reported absent" 0 "absent" \
  bash "$script" check "$image" "$ref"
expect "an absent tag is pushed" 0 "Pushed" \
  bash "$script" push "$image" "$ref"
expect "the same image is recognised after the push" 0 "same" \
  bash "$script" check "$image" "$ref"

# The publish job receives the image through an archive from another job.
docker save --output "$workdir/image.tar" "$image"
docker load --quiet --input "$workdir/image.tar" >/dev/null
expect "the same image is recognised after a save and load" 0 "Nothing to push" \
  bash "$script" push "$image" "$ref"

expect "a different image is refused on check" 1 "already holds a different image" \
  bash "$script" check "$other" "$ref"
expect "a different image is refused on push" 1 "already holds a different image" \
  bash "$script" push "$other" "$ref"
expect "the refused push left the tag alone" 0 "same" \
  bash "$script" check "$image" "$ref"

# A tag that holds an index pointing at the image for this platform.
accept='Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json'
manifest_url="http://${address}/v2/test/rsky-pds/manifests"
curl --silent --fail --header "$accept" --output "$workdir/manifest.json" \
  --dump-header "$workdir/headers" "${manifest_url}/abc1234"
manifest_digest="sha256:$(sha256sum "$workdir/manifest.json" | cut -d ' ' -f 1)"
manifest_type="$(jq --raw-output '.mediaType // "application/vnd.oci.image.manifest.v1+json"' "$workdir/manifest.json")"
manifest_size="$(wc -c <"$workdir/manifest.json")"
jq --null-input --arg digest "$manifest_digest" --arg type "$manifest_type" --argjson size "$manifest_size" '{
  schemaVersion: 2,
  mediaType: "application/vnd.oci.image.index.v1+json",
  manifests: [
    {mediaType: $type, digest: $digest, size: $size, platform: {architecture: "amd64", os: "linux"}},
    {mediaType: $type, digest: $digest, size: $size, platform: {architecture: "unknown", os: "unknown"}}
  ]
}' >"$workdir/index.json"
curl --silent --fail --request PUT --output /dev/null \
  --header 'Content-Type: application/vnd.oci.image.index.v1+json' \
  --data-binary "@$workdir/index.json" "${manifest_url}/idx1234"
index_ref="${address}/test/rsky-pds:idx1234"
expect "the same image is recognised behind an index" 0 "same" \
  bash "$script" check "$image" "$index_ref"
expect "a different image is refused behind an index" 1 "already holds a different image" \
  bash "$script" check "$other" "$index_ref"

# Token failures must stop the script even though this registry would answer
# an unauthenticated request for a free tag with 404.
free_ref="${address}/test/rsky-pds:free123"
mkdir "$workdir/stub"
printf '#!/bin/sh\nexit 17\n' >"$workdir/stub/gcloud"
chmod +x "$workdir/stub/gcloud"
expect "a failed token fetch pushes nothing" 1 "Could not tell whether" \
  env PATH="$workdir/stub:$PATH" REGISTRY_AUTH=gcloud bash "$script" push "$image" "$free_ref"
printf '#!/bin/sh\nexit 0\n' >"$workdir/stub/gcloud"
expect "an empty token pushes nothing" 1 "Could not tell whether" \
  env PATH="$workdir/stub:$PATH" REGISTRY_AUTH=gcloud bash "$script" push "$image" "$free_ref"
printf '#!/bin/sh\necho stub-token\n' >"$workdir/stub/gcloud"
expect "the tag is still free after the token failures" 0 "absent" \
  env PATH="$workdir/stub:$PATH" REGISTRY_AUTH=gcloud bash "$script" check "$image" "$free_ref"

expect "a missing local image is an error" 1 "Could not read the configuration digest" \
  bash "$script" check "publish-test-missing:local" "$ref"

dead_registry="$(start_registry)"
dead_address="$(registry_address "$dead_registry")"
docker stop "$dead_registry" >/dev/null
expect "an unreachable registry pushes nothing" 1 "Could not tell whether" \
  bash "$script" push "$image" "${dead_address}/test/rsky-pds:abc1234"

if ((failures > 0)); then
  echo "::error::${failures} publish script check(s) failed"
  exit 1
fi
echo "All publish script checks passed"
