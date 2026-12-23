#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Re-enter Nix FHS shell when invoked from nix-shell.
if [[ -n "${WONDERFUL_FHS_CMD:-}" && -z "${WONDERFUL_FHS:-}" ]]; then
    cmd="$(printf '%q' "$0")"
    for arg in "$@"; do
        cmd+=" $(printf '%q' "${arg}")"
    done
    exec "${WONDERFUL_FHS_CMD}" -c "exec ${cmd}"
fi

OUT_DIR="${ROOT_DIR}/out/zumapro"
DIST_DIR="${ROOT_DIR}/dist"
CACHE_DIR="${HOME}/.cache/wonderful"
TC_DIR="${CACHE_DIR}/toolchains/gcc-14.2.0-nolibc/aarch64-linux"
AK3_DIR="${ROOT_DIR}/.wonderful/AnyKernel3"

GCC_URL="https://mirrors.edge.kernel.org/pub/tools/crosstool/files/bin/x86_64/14.2.0/x86_64-gcc-14.2.0-nolibc-aarch64-linux.tar.xz"
AK3_REPO="https://github.com/osm0sis/AnyKernel3.git"

JOBS="$(nproc)"
CLEAN=0
NO_KSU=0
QUIET=0

usage() {
    cat <<EOF
Usage: $0 [options]
  --clean       wipe out/zumapro before building
  --no-ksu      build without KernelSU-Next / SUSFS
  --jobs N      parallel jobs (default: ${JOBS})
  --quiet       write compiler output only to out/zumapro/build.log
  -h, --help    show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --clean) CLEAN=1; shift ;;
        --no-ksu) NO_KSU=1; shift ;;
        --jobs) JOBS="$2"; shift 2 ;;
        --quiet) QUIET=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
    esac
done

ensure_toolchain() {
    if [[ -x "${TC_DIR}/bin/aarch64-linux-gcc" ]]; then
        return
    fi
    echo "==> Downloading GCC 14.2.0 aarch64 cross-toolchain..."
    mkdir -p "${CACHE_DIR}/toolchains"
    local tarball="${CACHE_DIR}/toolchains/gcc-14.2.0-aarch64.tar.xz"
    curl -fL --retry 3 "${GCC_URL}" -o "${tarball}"
    tar -xf "${tarball}" -C "${CACHE_DIR}/toolchains"
    mv "${CACHE_DIR}/toolchains/gcc-14.2.0-nolibc" "${CACHE_DIR}/toolchains/gcc-14.2.0-nolibc" 2>/dev/null || true
    rm -f "${tarball}"
}

ensure_anykernel() {
    if [[ -d "${AK3_DIR}/tools" ]]; then
        return
    fi
    echo "==> Fetching AnyKernel3..."
    mkdir -p "$(dirname "${AK3_DIR}")"
    if [[ -d "${ROOT_DIR}/../AnyKernel3-zumapro/tools" ]]; then
        cp -a "${ROOT_DIR}/../AnyKernel3-zumapro" "${AK3_DIR}"
        rm -f "${AK3_DIR}/Image.lz4" "${AK3_DIR}/dtb"
    else
        git clone --depth 1 "${AK3_REPO}" "${AK3_DIR}"
    fi
}

ensure_toolchain
ensure_anykernel

export ARCH=arm64
export SUBARCH=arm64
export CROSS_COMPILE="${TC_DIR}/bin/aarch64-linux-"
export PATH="${TC_DIR}/bin:${PATH}"
export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-wonderful}"
export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-komodo}"

if [[ "${CLEAN}" -eq 1 ]]; then
    rm -rf "${OUT_DIR}"
fi
mkdir -p "${OUT_DIR}" "${DIST_DIR}"

echo "==> Configuring zumapro_defconfig + wonderful/wonderful.config..."
make -C "${ROOT_DIR}" O="${OUT_DIR}" zumapro_defconfig

FRAG="${OUT_DIR}/wonderful.merged.config"
cp "${ROOT_DIR}/wonderful/wonderful.config" "${FRAG}"
if [[ "${NO_KSU}" -eq 1 ]]; then
    cat >> "${FRAG}" <<EOF
# CONFIG_KSU is not set
# CONFIG_KSU_SUSFS is not set
EOF
fi

