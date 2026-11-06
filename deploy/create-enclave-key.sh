#!/usr/bin/env bash
# The key the enclave's seed is agreed against.
#
# Gated on PCR8 and PCR3 rather than on PCR0: PCR8 measures the signing
# certificate and PCR3 the parent's role, and neither moves when the code
# does. That is what lets a deploy ship a new image without an edit to this
# policy — the one operation that could silently widen who may derive.
#
# The key never holds a secret and is never backed up, because there is
# nothing to back up: the seed is agreed, not stored. Losing the key loses
# every address derived from it, so it is multi-Region from the start.
#
#   PCR8=<from nitro-cli pcr> ./deploy/create-enclave-key.sh
set -euo pipefail

REGION=${REGION:-eu-west-1}
ROLE_ARN=${ROLE_ARN:-arn:aws:iam::954903081032:role/veil402-instance}
ALIAS=${ALIAS:-alias/veil402-enclave-seed}
HERE="$(cd "$(dirname "$0")" && pwd)"

: "${PCR8:?set PCR8 — read it with: nitro-cli pcr --signing-certificate <cert>}"

# The parent's measurement is a hash of its role, so it is derived rather
# than read off a running enclave.
PCR3=${PCR3:-$(python3 -c "
import hashlib, sys
h = hashlib.sha384(); h.update(b'\0' * 48); h.update(sys.argv[1].encode())
print(h.hexdigest())" "$ROLE_ARN")}

ADMIN_ARN=$(aws sts get-caller-identity --query Arn --output text)

echo "role  $ROLE_ARN"
echo "admin $ADMIN_ARN  (may manage the key, never use it)"
echo "PCR8  $PCR8"
echo "PCR3  $PCR3"

policy=$(mktemp)
trap 'rm -f "$policy"' EXIT
sed -e "s|__ROLE_ARN__|$ROLE_ARN|g" \
    -e "s|__ADMIN_ARN__|$ADMIN_ARN|g" \
    -e "s|__PCR8__|$PCR8|g" \
    -e "s|__PCR3__|$PCR3|g" \
  "$HERE/policy/enclave-key.json" > "$policy"
python3 -m json.tool "$policy" >/dev/null || { echo "the policy is not valid JSON" >&2; exit 1; }

if existing=$(aws kms describe-key --region "$REGION" --key-id "$ALIAS" \
      --query KeyMetadata.Arn --output text 2>/dev/null); then
  echo
  echo "$ALIAS already points at $existing"
  echo "refusing to make a second key: the seed is agreed against exactly one,"
  echo "and a second would derive a different identity."
  exit 1
fi

key=$(aws kms create-key --region "$REGION" \
  --key-spec ECC_NIST_P384 --key-usage KEY_AGREEMENT --multi-region \
  --description "veil402 enclave seed agreement (PCR8 + PCR3 gate)" \
  --policy "file://$policy" \
  --tags TagKey=Name,TagValue=veil402-enclave-seed \
  --query KeyMetadata.KeyId --output text)

aws kms create-alias --region "$REGION" --alias-name "$ALIAS" --target-key-id "$key"
arn=$(aws kms describe-key --region "$REGION" --key-id "$key" --query KeyMetadata.Arn --output text)

echo
echo "created. The enclave derives against the ARN, never the alias — an alias"
echo "is a pointer somebody else can move."
echo "  $arn"
