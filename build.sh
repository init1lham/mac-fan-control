#!/usr/bin/env bash
# build.sh — compile FanControl.app from source
# Usage:  bash build.sh
set -euo pipefail

REPO="$(cd "$(dirname "$0")" && pwd)"
APP="$REPO/FanControl.app"
MACOS="$APP/Contents/MacOS"

echo ""
echo "╔══════════════════════════════════════╗"
echo "║   FanControl — build from source     ║"
echo "╚══════════════════════════════════════╝"
echo ""

# ── 1. Build smc_reader (universal C binary) ─────────────────────────────────
echo "▶ Compiling smc_reader (universal arm64 + x86_64)…"
clang -arch arm64 -arch x86_64 \
  -framework IOKit -framework CoreFoundation \
  -O2 -o "$MACOS/smc_reader" "$REPO/smc_reader.c"
echo "  ✓ smc_reader built"

# ── 2. Set setuid root on smc_reader (one-time admin prompt) ─────────────────
echo "▶ Setting setuid root on smc_reader (admin password required)…"
osascript -e "do shell script \
  \"chown root:wheel '$MACOS/smc_reader' && chmod u+s '$MACOS/smc_reader'\" \
  with administrator privileges"
echo "  ✓ smc_reader is setuid root"

# ── 3. Build Swift app (release) ─────────────────────────────────────────────
echo "▶ Building Swift app (release configuration)…"
cd "$REPO/FanControlUI"
swift build -c release 2>&1 | grep -v "^$"
echo "  ✓ Swift build complete"

# ── 4. Copy binary + ad-hoc sign ─────────────────────────────────────────────
echo "▶ Installing binary into app bundle…"
cp "$REPO/FanControlUI/.build/release/FanControlApp" "$MACOS/FanControl"
codesign --force --sign - "$MACOS/FanControl"
echo "  ✓ Binary installed and signed"

echo ""
echo "✅  Build complete!"
echo "   Open $APP"
echo "   or drag it to /Applications"
echo ""
