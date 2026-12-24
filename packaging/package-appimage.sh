#!/bin/bash
# package-appimage.sh: Build and package vrcd desktop (with server) as an AppImage
# Usage: [DC=COMPILER] ./package-appimage.sh [-c COMPILER]
# Needs: appimagetool, linuxdeploy, and the SDL3, FreeType and HarfBuzz
#        development libraries (libsdl3-dev, libfreetype-dev, libharfbuzz-dev)
#        Bundles SDL3_image when installed (libsdl3-image0)
#        On x86_64, unzip, for the AccessKit it downloads
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="$(cat "${SCRIPT_DIR}/VERSION")"
BINARY="${SCRIPT_DIR}/desktop/vrcd_desktop"
SERVER_BINARY="${SCRIPT_DIR}/server/vrcd_server"
# Host architecture: dub builds natively and linuxdeploy inspects what it
# bundles, so there is no cross-build. uname -m names match the tooling's.
ARCH="$(uname -m)"
case "${ARCH}" in
    x86_64|aarch64) ;;
    *) echo "error: unsupported architecture: ${ARCH}" >&2; exit 1 ;;
esac
OUTPUT="${SCRIPT_DIR}/vrcd-desktop-${VERSION}-${ARCH}.AppImage"
# Desktop entry, icon, and AppStream metadata are the Flatpak's: one app ID,
# the one the app sets as SDL_HINT_APP_ID.
APP_ID="io.github.dd86k.vrcd"
META_DIR="${SCRIPT_DIR}/packaging/flatpak"
# CLI flag for compiler; env var DC is also respected natively by dub
COMPILER=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -c|--compiler) COMPILER="$2"; shift 2 ;;
        --compiler=*)  COMPILER="${1#*=}"; shift ;;
        *) echo "error: unknown argument: $1" >&2; exit 1 ;;
    esac
done

# Check for required tools
for tool in appimagetool linuxdeploy; do
    if ! command -v "${tool}" &>/dev/null && ! command -v "${tool}-${ARCH}.AppImage" &>/dev/null; then
        echo "error: ${tool} not found in PATH (or as ${tool}-${ARCH}.AppImage)" >&2
        echo "  appimagetool: https://github.com/AppImage/AppImageKit/releases" >&2
        echo "  linuxdeploy:  https://github.com/linuxdeploy/linuxdeploy/releases" >&2
        exit 1
    fi
done

run_tool() {
    local name="$1"; shift
    if command -v "${name}" &>/dev/null; then
        "${name}" "$@"
    else
        "${name}-${ARCH}.AppImage" "$@"
    fi
}

# Work entirely in /tmp to avoid vboxsf symlink restrictions
WORKDIR="$(mktemp -d /tmp/vrcd-appimage.XXXXXX)"
APPDIR="${WORKDIR}/vrcd-desktop.AppDir"
trap 'rm -rf "${WORKDIR}"' EXIT

echo "==> Building vrcd desktop (release)..."
DUB_COMPILER_ARG=()
if [[ -n "${COMPILER}" ]]; then
    DUB_COMPILER_ARG=(--compiler="${COMPILER}")
    echo "    compiler: ${COMPILER}"
fi
# dentrite links SDL3, FreeType and HarfBuzz, so they are DT_NEEDED entries
# linuxdeploy resolves and bundles on its own, along with what they in turn
# need. SDL3_image is dlopen'd for pictures other than PNG, so it is named by
# hand below.

# The app embeds the Windows build of :pipehelper ("Open in VRChat" on
# Linux) when pipehelper/build.sh has run first.
if [[ ! -f "${SCRIPT_DIR}/pipehelper/vrcd-pipehelper.exe" ]]; then
    echo "warning: pipehelper/vrcd-pipehelper.exe not found, run pipehelper/build.sh," >&2
    echo "         \"Open in VRChat\" IPC will fall back to self-invite" >&2
fi
dub build :desktop --build=release "${DUB_COMPILER_ARG[@]}"

# The server rides along for "Use local server", which looks beside the app
# first. Default configuration, unlike the app: libcurl is dlopen'd from the
# host, so TLS uses the host's own CA store rather than a bundled OpenSSL
# looking for certificates where Ubuntu keeps them.
echo "==> Building vrcd server (release)..."
dub build :server --build=release "${DUB_COMPILER_ARG[@]}"

echo "==> Creating AppDir in ${WORKDIR}..."
mkdir -p "${APPDIR}/usr/bin"

cp "${BINARY}" "${APPDIR}/usr/bin/vrcd_desktop"
cp "${SERVER_BINARY}" "${APPDIR}/usr/bin/vrcd_server"

# appimagetool looks for <desktop file name>.appdata.xml only.
mkdir -p "${APPDIR}/usr/share/metainfo"
cp "${META_DIR}/${APP_ID}.desktop" "${APPDIR}/${APP_ID}.desktop"
cp "${META_DIR}/${APP_ID}.png" "${APPDIR}/${APP_ID}.png"
cp "${META_DIR}/${APP_ID}.metainfo.xml" "${APPDIR}/usr/share/metainfo/${APP_ID}.appdata.xml"

echo "==> Bundling libraries with linuxdeploy..."
EXTRA_LIBS=()
SDL_IMAGE="$(ldconfig -p | awk '/libSDL3_image\.so\.0 / { print $NF; exit }')"
if [[ -n "${SDL_IMAGE}" ]]; then
    EXTRA_LIBS=(--library "${SDL_IMAGE}")
else
    echo "warning: SDL3_image not found, pictures other than PNG will not load" >&2
