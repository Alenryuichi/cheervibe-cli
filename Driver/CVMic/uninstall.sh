#!/usr/bin/env bash
set -euo pipefail

DST_BUNDLE="/Library/Audio/Plug-Ins/HAL/CVMic.driver"

if [[ "${EUID}" -ne 0 ]]; then
    echo "Re-executing with sudo..."
    exec sudo "$0" "$@"
fi

if [[ -d "${DST_BUNDLE}" ]]; then
    echo "Removing ${DST_BUNDLE}..."
    rm -rf "${DST_BUNDLE}"
else
    echo "${DST_BUNDLE} is already absent."
fi

echo "Restarting coreaudiod..."
killall -9 coreaudiod 2>/dev/null || true

for _ in 1 2 3 4 5 6 7 8 9 10; do
    sleep 0.5
    if ! system_profiler SPAudioDataType 2>/dev/null | grep -q "CVMic"; then
        echo "OK: CVMic removed and absent from CoreAudio."
        exit 0
    fi
done

echo "WARNING: CVMic still appears in system_profiler SPAudioDataType after 5s." >&2
exit 1
