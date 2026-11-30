#!/bin/zsh
# Verify the update acceptance rule using a temporary signer and sealed bundles.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
keychain="$work/test.keychain-db"
cleanup() {
  if [[ -n ${server_pid:-} ]]; then kill "$server_pid" 2>/dev/null || true; fi
  security delete-keychain "$keychain" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

# The test key never becomes a release identity. Scope codesign to this keychain.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=Nearo Updater Test' \
  -addext 'basicConstraints=critical,CA:false' -addext 'keyUsage=critical,digitalSignature' -addext 'extendedKeyUsage=critical,codeSigning' \
  -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" \
  -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 \
  -out "$work/test.p12" -passout pass:test
security create-keychain -p test "$keychain"
security unlock-keychain -p test "$keychain"
security import "$work/test.p12" -k "$keychain" -P test -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple: -s -k test "$keychain" >/dev/null

# On GitHub's disposable macOS runner, explicitly trust the self-signed fixture
# for code signing before asking codesign to resolve it.
if [[ ${GITHUB_ACTIONS:-} == true ]]; then
  security set-keychain-settings -lut 21600 "$keychain"
  security list-keychains -d user -s "$keychain" "$HOME/Library/Keychains/login.keychain-db"
  sudo security add-trusted-cert -d -r trustRoot -p codeSign -k /Library/Keychains/System.keychain "$work/cert.pem"
fi
identity=$(openssl x509 -in "$work/cert.pem" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d :)
for name in old new; do
  app="$work/$name.app"
  mkdir -p "$app/Contents/MacOS"
  cp Nearo/Info.plist "$app/Contents/Info.plist"
  version=1.0.0
  [[ "$name" != new ]] || version=1.0.1
  plutil -replace CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
  echo 'int main(void) {return 0;}' | xcrun clang -x c - -o "$app/Contents/MacOS/Nearo"
  codesign --force --sign "$identity" --keychain "$keychain" "$app"
done
ditto "$work/new.app" "$work/modified.app"
echo changed >> "$work/modified.app/Contents/MacOS/Nearo"
NEARO_SIGNED_TEST_BUNDLES="$work" cargo test --locked -p nearo-desktop verify_update_bundle
