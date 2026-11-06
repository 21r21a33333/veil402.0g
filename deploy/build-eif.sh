#!/usr/bin/env bash
# Builds the enclave image and converts it to a signed EIF.
#
# Run on the build host. The signing key has to be here for nitro-cli, which
# is the one moment it is not offline — so it is fetched, used, and shredded
# in the same breath, and the caller deletes it from wherever it came from.
# A production arrangement signs on a machine that never does anything else.
#
# What comes out is PCR0 (the image) and PCR8 (the certificate). Only PCR8 is
# in the key policy, so a changed PCR0 still opens the seed — that is the
# whole point of gating on the signature rather than the image.
#
#   KEY=/path/to/eif-signing.key.pem CERT=/path/to/cert.pem ./deploy/build-eif.sh
set -euo pipefail

SRC=${SRC:-$(cd "$(dirname "$0")/.." && pwd)}
OUT=${OUT:-$SRC/veil402-enclave.eif}
IMAGE=${IMAGE:-veil402-enclave:latest}
: "${KEY:?set KEY to the signing key}"
: "${CERT:?set CERT to the signing certificate}"

# Shred the key however this exits, including a failed build.
trap 'shred -u "$KEY" 2>/dev/null || rm -f "$KEY"' EXIT

echo "== building the enclave image =="
cd "$SRC"
DOCKER_BUILDKIT=1 docker build --target enclave -t "$IMAGE" -f Dockerfile .

echo
echo "== converting to a signed EIF =="
# nitro-cli keeps its intermediate blobs here and will not start without
# somewhere to put them.
export NITRO_CLI_ARTIFACTS=${NITRO_CLI_ARTIFACTS:-/var/lib/nitro_enclaves/artifacts}
mkdir -p "$NITRO_CLI_ARTIFACTS"
nitro-cli build-enclave \
  --docker-uri "$IMAGE" \
  --output-file "$OUT" \
  --signing-certificate "$CERT" \
  --private-key "$KEY" \
  | tee "$SRC/eif-measurements.json"

echo
echo "== measurements =="
python3 - "$SRC/eif-measurements.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1])).get("Measurements", {})
for name in ("PCR0", "PCR1", "PCR2", "PCR8"):
    if name in m:
        print(f"  {name}  {m[name]}")
print()
print("  PCR0 is what the registry records as imageHash.")
print("  PCR8 is what the KMS policy gates on, and does not move when code does.")
PY
