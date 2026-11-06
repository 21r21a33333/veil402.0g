#!/usr/bin/env bash
# Makes the key that decides which images the enclave's seed will open for.
#
# This is the crown jewel. The KMS policy gates on PCR8 — a measurement of
# this certificate — rather than on the image, which is what lets a code
# change deploy without touching the key policy. The cost is that anyone
# holding the private half can sign an image the gate admits.
#
# So it is generated here and not on the build host, it never lives in the
# repository, and for anything real it belongs offline or in an HSM, brought
# out only to sign a release.
#
# ECDSA P-384 because nitro-cli takes nothing else. Long-lived because an
# expired certificate stops the enclave starting, and rotating it changes
# PCR8 — the one edit the key policy ever needs.
#
#   ./deploy/gen-signing-cert.sh
set -euo pipefail

DIR=${SIGNING_DIR:-$HOME/.veil402/signing}
DAYS=${SIGNING_DAYS:-3650}
SUBJECT=${SIGNING_SUBJECT:-/CN=veil402-enclave-signing/O=veil402}

KEY="$DIR/eif-signing.key.pem"
CERT="$DIR/eif-signing.cert.pem"

mkdir -p "$DIR"
chmod 700 "$DIR"

if [ -e "$KEY" ] || [ -e "$CERT" ]; then
  echo "signing material already exists in $DIR" >&2
  echo "rotating it changes PCR8 and needs a key-policy edit, so this will not" >&2
  echo "overwrite. Delete both by hand if that is really the intention." >&2
  exit 1
fi

openssl ecparam -name secp384r1 -genkey -noout -out "$KEY"
chmod 600 "$KEY"
openssl req -new -x509 -key "$KEY" -out "$CERT" -days "$DAYS" -subj "$SUBJECT" -sha384

echo "generated, valid $DAYS days:"
echo "  key   $KEY"
echo "  cert  $CERT"
echo
echo "expires: $(openssl x509 -enddate -noout -in "$CERT" | cut -d= -f2)"
echo
echo "PCR8 is measured from the certificate. Read it on a host with nitro-cli:"
echo "  nitro-cli pcr --signing-certificate $CERT"
