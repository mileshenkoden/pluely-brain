#!/bin/zsh
# Build "Claude Helper.app" (display name "Claude Помічник") into ~/Applications
# Automatically creates & reuses a persistent local Code Signing certificate ("ClaudeHelper Local Signing")
# in login.keychain-db so macOS Screen Recording / Microphone TCC permissions NEVER break across rebuilds.
set -euo pipefail

cd "${0:A:h}"

APP="$HOME/Applications/Claude Helper.app"
BUNDLE_ID="local.den.claudehelper"
ARCH="$(uname -m)"
CERT_NAME="${CODESIGN_IDENTITY:-ClaudeHelper Local Signing}"
LOGIN_KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

ensure_local_codesign_cert() {
  local name="$1"

  # Already present in login keychain?
  if security find-certificate -c "$name" "$LOGIN_KEYCHAIN" >/dev/null 2>&1 \
     && security find-identity -p codesigning "$LOGIN_KEYCHAIN" 2>/dev/null | grep -Fq "\"$name\""; then
    return 0
  fi

  echo "creating persistent local code signing certificate: $name"
  local tmpdir
  tmpdir="$(mktemp -d)"
  {
    cat > "$tmpdir/cert.cnf" <<EOF
[ req ]
distinguished_name = dn
x509_extensions = v3_codesign
prompt = no

[ dn ]
CN = $name

[ v3_codesign ]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

    openssl req -x509 -newkey rsa:2048 -nodes \
      -keyout "$tmpdir/key.pem" \
      -out "$tmpdir/cert.pem" \
      -days 3650 \
      -config "$tmpdir/cert.cnf" >/dev/null 2>&1

    # Export as PKCS#12 (legacy flags ensure macOS security import compatibility across OpenSSL 3.x / LibreSSL)
    if openssl pkcs12 -export -legacy \
        -inkey "$tmpdir/key.pem" \
        -in "$tmpdir/cert.pem" \
        -out "$tmpdir/cert.p12" \
        -passout pass:pluely-local-build >/dev/null 2>&1; then
      :
    else
      openssl pkcs12 -export \
        -inkey "$tmpdir/key.pem" \
        -in "$tmpdir/cert.pem" \
        -out "$tmpdir/cert.p12" \
        -passout pass:pluely-local-build >/dev/null 2>&1
    fi

    security import "$tmpdir/cert.p12" \
      -k "$LOGIN_KEYCHAIN" \
      -P "pluely-local-build" \
      -T /usr/bin/codesign \
      -T /usr/bin/security >/dev/null

    # Allow codesign to access the private key without interactive prompts
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "" "$LOGIN_KEYCHAIN" >/dev/null 2>&1 || true
  } always {
    rm -rf "$tmpdir"
  }
}

# Detect if existing app was previously ad-hoc signed (for one-time TCC migration)
WAS_ADHOC=0
if [[ -d "$APP" ]]; then
  if codesign -dvv "$APP" 2>&1 | grep -q "Signature=adhoc"; then
    WAS_ADHOC=1
  fi
fi

# Ensure a stable signing identity (never fall back to ad-hoc unless explicitly requested with CODESIGN_IDENTITY="-")
if [[ "$CERT_NAME" != "-" ]]; then
  ensure_local_codesign_cert "$CERT_NAME"
fi

# Build & sign inside a staging bundle first so a failed codesign (e.g. locked Keychain)
# can NEVER overwrite a working signed app with a broken linker-signed ad-hoc bundle.
STAGING="${APP}.staging.$$"
rm -rf "$STAGING"

{
  mkdir -p "$STAGING/Contents/MacOS"

  swiftc -O -swift-version 5 -parse-as-library -target "${ARCH}-apple-macos14" \
    -framework PDFKit -framework Vision -framework UniformTypeIdentifiers \
    *.swift -o "$STAGING/Contents/MacOS/ClaudeHelper"

  cat > "$STAGING/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
<key>CFBundleName</key><string>Claude Помічник</string>
<key>CFBundleDisplayName</key><string>Claude Помічник</string>
<key>CFBundleExecutable</key><string>ClaudeHelper</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSScreenCaptureUsageDescription</key><string>Слухати звук дзвінка та робити скріншоти для підказок.</string>
<key>NSMicrophoneUsageDescription</key><string>Слухати голосову ключову фразу для автоматичного скріншота екрана.</string>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
PL

  if [[ "$CERT_NAME" != "-" ]]; then
    # Bind designated requirement strictly to bundle identifier + stable leaf certificate hash
    # (never cdhash!), so macOS TCC preserves permissions across all future rebuilds.
    CERT_HASH="$(security find-certificate -c "$CERT_NAME" -Z "$LOGIN_KEYCHAIN" 2>/dev/null | awk '/SHA-1 hash:/ {print $3; exit}')"
    if [[ -n "$CERT_HASH" ]]; then
      codesign --force --deep --sign "$CERT_NAME" \
        --requirements "=designated => identifier \"${BUNDLE_ID}\" and certificate leaf = H\"${CERT_HASH}\"" \
        "$STAGING"
    else
      codesign --force --deep --sign "$CERT_NAME" "$STAGING"
    fi
  else
    codesign --force --deep --sign - "$STAGING"
  fi

  # Verify signature integrity BEFORE touching the installed app
  codesign --verify --deep --strict "$STAGING"

  if pgrep -x ClaudeHelper >/dev/null 2>&1; then
    pkill -x ClaudeHelper 2>/dev/null || true
    for _ in {1..15}; do
      pgrep -x ClaudeHelper >/dev/null 2>&1 || break
      sleep 0.2
    done
  fi

  rm -rf "$APP"
  mv "$STAGING" "$APP"
} always {
  rm -rf "$STAGING"
}

# One-time cleanup if migrating away from an old ad-hoc build whose stale cdhash breaks TCC
if [[ $WAS_ADHOC -eq 1 && "$CERT_NAME" != "-" ]]; then
  tccutil reset ScreenCapture "$BUNDLE_ID" >/dev/null 2>&1 || true
  echo "migrated from ad-hoc signature to persistent certificate: $CERT_NAME (old stale TCC hash cleared once)"
fi

echo "built: $APP (signed: $CERT_NAME)"
codesign -dvv -r - "$APP" 2>&1 | grep -E "Authority=|Signature=|designated =>" || true
