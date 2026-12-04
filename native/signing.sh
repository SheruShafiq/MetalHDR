#!/bin/bash
# Local code signing for the MetalHDR apps.
#   signing.sh setup        create a self-signed "MetalHDR Local Signing" certificate in its
#                           own keychain (~/Library/Application Support/MetalHDR/signing);
#                           your login keychain is not touched
#   signing.sh sign <app>   sign with it if it exists, else ad-hoc
# macOS remembers permissions (Screen Recording) per signing identity: with a stable
# certificate they survive rebuilds; with ad-hoc signatures every build is a new app.
set -euo pipefail
D="$HOME/Library/Application Support/MetalHDR/signing"
KC="$D/metalhdr.keychain-db"
case "${1:-}" in
  setup)
    [ -f "$KC" ] && { echo "already set up: $KC"; exit 0; }
    mkdir -p "$D"; cd "$D"
    printf '[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=MetalHDR Local Signing\n[ext]\nbasicConstraints=critical,CA:false\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n' > cert.cnf
    openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 3650 -config cert.cnf 2>/dev/null
    openssl pkcs12 -export -inkey key.pem -in cert.pem -out id.p12 -passout pass:metalhdr -name "MetalHDR Local Signing" -legacy 2>/dev/null \
      || openssl pkcs12 -export -inkey key.pem -in cert.pem -out id.p12 -passout pass:metalhdr -name "MetalHDR Local Signing"
    security create-keychain -p metalhdr "$KC"
    security set-keychain-settings "$KC"
    security unlock-keychain -p metalhdr "$KC"
    security import id.p12 -k "$KC" -P metalhdr -T /usr/bin/codesign >/dev/null
    security set-key-partition-list -S apple-tool:,apple: -s -k metalhdr "$KC" >/dev/null 2>&1 || true
    rm -f key.pem id.p12
    echo "created $KC" ;;
  sign)
    app="$2"
    if [ -f "$KC" ]; then
      security unlock-keychain -p metalhdr "$KC"
      h=$(security find-identity -p codesigning "$KC" | awk '/MetalHDR Local Signing/{print $2; exit}')
      codesign --force --options runtime --keychain "$KC" --sign "$h" "$app" >/dev/null 2>&1
    else
      codesign --force --options runtime --sign - "$app" >/dev/null 2>&1
    fi ;;
  *) echo "usage: signing.sh setup | sign <app>" >&2; exit 2 ;;
esac
