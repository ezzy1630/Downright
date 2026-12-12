#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GEN_KEYS="${SPARKLE_KEYS_TOOL:-}"
if [ -z "$GEN_KEYS" ]; then
    for candidate in /opt/homebrew/bin/generate_keys /usr/local/bin/generate_keys; do
        if [ -x "$candidate" ]; then GEN_KEYS="$candidate"; break; fi
    done
fi
if [ -z "$GEN_KEYS" ]; then
    echo "Sparkle's generate_keys not found. Fetch the pinned tools and point this" >&2
    echo "script at them explicitly:" >&2
    echo "  curl -fsSL -o /tmp/sparkle.tar.xz https://github.com/sparkle-project/Sparkle/releases/download/2.10.1/Sparkle-2.10.1.tar.xz" >&2
    echo "  echo '1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27  /tmp/sparkle.tar.xz' | shasum -a 256 -c -" >&2
    echo "  mkdir -p /tmp/sparkle-tools && tar xf /tmp/sparkle.tar.xz -C /tmp/sparkle-tools" >&2
    echo "  SPARKLE_KEYS_TOOL=/tmp/sparkle-tools/bin/generate_keys Scripts/generate-sparkle-keys.sh" >&2
    exit 1
fi

echo "==> Generating key pair (stored in the login keychain)"
"$GEN_KEYS"

echo
echo "==> Public key (add this as SUPublicEDKey):"
"$GEN_KEYS" -p

if [ "${1:-}" = "--to-file" ]; then
    DIR="${2:?usage: generate-sparkle-keys.sh --to-file DIR}"
    mkdir -p "$DIR"
    OUT="$DIR/downright-sparkle-ed25519.key"
    umask 077
    "$GEN_KEYS" -x "$OUT"
    echo
    echo "==> Private key exported to $OUT (chmod 600). Encrypt it (e.g. gpg) before"
    echo "    storing anywhere, and never keep the plaintext on a shared machine."
fi

cat <<'HELP'

==> Store these GitHub secrets in the `release` environment:

    gh secret set SPARKLE_ED25519_PRIVATE_KEY --env release \
        --body "$(generate_keys -x /dev/stdout 2>/dev/null || echo '<base64 seed from the exported key file>')"
    gh secret set SPARKLE_ED25519_PUBLIC_KEY --env release \
        --body '<the base64 public key printed above>'

Loss of the private key is an explicit recovery event (spec: failure policy),
NOT a reason to weaken validation — keep the encrypted backup.

Other release-environment secrets the workflow needs:
    DEVELOPER_ID_APPLICATION_P12_BASE64       # base64 of your Developer ID Application .p12
    DEVELOPER_ID_APPLICATION_P12_PASSWORD
    DEVELOPER_ID_APPLICATION_NAME             # "Developer ID Application: <name>"
    DEVELOPER_ID_APPLICATION_TEAM_ID
    APPLE_API_KEY_ID  APPLE_API_ISSUER_ID  APPLE_API_PRIVATE_KEY_P8
HELP
