#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_BUNDLE="${SCRIPT_DIR}/build/CVMic.driver"
HAL_DIR="/Library/Audio/Plug-Ins/HAL"
DST_BUNDLE="${HAL_DIR}/CVMic.driver"

if [[ "${EUID}" -ne 0 ]]; then
    echo "Re-executing with sudo..."
    exec sudo "$0" "$@"
fi

if [[ ! -d "${SRC_BUNDLE}" ]]; then
    echo "Bundle not found at ${SRC_BUNDLE}; building first..."
    "${SCRIPT_DIR}/build.sh"
fi

echo "Installing ${DST_BUNDLE}..."
mkdir -p "${HAL_DIR}"
rm -rf "${DST_BUNDLE}"
ditto "${SRC_BUNDLE}" "${DST_BUNDLE}"

chown -R root:wheel "${DST_BUNDLE}"
chmod -R go-w "${DST_BUNDLE}"
chmod 755 "${DST_BUNDLE}" "${DST_BUNDLE}/Contents" "${DST_BUNDLE}/Contents/MacOS" "${DST_BUNDLE}/Contents/MacOS/CVMic"
chmod 644 "${DST_BUNDLE}/Contents/Info.plist"

echo "Restarting coreaudiod..."
killall -9 coreaudiod 2>/dev/null || true

for _ in 1 2 3 4 5 6 7 8 9 10; do
    sleep 0.5
    if system_profiler SPAudioDataType 2>/dev/null | grep -q "CVMic"; then
        echo "OK: CVMic is active in CoreAudio."
        exit 0
    fi
done

echo "WARNING: coreaudiod restarted, but CVMic was not detected by system_profiler SPAudioDataType within 5s." >&2
echo "Inspect logs: log show --last 2m --predicate 'process == \"coreaudiod\"'" >&2
exit 1