fi
# dentrite loads AccessKit at run time for screen readers. Follow the version its
# c/accesskit.d was checked against. No AArch64 Linux build upstream.
ACCESSKIT_VERSION=0.23.2
ACCESSKIT_SHA256=c7fa84f8f34fca909f662375737a54f98b17cf9eae51fffd94ab3d9f662e3681
if [[ "${ARCH}" == x86_64 ]]; then
    ACCESSKIT_DIR="accesskit-c-${ACCESSKIT_VERSION}"
    ACCESSKIT_ZIP="${SCRIPT_DIR}/packaging/deps/cache/${ACCESSKIT_DIR}.zip"
    if [[ ! -s "${ACCESSKIT_ZIP}" ]]; then
        echo "==> Fetching AccessKit..."
        mkdir -p "$(dirname "${ACCESSKIT_ZIP}")"
        curl -fsSL --retry 5 --retry-delay 3 --retry-all-errors --connect-timeout 20 \
            -o "${ACCESSKIT_ZIP}.part" \
            "https://github.com/AccessKit/accesskit-c/releases/download/${ACCESSKIT_VERSION}/${ACCESSKIT_DIR}.zip"
        mv "${ACCESSKIT_ZIP}.part" "${ACCESSKIT_ZIP}"
    fi
    echo "${ACCESSKIT_SHA256}  ${ACCESSKIT_ZIP}" | sha256sum -c --quiet
    unzip -q "${ACCESSKIT_ZIP}" "${ACCESSKIT_DIR}/LICENSE*" \
        "${ACCESSKIT_DIR}/lib/linux/x86_64/shared/libaccesskit.so" -d "${WORKDIR}"
    EXTRA_LIBS+=(--library "${WORKDIR}/${ACCESSKIT_DIR}/lib/linux/x86_64/shared/libaccesskit.so")
    mkdir -p "${APPDIR}/usr/share/doc/accesskit"
    cp "${WORKDIR}/${ACCESSKIT_DIR}"/LICENSE* "${APPDIR}/usr/share/doc/accesskit/"
else
    echo "warning: no AccessKit for ${ARCH}, screen readers will not work" >&2
fi
run_tool linuxdeploy \
    --appdir "${APPDIR}" \
    "${EXTRA_LIBS[@]}" \
    --executable "${APPDIR}/usr/bin/vrcd_desktop" \
    --executable "${APPDIR}/usr/bin/vrcd_server" \
    --desktop-file "${APPDIR}/${APP_ID}.desktop" \
    --icon-file "${APPDIR}/${APP_ID}.png"

# Fail loudly rather than shipping an AppImage that dies on a missing SDL3:
# linuxdeploy reports a library it could not deploy as a warning and carries on.
for lib in libSDL3 libsqlite3; do
    if ! compgen -G "${APPDIR}/usr/lib/${lib}.so*" >/dev/null; then
        echo "error: ${lib} was not bundled into the AppDir" >&2
        exit 1
    fi
done

# AppRun, written after linuxdeploy: it leaves an existing AppRun alone but
# creates one as a symlink to the executable when there is none, and writing
# through that symlink would overwrite the binary.
#
# Nothing sets LD_LIBRARY_PATH here. linuxdeploy patches the RPATH of what it
# deploys to $ORIGIN/../lib, so the bundle is found without it, and the app
# spawns processes that belong to the host (notify-send, and Proton's own wine
# under the game's prefix for "Open in VRChat") -- those inherit the
# environment, and a bundled library ahead of the system one is how they break.
rm -f "${APPDIR}/AppRun"
cat > "${APPDIR}/AppRun" <<'EOF'
#!/bin/bash
HERE="$(dirname "$(readlink -f "${0}")")"
exec "${HERE}/usr/bin/vrcd_desktop" "$@"
EOF
chmod +x "${APPDIR}/AppRun"

# appimagetool fetches the type-2 runtime from a release asset at packaging
# time and gives up on the first failure, so an upstream hiccup (a 500, a
# rate limit) fails a build that is otherwise complete. Fetch it here instead:
# curl retries, and the result is kept so later runs need no network at all.
RUNTIME="${APPIMAGE_RUNTIME_FILE:-${SCRIPT_DIR}/packaging/deps/cache/runtime-${ARCH}}"
if [[ ! -s "${RUNTIME}" ]]; then
    echo "==> Fetching AppImage runtime..."
    mkdir -p "$(dirname "${RUNTIME}")"
    if ! curl -fsSL --retry 5 --retry-delay 3 --retry-all-errors --connect-timeout 20 \
        -o "${RUNTIME}.part" \
        https://github.com/AppImage/type2-runtime/releases/download/continuous/runtime-${ARCH}
    then
        rm -f "${RUNTIME}.part"
        echo "error: could not download the AppImage runtime" >&2
        echo "  download it manually and pass APPIMAGE_RUNTIME_FILE=/path/to/runtime-${ARCH}" >&2
        exit 1
    fi
    # A forge error page served as the asset would be saved just as happily.
    if [[ "$(head -c 4 "${RUNTIME}.part")" != $'\x7fELF' ]]; then
        rm -f "${RUNTIME}.part"
        echo "error: downloaded AppImage runtime is not an ELF binary" >&2
        exit 1
    fi
    mv "${RUNTIME}.part" "${RUNTIME}"
fi

echo "==> Packaging AppImage..."
ARCH="${ARCH}" run_tool appimagetool --runtime-file "${RUNTIME}" "${APPDIR}" "${WORKDIR}/out.AppImage"

echo "==> Copying result to ${OUTPUT}..."
cp "${WORKDIR}/out.AppImage" "${OUTPUT}"

echo "==> Done: ${OUTPUT}"