"${ROOT_DIR}/scripts/kconfig/merge_config.sh" -m -O "${OUT_DIR}" "${OUT_DIR}/.config" "${FRAG}"
make -C "${ROOT_DIR}" O="${OUT_DIR}" olddefconfig

# Check that critical config options survived olddefconfig.
check_cfg() {
    local sym="$1"
    if ! grep -q "^${sym}=" "${OUT_DIR}/.config"; then
        echo "WARNING: ${sym} did not survive olddefconfig!" >&2
    fi
}
for sym in CONFIG_INTEGRATE_MODULES CONFIG_LRU_GEN_ENABLED CONFIG_TCP_CONG_BBR \
           CONFIG_DEFAULT_BBR CONFIG_ZRAM_GS_WRITEBACK CONFIG_SYSVIPC \
           CONFIG_POSIX_MQUEUE CONFIG_PID_NS CONFIG_IPC_NS CONFIG_USER_NS \
           CONFIG_MEMCG CONFIG_CFS_BANDWIDTH CONFIG_CGROUP_PIDS CONFIG_DEVTMPFS \
           CONFIG_NOMOUNT CONFIG_VHOST_NET CONFIG_TRANSPARENT_HUGEPAGE \
           CONFIG_TRANSPARENT_HUGEPAGE_MADVISE CONFIG_HUGETLBFS CONFIG_KSM \
           CONFIG_IO_URING; do
    check_cfg "${sym}"
done
if [[ "${NO_KSU}" -eq 0 ]]; then
    check_cfg CONFIG_KSU
    check_cfg CONFIG_KSU_SUSFS
fi

echo "==> Generating embedded root-only build_info header..."
BUILD_SHA="$(git -C "${ROOT_DIR}" rev-parse --short=8 HEAD 2>/dev/null || echo nogit)"
BUILD_DATE="$(date '+%Y-%m-%d %H:%M %z')"
BUILD_VER="${WONDERFUL_VERSION:-1.0.0-beta1}"
BUILD_CHAN="${WONDERFUL_CHANNEL:-beta}"
BUILD_DEV="${WONDERFUL_DEVELOPER:-Phapoom Saksri}"
BUILD_GH="${WONDERFUL_GITHUB:-blueskychan-dev}"
BUILD_VAR="KSUN-SUSFS-NM-KVM"
[[ "${NO_KSU}" -eq 1 ]] && BUILD_VAR="Vanilla-KVM"
BUILD_DEV_TARGET="zumapro"
BUILD_URL="${WONDERFUL_URL:-https://github.com/wonderful-mobile/android_kernel_google_zumapro/releases}"
SIGN_KEY="${WONDERFUL_SIGNING_KEY:-${HOME}/.config/wonderful/signing.key}"
SIGN_KEY_ID="${WONDERFUL_KEY_ID:-blueskychan-dev}"
BUILD_SIG=""
if [[ -f "${SIGN_KEY}" ]]; then
    if command -v openssl >/dev/null 2>&1; then
        BUILD_SIG="$(printf 'build_date=%s\nchannel=%s\ncommit=%s\ndeveloper=%s\ndevice=%s\ngithub=%s\nvariant=%s\nversion=%s\n' \
            "${BUILD_DATE}" "${BUILD_CHAN}" "${BUILD_SHA}" "${BUILD_DEV}" "${BUILD_DEV_TARGET}" "${BUILD_GH}" "${BUILD_VAR}" "${BUILD_VER}" \
            | openssl dgst -sha256 -sign "${SIGN_KEY}" | base64 -w0)"
    elif command -v nix-shell >/dev/null 2>&1; then
        BUILD_SIG="$(printf 'build_date=%s\nchannel=%s\ncommit=%s\ndeveloper=%s\ndevice=%s\ngithub=%s\nvariant=%s\nversion=%s\n' \
            "${BUILD_DATE}" "${BUILD_CHAN}" "${BUILD_SHA}" "${BUILD_DEV}" "${BUILD_DEV_TARGET}" "${BUILD_GH}" "${BUILD_VAR}" "${BUILD_VER}" \
            | nix-shell -p openssl --run "openssl dgst -sha256 -sign '${SIGN_KEY}' | base64 -w0")"
    fi
