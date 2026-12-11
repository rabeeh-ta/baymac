#!/bin/zsh
# Creates Baymac's self-signed code signing certificate. Run it once, ever.
#
# Signing every build with the same certificate gives Baymac a stable identity, so macOS keeps its
# Accessibility and Screen Recording grants across updates. Ad hoc builds get a new
# identity each time the binary changes.
#
# It adds the certificate to your login keychain, so ./build.sh signs local builds with it, and saves
# a password-protected copy for the GitHub release workflow. Keep that copy safe: a new certificate
# means everyone grants Baymac's permissions again.
set -eu
name="Baymac Self-Signed"
out="$HOME/Baymac Signing"

if security find-certificate -c "$name" >/dev/null 2>&1; then
    print -u2 "A \"$name\" certificate is already in your keychain. Reuse it rather than making another."
    exit 1
fi
if [[ -e "$out" ]]; then
    print -u2 "$out already exists. Move it aside first."
    exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cat > "$work/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $name
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF
# /usr/bin/openssl writes a PKCS#12 file that the security tool can import.
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -config "$work/cert.cnf" \
    -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
password="$(/usr/bin/openssl rand -base64 24)"
mkdir -m 700 "$out"
/usr/bin/openssl pkcs12 -export -name "$name" -inkey "$work/key.pem" -in "$work/cert.pem" \
    -passout "pass:$password" -out "$out/baymac-signing.p12"
print -r -- "$password" > "$out/password.txt"
chmod 600 "$out"/*

security import "$out/baymac-signing.p12" -k login.keychain-db -P "$password" -T /usr/bin/codesign

print "Added \"$name\" to your login keychain. ./build.sh now signs with it."
print "Saved a backup in $out. Keep it somewhere safe, such as a password manager."
print
print "Add it to GitHub so release builds sign with it too:"
print "  base64 -i \"$out/baymac-signing.p12\" | gh secret set BAYMAC_SIGNING_CERTIFICATE"
print "  gh secret set BAYMAC_SIGNING_CERTIFICATE_PASSWORD < \"$out/password.txt\""
