#!/usr/bin/env bash
# Smoke-checks a built rsky-pds image: the binary must resolve every shared
# library in the runtime image, and the server must boot and answer its
# liveness route. rsky-pds has no --help; an unknown argument exits 2, so a
# real boot is the only way to prove the binary runs.
#
# usage: smoke-pds-image.sh <image>
set -euo pipefail

image="${1:?usage: smoke-pds-image.sh <image>}"
timeout_secs="${SMOKE_TIMEOUT_SECS:-90}"

echo "Checking shared libraries in ${image}"
ldd_output="$(docker run --rm --entrypoint ldd "$image" ./rsky-pds)"
echo "$ldd_output"
if grep -q "not found" <<<"$ldd_output"; then
  echo "::error::rsky-pds links against a shared library the runtime image does not ship"
  exit 1
fi

# Throwaway values that exist only for this boot. They are passed by name so
# they never appear in the docker command line.
export PDS_JWT_KEY_K256_PRIVATE_KEY_HEX PDS_REPO_SIGNING_KEY_K256_PRIVATE_KEY_HEX
export PDS_PLC_ROTATION_KEY_K256_PRIVATE_KEY_HEX PDS_DPOP_SECRET PDS_ADMIN_PASS
PDS_JWT_KEY_K256_PRIVATE_KEY_HEX="$(openssl rand -hex 32)"
PDS_REPO_SIGNING_KEY_K256_PRIVATE_KEY_HEX="$(openssl rand -hex 32)"
PDS_PLC_ROTATION_KEY_K256_PRIVATE_KEY_HEX="$(openssl rand -hex 32)"
PDS_DPOP_SECRET="$(openssl rand -hex 32)"
PDS_ADMIN_PASS="$(openssl rand -hex 16)"

container="$(docker run -d \
  -p 127.0.0.1::2583 \
  --tmpfs /data \
  -e PDS_DATA_DIRECTORY=/data \
  -e PDS_HOSTNAME=localhost \
  -e PDS_SERVICE_DID=did:web:localhost \
  -e PDS_JWT_KEY_K256_PRIVATE_KEY_HEX \
  -e PDS_REPO_SIGNING_KEY_K256_PRIVATE_KEY_HEX \
  -e PDS_PLC_ROTATION_KEY_K256_PRIVATE_KEY_HEX \
  -e PDS_DPOP_SECRET \
  -e PDS_ADMIN_PASS \
  "$image")"
trap 'docker rm -f "$container" >/dev/null 2>&1 || true' EXIT

fail() {
  echo "::error::$1"
  docker logs "$container" 2>&1 | tail -n 100 || true
  exit 1
}

echo "Waiting up to ${timeout_secs}s for /xrpc/_health"
deadline=$((SECONDS + timeout_secs))
while true; do
  if [[ "$(docker inspect -f '{{.State.Running}}' "$container")" != "true" ]]; then
    fail "rsky-pds exited before answering /xrpc/_health"
  fi
  address="$(docker port "$container" 2583/tcp 2>/dev/null | head -n 1 || true)"
  if [[ -n "$address" ]] && body="$(curl -fsS --max-time 5 "http://${address}/xrpc/_health" 2>/dev/null)"; then
    echo "rsky-pds answered /xrpc/_health: ${body}"
    break
  fi
  if ((SECONDS >= deadline)); then
    fail "rsky-pds did not answer /xrpc/_health within ${timeout_secs}s"
  fi
  sleep 2
done
