#!/usr/bin/env bash
set -euo pipefail

CERT_NAME="TranslateBot Local Dev"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
DRY_RUN_DIR=""

usage() {
  cat <<'USAGE'
Usage: ./scripts/setup-signing.sh [OPTIONS]

Create and trust a local 10-year self-signed Code Signing certificate
("TranslateBot Local Dev") in the macOS login keychain so rebuilding
dist/TranslateBot.app preserves macOS Accessibility permissions.

Options:
  --dry-run-cert <dir>  Generate and verify key/cert/p12 in <dir> without
                        modifying the login keychain.
  -h, --help            Show this help message.
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run-cert)
      if [[ $# -lt 2 || -z "${2:-}" ]]; then
        echo "ERROR: --dry-run-cert requires a directory argument." >&2
        exit 1
      fi
      DRY_RUN_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ -z "$DRY_RUN_DIR" ]]; then
  if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "$CERT_NAME"; then
    echo "==> Code signing certificate \"$CERT_NAME\" is already installed and valid:"
    security find-identity -v -p codesigning 2>/dev/null | grep -F "$CERT_NAME"
    exit 0
  fi
fi

if [[ -n "$DRY_RUN_DIR" ]]; then
  mkdir -p "$DRY_RUN_DIR"
  WORK_DIR="$DRY_RUN_DIR"
else
  WORK_DIR="$(mktemp -d /tmp/translatebot-signing.XXXXXX)"
  trap 'rm -rf "$WORK_DIR"' EXIT
fi

OPENSSL_CFG="$WORK_DIR/openssl-codesign.cnf"
KEY_FILE="$WORK_DIR/key.pem"
CERT_FILE="$WORK_DIR/cert.pem"
P12_FILE="$WORK_DIR/cert.p12"
P12_PASS="$(/usr/bin/openssl rand -hex 16)"

cat > "$OPENSSL_CFG" <<'CNF'
[req]
distinguished_name = req_distinguished_name
x509_extensions = v3_codesign
prompt = no

[req_distinguished_name]
CN = TranslateBot Local Dev

[v3_codesign]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
CNF

echo "==> Generating 10-year RSA-2048 self-signed Code Signing certificate..."
/usr/bin/openssl req -x509 \
  -newkey rsa:2048 \
  -nodes \
  -sha256 \
  -days 3650 \
  -config "$OPENSSL_CFG" \
  -keyout "$KEY_FILE" \
  -out "$CERT_FILE" 2>/dev/null

chmod 600 "$KEY_FILE"

echo "==> Packaging PKCS#12 identity (LibreSSL compatible)..."
/usr/bin/openssl pkcs12 -export \
  -out "$P12_FILE" \
  -inkey "$KEY_FILE" \
  -in "$CERT_FILE" \
  -name "$CERT_NAME" \
  -passout "pass:$P12_PASS"

chmod 600 "$P12_FILE"

CERT_TEXT="$(/usr/bin/openssl x509 -in "$CERT_FILE" -noout -text)"
if ! grep -Fq "Code Signing" <<<"$CERT_TEXT"; then
  echo "ERROR: Generated certificate is missing Code Signing extendedKeyUsage." >&2
  exit 1
fi
if ! grep -Fq "Digital Signature" <<<"$CERT_TEXT"; then
  echo "ERROR: Generated certificate is missing Digital Signature keyUsage." >&2
  exit 1
fi

if [[ -n "$DRY_RUN_DIR" ]]; then
  /usr/bin/openssl pkcs12 -in "$P12_FILE" -passin "pass:$P12_PASS" -noout -info >/dev/null 2>&1
  echo "==> Dry-run certificate verification PASSED in $DRY_RUN_DIR"
  echo "    Subject: $(/usr/bin/openssl x509 -in "$CERT_FILE" -noout -subject)"
  echo "    Key Usage: Digital Signature | Extended Key Usage: Code Signing"
  exit 0
fi

echo "==> Importing identity into $KEYCHAIN..."
security import "$P12_FILE" \
  -k "$KEYCHAIN" \
  -P "$P12_PASS" \
  -f pkcs12 \
  -T /usr/bin/codesign \
  -T /usr/bin/security

echo "==> Trusting certificate for code signing (macOS may prompt for your login password once)..."
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$CERT_FILE"

echo "==> Verifying installed code signing identity..."
if security find-identity -v -p codesigning | grep -Fq "$CERT_NAME"; then
  security find-identity -v -p codesigning | grep -F "$CERT_NAME"
else
  echo "WARNING: \"$CERT_NAME\" was imported but not yet listed as a valid codesigning identity." >&2
  security find-identity -v -p codesigning >&2 || true
  exit 1
fi

cat <<'REMINDER'

==> 本地固定签名证书配置完成！
下一步（仅需操作最后一次）：
  1. 运行 ./scripts/reload.sh --release（或 make release）用新证书重新签名并启动应用
  2. 在「系统设置 -> 隐私与安全性 -> 辅助功能」中重新勾选一次 TranslateBot

此后每次运行 make reload / make release / make watch，都会保持完全相同的签名证书与 Bundle ID，
macOS 辅助功能权限将永久保持生效，不再需要重复授权。
REMINDER
