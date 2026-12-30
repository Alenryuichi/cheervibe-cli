#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="${SCRIPT_DIR}/build"
BUNDLE_DIR="${BUILD_DIR}/CVMic.driver"
CONTENTS_DIR="${BUNDLE_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
BIN_PATH="${MACOS_DIR}/CVMic"
PLIST_SRC="${SCRIPT_DIR}/Info.plist"
PLIST_DST="${CONTENTS_DIR}/Info.plist"
SRC_PATH="${SCRIPT_DIR}/CVMicPlugin.c"

echo "[1/5] Linting Info.plist..."
plutil -lint "${PLIST_SRC}"

echo "[2/5] Preparing bundle structure..."
rm -rf "${BUNDLE_DIR}"
mkdir -p "${MACOS_DIR}"
cp "${PLIST_SRC}" "${PLIST_DST}"

echo "[3/5] Compiling CVMicPlugin.c (Pure C11, -Oz -flto)..."
clang \
    -std=c11 \
    -Oz \
    -flto \
    -fvisibility=hidden \
    -fno-exceptions \
    -fno-unwind-tables \
    -Wall \
    -Wextra \
    -Werror \
    -bundle \
    -framework CoreFoundation \
    -Wl,-dead_strip \
    -Wl,-no_data_const \
    -Wl,-exported_symbol,_CVMic_Create \
    -o "${BIN_PATH}" \
    "${SRC_PATH}"

echo "[4/5] Stripping & ad-hoc codesigning..."
strip -x "${BIN_PATH}"
codesign -s - --force "${BUNDLE_DIR}"
codesign --verify --strict "${BUNDLE_DIR}"

echo "[5/5] Verifying dynamic dependencies, exports, and bundle size..."
OTOOL_OUT="$(otool -L "${BIN_PATH}" | tail -n +2 | sed 's/^[[:space:]]*//')"
echo "${OTOOL_OUT}"

LIB_COUNT="$(printf '%s\n' "${OTOOL_OUT}" | grep -c .)"
if [[ "${LIB_COUNT}" -ne 2 ]]; then
    echo "ERROR: Expected exactly 2 linked libraries, got ${LIB_COUNT}" >&2
    exit 1
fi
if ! printf '%s\n' "${OTOOL_OUT}" | grep -q "CoreFoundation.framework"; then
    echo "ERROR: Missing CoreFoundation.framework dependency" >&2
    exit 1
fi
if ! printf '%s\n' "${OTOOL_OUT}" | grep -q "/usr/lib/libSystem.B.dylib"; then
    echo "ERROR: Missing libSystem.B.dylib dependency" >&2
    exit 1
fi

EXPORTED_SYMS="$(nm -gU "${BIN_PATH}" | awk '{print $NF}')"
if [[ "${EXPORTED_SYMS}" != "_CVMic_Create" ]]; then
    echo "ERROR: Expected single exported symbol _CVMic_Create, got: ${EXPORTED_SYMS}" >&2
    exit 1
fi

BIN_BYTES="$(stat -f%z "${BIN_PATH}")"
BUNDLE_BYTES="$(find "${BUNDLE_DIR}" -type f -exec stat -f%z {} + | awk '{s+=$1} END{print s}')"
echo "Binary size: ${BIN_BYTES} bytes ($(( (BIN_BYTES + 1023) / 1024 )) KB)"
echo "Bundle payload size: ${BUNDLE_BYTES} bytes ($(( (BUNDLE_BYTES + 1023) / 1024 )) KB)"

MAX_BUNDLE_BYTES=40960
if [[ "${BUNDLE_BYTES}" -ge "${MAX_BUNDLE_BYTES}" ]]; then
    echo "ERROR: Bundle size ${BUNDLE_BYTES} bytes exceeds 40 KB limit (${MAX_BUNDLE_BYTES})" >&2
    exit 1
fi

echo "OK: Built ${BUNDLE_DIR}"
