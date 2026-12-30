#!/usr/bin/env bash
set -euo pipefail

# Harden every classes*.dex inside an APK with bla-agents, then zipalign and re-sign.
# Usage: bash scripts/bla-harden-apk.sh <input.apk> <output.apk>
#
# Environment variables:
#   BLA_VERSION        bla-agents npm version to run (default: 3.15.2)
#   BLA_INTENSITY      stealth | balanced | maximum | bankrupt (default: bankrupt)
#   KEYSTORE_FILE      Optional PKCS12 keystore path (alias: ottguild)
#   KEYSTORE_PASSWORD  Password for KEYSTORE_FILE (required when KEYSTORE_FILE is set)
#   ANDROID_HOME       Android SDK root (falls back to ANDROID_SDK_ROOT)

if [[ $# -ne 2 ]]; then
  echo "Usage: $0 <input.apk> <output.apk>" >&2
  exit 1
fi

INPUT_APK="$(realpath "$1")"
OUTPUT_APK="$(realpath -m "$2")"
BLA_VERSION="${BLA_VERSION:-3.15.2}"
BLA_INTENSITY="${BLA_INTENSITY:-bankrupt}"

if [[ ! -f "$INPUT_APK" ]]; then
  echo "Error: input APK not found: $INPUT_APK" >&2
  exit 1
fi

SDK_ROOT="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
if [[ -z "$SDK_ROOT" || ! -d "$SDK_ROOT/build-tools" ]]; then
  echo "Error: Android SDK build-tools not found (set ANDROID_HOME or ANDROID_SDK_ROOT)" >&2
  exit 1
fi

BUILD_TOOLS="$(find "$SDK_ROOT/build-tools" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n 1)"
if [[ -z "$BUILD_TOOLS" ]]; then
  echo "Error: no version directory found under $SDK_ROOT/build-tools" >&2
  exit 1
fi

for tool in apksigner zipalign dexdump; do
  if [[ ! -x "$BUILD_TOOLS/$tool" ]]; then
    echo "Error: required Android build tool missing: $BUILD_TOOLS/$tool" >&2
    exit 1
  fi
done

echo "Using build-tools: $BUILD_TOOLS"
echo "Using bla-agents@${BLA_VERSION} (intensity: ${BLA_INTENSITY})"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

mkdir -p "$WORK_DIR/dex" "$(dirname "$OUTPUT_APK")"

# Extract all top-level classes*.dex entries
python3 - "$INPUT_APK" "$WORK_DIR/dex" <<'PY'
import os, re, sys, zipfile

apk_path, out_dir = sys.argv[1], sys.argv[2]
count = 0
with zipfile.ZipFile(apk_path, "r") as zf:
    for info in zf.infolist():
        if re.fullmatch(r"classes\d*\.dex", info.filename):
            with zf.open(info, "r") as src, open(os.path.join(out_dir, info.filename), "wb") as dst:
                dst.write(src.read())
            count += 1
if count == 0:
    raise SystemExit("Error: no classes*.dex files found in APK")
print(f"Extracted {count} DEX file(s)")
PY

# Harden extracted DEX files into $WORK_DIR/dex/.bla-hardened
HARDEN_JSON="$WORK_DIR/harden.json"
npx --yes "bla-agents@${BLA_VERSION}" harden "$WORK_DIR/dex" \
  --intensity "$BLA_INTENSITY" \
  --json > "$HARDEN_JSON"

python3 - "$HARDEN_JSON" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    report = json.load(f)
if not report.get("overallSuccess"):
    raise SystemExit(f"Error: bla-agents harden failed: {json.dumps(report, indent=2)}")
print(f"Hardened {report.get('hardenedCount', 0)} DEX file(s) (runId={report.get('runId')})")
for art in report.get("artifacts", []):
    print(
        f"  {art.get('relativePath')}: {art.get('inputBytes')} -> {art.get('outputBytes')} bytes, "
        f"score={art.get('defenseScore')}, tokenAmp={art.get('tokenAmplificationFactor')}x"
    )
PY

# Verify every hardened DEX file structurally (bla verify + dexdump checksum)
HARDENED_DIR="$WORK_DIR/dex/.bla-hardened"
shopt -s nullglob
DEX_FILES=("$WORK_DIR"/dex/classes*.dex)
shopt -u nullglob

for orig_dex in "${DEX_FILES[@]}"; do
  name="$(basename "$orig_dex")"
  hardened_dex="$HARDENED_DIR/$name"
  if [[ ! -f "$hardened_dex" ]]; then
    echo "Error: hardened DEX missing: $hardened_dex" >&2
    exit 1
  fi

  verify_json="$WORK_DIR/verify-${name}.json"
  npx --yes "bla-agents@${BLA_VERSION}" verify "$hardened_dex" "$orig_dex" --json > "$verify_json"

  python3 - "$verify_json" "$name" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    report = json.load(f)
if not report.get("overallPassed"):
    raise SystemExit(f"Error: bla-agents verify failed for {sys.argv[2]}: {json.dumps(report, indent=2)}")
print(f"Verified {sys.argv[2]}: overallPassed=true, defenseScore={report.get('defenseScore')}")
PY

  "$BUILD_TOOLS/dexdump" -f -c "$hardened_dex" > /dev/null
  echo "dexdump -f -c passed for $name"
done

# Rebuild unsigned APK preserving original entry compression methods (e.g. STORED resources.arsc)
# and stripping any legacy v1 JAR signature entries before re-signing.
UNSIGNED_APK="$WORK_DIR/unsigned.apk"
python3 - "$INPUT_APK" "$HARDENED_DIR" "$UNSIGNED_APK" <<'PY'
import os, re, sys, zipfile

src_apk, hardened_dir, dst_apk = sys.argv[1], sys.argv[2], sys.argv[3]
sig_re = re.compile(r"^META-INF/(?:MANIFEST\.MF|.*\.(?:SF|RSA|DSA|EC))$", re.IGNORECASE)
dex_re = re.compile(r"^classes\d*\.dex$")

with zipfile.ZipFile(src_apk, "r") as zin, zipfile.ZipFile(dst_apk, "w") as zout:
    for info in zin.infolist():
        if sig_re.match(info.filename):
            continue
        out_info = zipfile.ZipInfo(filename=info.filename, date_time=info.date_time)
        out_info.compress_type = info.compress_type
        out_info.external_attr = info.external_attr
        out_info.internal_attr = info.internal_attr
        out_info.create_system = info.create_system
        out_info.comment = info.comment
        out_info.flag_bits = info.flag_bits & ~0x8  # Clear data descriptor flag when rewriting
        if dex_re.match(info.filename):
            with open(os.path.join(hardened_dir, info.filename), "rb") as f:
                data = f.read()
        else:
            data = zin.read(info.filename)
        zout.writestr(out_info, data, compress_type=info.compress_type)
PY

# Align uncompressed entries (resources.arsc, native libs) on 4-byte / page boundaries
ALIGNED_APK="$WORK_DIR/aligned.apk"
"$BUILD_TOOLS/zipalign" -f -p 4 "$UNSIGNED_APK" "$ALIGNED_APK"

# Sign with the permanent keystore when provided, otherwise use the standard Android debug keystore
if [[ -n "${KEYSTORE_FILE:-}" ]]; then
  if [[ -z "${KEYSTORE_PASSWORD:-}" ]]; then
    echo "Error: KEYSTORE_PASSWORD must be set when KEYSTORE_FILE is provided" >&2
    exit 1
  fi
  echo "Signing hardened APK with permanent keystore"
  "$BUILD_TOOLS/apksigner" sign \
    --ks "$KEYSTORE_FILE" \
    --ks-type PKCS12 \
    --ks-key-alias ottguild \
    --ks-pass env:KEYSTORE_PASSWORD \
    --key-pass env:KEYSTORE_PASSWORD \
    --out "$OUTPUT_APK" \
    "$ALIGNED_APK"
else
  DEBUG_KS="${HOME}/.android/debug.keystore"
  if [[ ! -f "$DEBUG_KS" ]]; then
    mkdir -p "$(dirname "$DEBUG_KS")"
    keytool -genkeypair -noprompt \
      -keystore "$DEBUG_KS" \
      -storepass android \
      -alias androiddebugkey \
      -keypass android \
      -keyalg RSA \
      -keysize 2048 \
      -validity 10000 \
      -dname "CN=Android Debug,O=Android,C=US"
  fi
  echo "Signing hardened APK with debug keystore"
  "$BUILD_TOOLS/apksigner" sign \
    --ks "$DEBUG_KS" \
    --ks-key-alias androiddebugkey \
    --ks-pass pass:android \
    --key-pass pass:android \
    --out "$OUTPUT_APK" \
    "$ALIGNED_APK"
fi

"$BUILD_TOOLS/zipalign" -c -p 4 "$OUTPUT_APK"
"$BUILD_TOOLS/apksigner" verify --verbose "$OUTPUT_APK"
echo "Hardened APK ready: $OUTPUT_APK"