fi
{
    echo '/* Auto-generated by build.sh — embedded in .rodata and exposed only via root prctl supercall */'
    echo '#define WONDERFUL_BUILD_INFO_STR \'
    printf '\t"version=%s\\n" \\\n' "${BUILD_VER}"
    printf '\t"channel=%s\\n" \\\n' "${BUILD_CHAN}"
    printf '\t"developer=%s\\n" \\\n' "${BUILD_DEV}"
    printf '\t"github=%s\\n" \\\n' "${BUILD_GH}"
    printf '\t"build_date=%s\\n" \\\n' "${BUILD_DATE}"
    printf '\t"commit=%s\\n" \\\n' "${BUILD_SHA}"
    printf '\t"variant=%s\\n" \\\n' "${BUILD_VAR}"
    printf '\t"device=%s\\n" \\\n' "${BUILD_DEV_TARGET}"
    if [[ -n "${BUILD_SIG}" ]]; then
        printf '\t"key_id=%s\\n" \\\n' "${SIGN_KEY_ID}"
        printf '\t"signature=%s\\n" \\\n' "${BUILD_SIG}"
        echo "==> Signed build_info with key_id=${SIGN_KEY_ID}" >&2
    fi
    printf '\t"url=%s\\n"\n' "${BUILD_URL}"
} > "${ROOT_DIR}/kernel/wonderful_build_info.h"

echo "==> Building Image.lz4 and zumapro DTBs (${JOBS} jobs)..."
BUILD_LOG="${OUT_DIR}/build.log"
MAKE_ARGS=(
    -C "${ROOT_DIR}"
    O="${OUT_DIR}"
    -j"${JOBS}"
    Image.lz4
    dtbs
)
if [[ "${QUIET}" -eq 1 ]]; then
    make "${MAKE_ARGS[@]}" >"${BUILD_LOG}" 2>&1
else
    make "${MAKE_ARGS[@]}" 2>&1 | tee "${BUILD_LOG}"
fi

IMAGE="${OUT_DIR}/arch/arm64/boot/Image.lz4"
DTB_DIR="${OUT_DIR}/google-devices/zumapro/dts"
DTBS=(
    "${DTB_DIR}/zumapro-a0-foplp.dtb"
    "${DTB_DIR}/zumapro-a0-ipop.dtb"
    "${DTB_DIR}/zumapro-a1-foplp.dtb"
    "${DTB_DIR}/zumapro-a1-ipop.dtb"
)
[[ -f "${IMAGE}" ]] || { echo "Missing ${IMAGE}" >&2; exit 1; }
for d in "${DTBS[@]}"; do
    [[ -f "${d}" ]] || { echo "Missing ${d}" >&2; exit 1; }
done

KVER="$(make -s -C "${ROOT_DIR}" O="${OUT_DIR}" kernelrelease)"
SHA="$(git -C "${ROOT_DIR}" rev-parse --short=8 HEAD 2>/dev/null || echo nogit)"
DATE="$(date +%Y%m%d)"
VARIANT="KSUN-SUSFS"
[[ "${NO_KSU}" -eq 1 ]] && VARIANT="Vanilla"
ZIP_NAME="Wonderful-${BUILD_VER}-zumapro-${VARIANT}-${SHA}.zip"
ZIP_PATH="${DIST_DIR}/${ZIP_NAME}"

echo "==> Packaging ${ZIP_NAME}..."
STAGE="${OUT_DIR}/ak3-stage"
rm -rf "${STAGE}"
cp -a "${AK3_DIR}" "${STAGE}"
rm -rf "${STAGE}/.git" "${STAGE}/README.md"
cp "${ROOT_DIR}/wonderful/anykernel.sh" "${STAGE}/anykernel.sh"
cp "${IMAGE}" "${STAGE}/Image.lz4"
cat "${DTBS[@]}" > "${STAGE}/dtb"

rm -f "${ZIP_PATH}"
(cd "${STAGE}" && zip -r9 "${ZIP_PATH}" . -x '*.git*')
sha256sum "${ZIP_PATH}" | tee "${ZIP_PATH}.sha256"

echo "==> Done: ${ZIP_PATH}"
