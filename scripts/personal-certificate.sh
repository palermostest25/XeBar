#!/bin/bash
# Creates a self-made signing certificate in its own keychain and prints the fingerprint for XeBarIdentity.personalCertificate.
#
#   KEYCHAIN_PASSWORD=… scripts/personal-certificate.sh path/to/XeBar-Signing.keychain-db
#
# It never replaces an existing keychain and does not mark the certificate as trusted.
set -euo pipefail
KEYCHAIN=${1:?usage: personal-certificate.sh keychain}
: "${KEYCHAIN_PASSWORD:?}"
[ ! -e "$KEYCHAIN" ] || { echo "$KEYCHAIN already exists" >&2; exit 1; }
umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat > "$work/config" <<'C'
[req]
distinguished_name = name
x509_extensions = signing
prompt = no
[name]
CN = XeBar Personal Signing
[signing]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
C
export P12_PASSWORD=$(/usr/bin/openssl rand -hex 24)
/usr/bin/openssl req -x509 -newkey rsa:3072 -sha256 -days 7300 -nodes -config "$work/config" -keyout "$work/key.pem" -out "$work/certificate.pem" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/certificate.pem" -name "XeBar Personal Signing" -out "$work/identity.p12" -passout env:P12_PASSWORD
security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
security set-keychain-settings "$KEYCHAIN"
security import "$work/identity.p12" -k "$KEYCHAIN" -P "$P12_PASSWORD" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" >/dev/null
/usr/bin/openssl x509 -in "$work/certificate.pem" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g' | tr 'A-F' 'a-f'
