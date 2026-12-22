#!/bin/zsh
# 建一个单独的本地钥匙串，生成并信任固定签名证书「Juxta Local Signing」。
# 用固定证书签名后，重新构建不会改变程序在系统权限里的身份，屏幕录制的授权不会每次构建都失效。
# 用单独的空密码钥匙串是为了构建时解锁签名不弹密码框，也不拿登录钥匙串里的密钥。
set -euo pipefail

NAME="Juxta Local Signing"
KEYCHAIN="$HOME/Library/Keychains/juxta-signing.keychain-db"
KEYCHAIN_PASSWORD=""

if [[ -f "$KEYCHAIN" ]] && security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null | grep -q "\"$NAME\""; then
  echo "已有签名证书：$NAME"
  exit 0
fi

DIR="$(mktemp -d)"
trap 'rm -rf "$DIR"' EXIT

cat > "$DIR/openssl.cnf" <<'EOF'
[ req ]
distinguished_name = dn
x509_extensions = ext
prompt = no
[ dn ]
CN = Juxta Local Signing
O = Juxta
[ ext ]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF

openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
  -keyout "$DIR/key.pem" -out "$DIR/cert.pem" -config "$DIR/openssl.cnf" 2>/dev/null
openssl pkcs12 -export -out "$DIR/id.p12" -inkey "$DIR/key.pem" -in "$DIR/cert.pem" \
  -name "$NAME" -passout pass:juxta 2>/dev/null

if [[ ! -f "$KEYCHAIN" ]]; then
  security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
fi
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
security import "$DIR/id.p12" -k "$KEYCHAIN" -P juxta -A >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" >/dev/null
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$DIR/cert.pem"

echo "已生成签名证书：$NAME"
