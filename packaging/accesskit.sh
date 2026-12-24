# accesskit.sh: Prebuilt AccessKit for the Linux packages, sourced by them
# Needs: curl, unzip
#
# dentrite loads it at run time for screen readers. Follow the version its
# c/accesskit.d was checked against. No AArch64 Linux build upstream.
ACCESSKIT_VERSION=0.23.2
ACCESSKIT_SHA256=c7fa84f8f34fca909f662375737a54f98b17cf9eae51fffd94ab3d9f662e3681

# fetch_accesskit <cache-dir> <dest-dir>
# Puts libaccesskit.so and its licenses in dest-dir, keeping the archive.
fetch_accesskit() {
    local dir="accesskit-c-${ACCESSKIT_VERSION}"
    local zip="$1/${dir}.zip"
    local dest="$2"

    if [[ ! -s "${zip}" ]]; then
        echo "==> Fetching AccessKit..."
        mkdir -p "$1"
        curl -fsSL --retry 5 --retry-delay 3 --retry-all-errors --connect-timeout 20 \
            -o "${zip}.part" \
            "https://github.com/AccessKit/accesskit-c/releases/download/${ACCESSKIT_VERSION}/${dir}.zip"
        mv "${zip}.part" "${zip}"
    fi
    echo "${ACCESSKIT_SHA256}  ${zip}" | sha256sum -c --quiet
    mkdir -p "${dest}"
    unzip -q -o -j "${zip}" "${dir}/LICENSE*" "${dir}/lib/linux/x86_64/shared/libaccesskit.so" -d "${dest}"
}
