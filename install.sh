#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_BIN_DIR="${HOME}/.local/bin"
CONFIG_PROFILES_DIR="${HOME}/.config/cheervibe/profiles"
WITH_DRIVER=false

usage() {
    cat <<'EOF'
Usage: ./install.sh [--with-driver] [--bin-dir <path>]

Builds and installs cheervibe-cli (`cv` + `cvd` + `CVMic.driver`):
  1. Builds the pure C11 CoreAudio HAL driver (`./Driver/CVMic/build.sh`)
  2. Builds size-optimized Swift binaries (`swift build -c release -Xswiftc -Osize`)
  3. Strips (`strip -x`), ad-hoc signs (`codesign -s - --force`), and installs `cv` & `cvd` to ~/.local/bin
  4. Copies `profiles/*.yaml` into ~/.config/cheervibe/profiles/
  5. With `--with-driver`: installs `CVMic.driver` into `/Library/Audio/Plug-Ins/HAL/` via sudo
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --with-driver)
            WITH_DRIVER=true
            shift
            ;;
        --bin-dir)
            INSTALL_BIN_DIR="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

cd "${SCRIPT_DIR}"

echo "[1/4] Building open-source CoreAudio HAL driver (CVMic.driver)..."
./Driver/CVMic/build.sh

echo "[2/4] Building size-optimized release binaries (cv, cvd)..."
swift build -c release -Xswiftc -Osize

echo "[3/4] Installing cv & cvd to ${INSTALL_BIN_DIR}..."
mkdir -p "${INSTALL_BIN_DIR}" "${CONFIG_PROFILES_DIR}"

for bin in cv cvd; do
    src=".build/release/${bin}"
    tmp="${INSTALL_BIN_DIR}/.${bin}.tmp.$$"
    dst="${INSTALL_BIN_DIR}/${bin}"
    cp -f "${src}" "${tmp}"
    chmod 755 "${tmp}"
    strip -x "${tmp}"
    codesign -s - --force "${tmp}"
    mv -f "${tmp}" "${dst}"
done

for profile_src in profiles/*.yaml; do
    profile_name="$(basename "${profile_src}")"
    profile_dst="${CONFIG_PROFILES_DIR}/${profile_name}"
    if [[ ! -f "${profile_dst}" ]]; then
        cp -f "${profile_src}" "${profile_dst}"
        echo "Copied preset profile to ${profile_dst}"
    else
        echo "Kept existing ${profile_dst} (not overwritten)"
    fi
done

if [[ "${WITH_DRIVER}" == "true" ]]; then
    echo "[4/4] Installing CVMic.driver into /Library/Audio/Plug-Ins/HAL/ (requires sudo)..."
    sudo ./Driver/CVMic/install.sh
else
    echo "[4/4] Skipped system HAL driver install (re-run with --with-driver to install CVMic.driver)."
fi

echo ""
echo "Installation complete!"
echo "  cv:  ${INSTALL_BIN_DIR}/cv"
echo "  cvd: ${INSTALL_BIN_DIR}/cvd"
echo ""
echo "Next steps:"
echo "  1. Ensure '${INSTALL_BIN_DIR}' is in your PATH"
echo "  2. Run 'cv daemon install && cv daemon start' to enable background voice & UDS proxy"
echo "  3. Run 'cv doctor' to verify Bluetooth TCC, device connection, and virtual microphone"
