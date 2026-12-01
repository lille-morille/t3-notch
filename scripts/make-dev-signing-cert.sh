#!/bin/sh
# Makes "T3 Notch Dev Signing", a self-signed code-signing certificate in the login keychain, for
# Macs without an Apple Development certificate. `make app` signs with it, so the dev copy keeps
# one signature across builds and macOS keeps its Screen Recording and Accessibility grants.
# It is only used to sign builds on this Mac; it is not trusted for anything else.
set -eu
NAME="T3 Notch Dev Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
if security find-identity -p codesigning "$KEYCHAIN" | grep -q "\"$NAME\""; then
  echo "$NAME already exists."; exit 0
fi
dir=$(mktemp -d); trap 'rm -rf "$dir"' EXIT
cat > "$dir/cert.conf" <<CONF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CONF
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$dir/cert.conf" \
  -keyout "$dir/key.pem" -out "$dir/cert.pem" 2>/dev/null
pass=$(openssl rand -hex 16)
openssl pkcs12 -export -legacy -inkey "$dir/key.pem" -in "$dir/cert.pem" -name "$NAME" \
  -passout "pass:$pass" -out "$dir/id.p12" 2>/dev/null \
  || openssl pkcs12 -export -inkey "$dir/key.pem" -in "$dir/cert.pem" -name "$NAME" -passout "pass:$pass" -out "$dir/id.p12"
security import "$dir/id.p12" -k "$KEYCHAIN" -P "$pass" -T /usr/bin/codesign
echo "Made $NAME."
