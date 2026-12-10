#!/usr/bin/env bash
# ===================================================================================
# build_kernel_zip.sh
# Automated kernel build + flashable zip script from bone-machine's A52s 5G kernel
# ===================================================================================

set -euo pipefail
BUILD_ARGS=("$@")
THREAD_COUNT="$(nproc)"
HOST_OS="$(uname -s)"
HOST_ARCH="$(uname -m)"

# ─── Colour helpers ───────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

info()    { echo -e "${CYAN}${BOLD}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}${BOLD}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}${BOLD}[WARN]${NC}  $*"; }
die()     { echo -e "${RED}${BOLD}[ERR]${NC}   $*" >&2; exit 1; }

# build vars
CLEAN_BUILD=false
DEFCONFIG_DIRTY=false
ROM_TYPE="One-UI"

for arg in "${BUILD_ARGS[@]}"
do
    case "$arg" in
        clean)
            info "'clean' argument passed to the build script."
            CLEAN_BUILD=true
            ;;
        aosp)
            info "'aosp' argument passed to the build script."
            ROM_TYPE="AOSP"
            DEFCONFIG_DIRTY=true
            ;;
        *)
            die "'$arg' isnt a valid argument!"
            ;;
    esac
done

# ─── Trap: clean up any mktemp dirs on unexpected exit ────────────────────────
TMP_CLANG=""
TMP_MAGISK=""
cleanup_tmp() {
    if [[ -n "$TMP_CLANG" && -d "$TMP_CLANG" ]]; then
        rm -rf "$TMP_CLANG"
    fi
    if [[ -n "$TMP_MAGISK" && -d "$TMP_MAGISK" ]]; then
        rm -rf "$TMP_MAGISK"
    fi
}
trap cleanup_tmp EXIT

# ─── Derived build metadata ───────────────────────────────────────────────────
SHA=$(git rev-parse --short HEAD)
BUILD_DATE="$(date +%Y-%m-%d)"

# ─── Hardcoded config ─────────────────────────────────────────────────────────
AUTHOR="ghost"
DEVICE="a52sxq"
KBUILD_BUILD_USER="ghost"
KBUILD_BUILD_HOST="release"

case "$HOST_OS" in
    Linux)
        ;;
    *)
    die "Unsupported OS: $HOST_OS"
    ;;
esac

case "$HOST_ARCH" in
    x86_64)
        CLANG_URL="https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/mirror-goog-main-llvm-toolchain-source/clang-r596125.tar.gz"
        ;;
    aarch64|arm64)
        CLANG_URL="https://android.googlesource.com/platform/prebuilts/clang/host/linux-arm64/+archive/refs/heads/mirror-goog-main-llvm-toolchain-source/clang-r596125.tar.gz"
        ;;
    *)
        die "Unsupported architecture: $HOST_ARCH"
        ;;
esac

MAGISK_APK_URL="https://github.com/topjohnwu/Magisk/releases/download/v30.7/Magisk-v30.7.apk"

# Script lives in the kernel root — resolve its real location regardless of cwd
KERNEL_ROOT="$(cd "$(dirname "$0")" && pwd)"
CONFIG_SCRIPT="${KERNEL_ROOT}/scripts/config"
KSU_NAME="BakaSU"
KSU_DIR="${KERNEL_ROOT}/BakaSU"
TOOLCHAIN_DIR="${KERNEL_ROOT}/toolchain"
CLANG_DIR="${TOOLCHAIN_DIR}/clang"
MAGISKBOOT_BIN="${TOOLCHAIN_DIR}/magiskboot/magiskboot"
OUT_DIR="${KERNEL_ROOT}/out"
RELEASE_DIR="${KERNEL_ROOT}/release"
CUSTOM_PATCHES="${KERNEL_ROOT}/custom-patches"
FSTAB_PATCH="${CUSTOM_PATCHES}/unica_fstab.patch"
BASE_IMAGES_DIR="${KERNEL_ROOT}/base-images"
TEMPLATE_ZIP_DIR="${KERNEL_ROOT}/template-zip-file"
IMAGES_DIR="${TEMPLATE_ZIP_DIR}/images"
UPDATE_BINARY="${TEMPLATE_ZIP_DIR}/META-INF/com/google/android/update-binary"
BRANCH=$(git -C "$KERNEL_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null)
CONFIG_EXPORT="${RELEASE_DIR}/${ROM_TYPE}-Config.txt"

# ─── Sanity checks ────────────────────────────────────────────────────────────

for cmd in patch bison bc curl unzip zip cpio find sed git uname tar grep nproc cp chmod depmod kmod flex; do
    command -v "$cmd" &>/dev/null || die "Required command not found: $cmd"
done

# ─── Pre-flight checks ────────────────────────────────────────────────────────
info "Running pre-flight checks..."
PREFLIGHT_FAILED=0

# Helper: check a file exists
check_file() {
    local path="$1" desc="$2"
    if [[ ! -f "$path" ]]; then
        echo -e "${RED}${BOLD}[MISSING]${NC} ${desc}: ${path}"
        PREFLIGHT_FAILED=1
    fi
}

# Helper: check a directory exists
check_dir() {
    local path="$1" desc="$2"
    if [[ ! -d "$path" ]]; then
        echo -e "${RED}${BOLD}[MISSING]${NC} ${desc}: ${path}"
        PREFLIGHT_FAILED=1
    fi
}

# Helper: check a glob matches at least one file
check_glob() {
    local glob="$1" desc="$2"
    if ! compgen -G "$glob" > /dev/null 2>&1; then
        echo -e "${RED}${BOLD}[MISSING]${NC} ${desc}: ${glob}"
        PREFLIGHT_FAILED=1
    fi
}

# Flashable zip template
check_file "${FSTAB_PATCH}"                              "fstab patch for unified oneui zips"
check_file "${UPDATE_BINARY}"                            "update-binary"
check_dir  "${IMAGES_DIR}"                               "Flashable zip images dir"
check_dir  "${TEMPLATE_ZIP_DIR}/META-INF"                "Flashable zip META-INF dir"

# Firmware
check_dir  "${KERNEL_ROOT}/firmware/tsp_stm"             "Firmware source dir"
check_glob "${KERNEL_ROOT}/firmware/tsp_stm/fts5cu56a_a52sxq*" "TSP firmware file"

# Kernel defconfig
check_file "${KERNEL_ROOT}/arch/arm64/configs/vendor/a52sxq_kor_single_defconfig" "Kernel defconfig"

# ksu submodule
check_dir "${KSU_DIR}"                 "${KSU_NAME} submodule"

git -C "${KERNEL_ROOT}" rev-parse --git-dir >/dev/null 2>&1 \
    || die "Kernel root is not a git repository"

info "Updating git submodules..."
git -C "${KERNEL_ROOT}" submodule update --init --recursive --depth 1
if [  "$(git -C "${KSU_DIR}" rev-parse --is-shallow-repository)" = "true" ]; then 
    info "Unshallowing ${KSU_NAME}..."
    git -C "${KSU_DIR}" fetch --unshallow
fi
info "Fetching ${KSU_NAME} tags..."
git -C "${KSU_DIR}" fetch origin --tags
success "Submodules up to date"

check_file "${BASE_IMAGES_DIR}/oneui/boot/boot.img"               "One-UI boot image"
check_file "${BASE_IMAGES_DIR}/oneui/vendor_boot/vendor_boot.img" "One-UI vendor_boot image"
check_file "${BASE_IMAGES_DIR}/aosp/boot/boot.img"                "AOSP boot image"
check_file "${BASE_IMAGES_DIR}/aosp/vendor_boot/vendor_boot.img"  "AOSP vendor_boot image"

(( PREFLIGHT_FAILED == 0 )) || die "Pre-flight checks failed — fix the above before building"
success "Pre-flight checks passed"

KSU_VERSION="$(git -C "$KSU_DIR" describe --tags --abbrev=0)"
KSU_HASH=$(git -C "$KSU_DIR" rev-parse --short HEAD)
KSU_HASH_FULL=$(git -C "$KSU_DIR" rev-parse HEAD)
ROOT_DISPLAY="${KSU_NAME} ${KSU_VERSION}-(${KSU_HASH})"

# Print ksu version and hash
info "Using ${ROOT_DISPLAY}"
info "Full Hash: ${KSU_HASH_FULL}"

# ─── Step 2: Clang toolchain ──────────────────────────────────────────────────
if [[ -x "${CLANG_DIR}/bin/clang" ]] && "${CLANG_DIR}/bin/clang" --version >/dev/null 2>&1; then
    success "Clang already present and working at ${CLANG_DIR}, skipping download"
else
    info "Downloading Clang toolchain..."
    TMP_CLANG="$(mktemp -d)"
    curl -L --progress-meter "$CLANG_URL" -o "${TMP_CLANG}/clang.tar.gz" \
        || die "Failed to download Clang"
    info "Extracting Clang (this may take a while)..."
    rm -rf "$CLANG_DIR"
    mkdir -p "$CLANG_DIR"
    tar -xzf "${TMP_CLANG}/clang.tar.gz" -C "$CLANG_DIR" \
        || die "Failed to extract Clang"
    rm -rf "$TMP_CLANG"
    TMP_CLANG=""
    success "Clang installed to ${CLANG_DIR}"
fi

# Post-install sanity check — verify critical Clang binaries are functional
"${CLANG_DIR}/bin/clang" --version >/dev/null 2>&1 \
    || die "clang binary not functional at ${CLANG_DIR}/bin/clang"
"${CLANG_DIR}/bin/llvm-strip" --version >/dev/null 2>&1 \
    || die "llvm-strip not functional at ${CLANG_DIR}/bin/llvm-strip"
"${CLANG_DIR}/bin/ld.lld" --version >/dev/null 2>&1 \
    || die "ld.lld not functional at ${CLANG_DIR}/bin/ld.lld"
success "Clang toolchain verified"

# ─── Step 3: Magiskboot ───────────────────────────────────────────────────────
if [[ -x "$MAGISKBOOT_BIN" ]]; then
    success "magiskboot already present at ${MAGISKBOOT_BIN}, skipping"
else
    info "Downloading Magisk APK to extract magiskboot..."
    TMP_MAGISK="$(mktemp -d)"
    curl -L --progress-meter "$MAGISK_APK_URL" -o "${TMP_MAGISK}/Magisk.apk" \
        || die "Failed to download Magisk APK"
    info "Extracting Magisk APK..."
    unzip -q "${TMP_MAGISK}/Magisk.apk" -d "${TMP_MAGISK}/extracted" \
        || die "Failed to unzip Magisk APK"

    # Map host arch to the APK lib folder name
    HOST_ARCH="$(uname -m)"
    case "$HOST_ARCH" in
        x86_64)  APK_ARCH="x86_64"    ;;
        aarch64) APK_ARCH="arm64-v8a" ;;
        armv7l)  APK_ARCH="armeabi-v7a" ;;
        i686)    APK_ARCH="x86"       ;;
        *) die "Unsupported host architecture: ${HOST_ARCH}" ;;
    esac

    MAGISKBOOT_SO="${TMP_MAGISK}/extracted/lib/${APK_ARCH}/libmagiskboot.so"
    [[ -f "$MAGISKBOOT_SO" ]] || die "libmagiskboot.so not found at ${MAGISKBOOT_SO}"

    mkdir -p "$(dirname "$MAGISKBOOT_BIN")"
    cp "$MAGISKBOOT_SO" "$MAGISKBOOT_BIN"
    chmod +x "$MAGISKBOOT_BIN"
    rm -rf "$TMP_MAGISK"
    TMP_MAGISK=""
    success "magiskboot installed to ${MAGISKBOOT_BIN}"
fi

# ─── Step 4: Export PATH ──────────────────────────────────────────────────────
export PATH="${CLANG_DIR}/bin:$(dirname "$MAGISKBOOT_BIN"):$PATH"
info "PATH updated: Clang and magiskboot directories prepended"

# ─── Step 5: Clean previous build ────────────────────────────────────────────
if [[ "$CLEAN_BUILD" == "true" ]]; then
    info "Wiping out/ and release/ from previous build..."
    rm -rf "${OUT_DIR}"
    rm -rf "${RELEASE_DIR}"
    success "Wiped out/ and release/ successfully!"
fi

# Ensure this folder always exists regardless of whether we cleaned or not
mkdir -p "${RELEASE_DIR}"
info "Release folder prepared"

# ─── Step 6: Defconfig ───────────────────────────────────────────────────────
info "Generating defconfig..."
make -C "${KERNEL_ROOT}" O="${OUT_DIR}" CC=clang CROSS_COMPILE=aarch64-linux-gnu- LLVM=1 LLVM_IAS=1 ARCH=arm64 vendor/a52sxq_kor_single_defconfig \
    || die "defconfig failed"
success "Defconfig generated"

if [[ $DEFCONFIG_DIRTY == "true" ]]; then
    info "Regenerating defconfig..."
    if [[ $ROM_TYPE == "AOSP" ]]; then
        $CONFIG_SCRIPT --file "${OUT_DIR}/.config" --enable GHOST_AOSP
    fi
    make -C "${KERNEL_ROOT}" O="${OUT_DIR}" CC=clang CROSS_COMPILE=aarch64-linux-gnu- LLVM=1 LLVM_IAS=1 ARCH=arm64 olddefconfig \
        || die "olddefconfig failed"
    success "Defconfig regenerated"
fi

# ─── Step 7: Kernel build ────────────────────────────────────────────────────
info "Installing headers serially"
make -j"${THREAD_COUNT}" \
    -C "${KERNEL_ROOT}" \
    O="${OUT_DIR}" \
    ARCH=arm64 \
    CC=clang \
    LLVM=1 \
    LLVM_IAS=1 \
    CROSS_COMPILE=aarch64-linux-gnu- \
    KBUILD_BUILD_USER="${KBUILD_BUILD_USER}" \
    KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST}" \
    CONFIG_SECTION_MISMATCH_WARN_ONLY=y \
    headers \
    || die "Failed to install headers"
success "Headers installed"

info "Building kernel with ${THREAD_COUNT} jobs..."
make -j"${THREAD_COUNT}" \
    -C "${KERNEL_ROOT}" \
    O="${OUT_DIR}" \
    ARCH=arm64 \
    CC=clang \
    LLVM=1 \
    LLVM_IAS=1 \
    CROSS_COMPILE=aarch64-linux-gnu- \
    KBUILD_BUILD_USER="${KBUILD_BUILD_USER}" \
    KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST}" \
    CONFIG_SECTION_MISMATCH_WARN_ONLY=y \
    || die "Kernel build failed"
success "Kernel build complete"

info "Exporting ${ROM_TYPE} .config to release folder..."
cp "${OUT_DIR}/.config" $CONFIG_EXPORT || die "Failed to copy .config to release folder"
success "${ROM_TYPE} .config exported"

# ─── Step 8: Install and strip modules, generate module metadata ──────────────
info "Installing kernel modules..."
MODULES_STAGING="${OUT_DIR}/modules_staging"
rm -rf "${MODULES_STAGING}"
mkdir -p "${MODULES_STAGING}"

# modules_install harvests already-built .ko files into INSTALL_MOD_PATH/lib/modules/<kernel-version>/
# No recompilation happens here — no need for CC, LLVM, or -j flags
# STRIP is explicitly set to llvm-strip from our Clang toolchain
make \
    -C "${KERNEL_ROOT}" \
    O="${OUT_DIR}" \
    ARCH=arm64 \
    CROSS_COMPILE=aarch64-linux-gnu- \
    STRIP="${CLANG_DIR}/bin/llvm-strip --strip-debug" \
    INSTALL_MOD_PATH="${MODULES_STAGING}" \
    INSTALL_MOD_STRIP=1 \
    modules_install \
    || die "modules_install failed"

# strip the .ko files (again.. just in case)
find . -path "${MODULES_STAGING}" -name "*.ko" -exec "${CLANG_DIR}/bin/llvm-strip" --strip-unneeded {} \;

# Find the versioned subdir modules_install created — must be exactly one
mapfile -t MODULE_DIRS < <(
    find "${MODULES_STAGING}/lib/modules" -mindepth 1 -maxdepth 1 -type d
)
(( ${#MODULE_DIRS[@]} == 1 )) \
    || die "Expected exactly one module directory in ${MODULES_STAGING}/lib/modules, found ${#MODULE_DIRS[@]}"
MODULES_VERSIONED_DIR="${MODULE_DIRS[0]}"
KERNEL_VERSION="$(basename "$MODULES_VERSIONED_DIR")"
info "Kernel version: ${KERNEL_VERSION}"

# Collect flat list of .ko files for reference
MODULE_COUNT="$(find "${MODULES_VERSIONED_DIR}" -name "*.ko" | wc -l)"
(( MODULE_COUNT > 0 )) || die "No kernel modules found after modules_install — aborting"
info "Found ${MODULE_COUNT} kernel modules"

# Detect duplicate module filenames before flattening
DUPLICATES="$(find "${MODULES_VERSIONED_DIR}" -name '*.ko' -printf '%f\n' | sort | uniq -d)"

if [[ -n "$DUPLICATES" ]]; then
    echo "Duplicate module filenames:"
    echo "$DUPLICATES"
    die "Flattening would overwrite files"
fi

# Run depmod against the staging dir using the build's System.map for correct symbols
# This generates modules.dep, modules.alias, modules.softdep inside the versioned dir
SYSTEM_MAP="${OUT_DIR}/System.map"
[[ -f "$SYSTEM_MAP" ]] || die "System.map not found at ${SYSTEM_MAP}"
# Temporary flattened module tree
FLAT_MODULES_DIR="${OUT_DIR}/flat_modules"

rm -rf "${FLAT_MODULES_DIR}"
mkdir -p "${FLAT_MODULES_DIR}/lib/modules/${KERNEL_VERSION}"

# Copy every .ko into a flat directory
find "${MODULES_VERSIONED_DIR}" -name "*.ko" \
    -exec cp {} "${FLAT_MODULES_DIR}/lib/modules/${KERNEL_VERSION}/" \; \
    || die "Failed to flatten modules"

# Generate dependency metadata against the flat layout
depmod \
    -b "${FLAT_MODULES_DIR}" \
    -F "$SYSTEM_MAP" \
    "$KERNEL_VERSION" \
    || die "depmod failed"

# depmod writes into lib/modules/<version>/
FLAT_VERSIONED_DIR="${FLAT_MODULES_DIR}/lib/modules/${KERNEL_VERSION}"

[[ -d "$FLAT_VERSIONED_DIR" ]] \
    || die "depmod did not create ${FLAT_VERSIONED_DIR}"

for mod_file in "${FLAT_VERSIONED_DIR}"/modules.*; do
    [[ -f "$mod_file" ]] || continue

    sed -E -i \
        's@(^| )([^ /][^ ]*\.ko)@\1/lib/modules/\2@g' \
        "$mod_file"
done

# Generate modules.load from actual .ko files present (Android-specific, depmod doesn't make it)
find "${FLAT_VERSIONED_DIR}" -maxdepth 1 -name "*.ko" \
    -exec basename {} \; | sort \
    > "${FLAT_VERSIONED_DIR}/modules.load" \
    || die "Failed to generate modules.load"

success "Modules installed, stripped, and metadata generated: ${MODULE_COUNT} files"

# Verify kernel Image exists before starting repack stage
KERNEL_IMAGE="${OUT_DIR}/arch/arm64/boot/Image"
[[ -f "$KERNEL_IMAGE" ]] || die "Kernel Image missing after build — check build logs"

SUCCESSFUL_ZIPS=()

# ─── Master Loop: Pack One-UI then AOSP ──────────────────────────────────────
echo ""
info "=========================================================="
info " Starting packing phase for ${ROM_TYPE}..."
info "=========================================================="

if [[ "$ROM_TYPE" == "One-UI" ]]; then
    MAGISKBOOT_BOOT_DIR="${BASE_IMAGES_DIR}/oneui/boot"
    MAGISKBOOT_VENDOR_DIR="${BASE_IMAGES_DIR}/oneui/vendor_boot"
elif [[ "$ROM_TYPE" == "AOSP" ]]; then
    MAGISKBOOT_BOOT_DIR="${BASE_IMAGES_DIR}/aosp/boot"
    MAGISKBOOT_VENDOR_DIR="${BASE_IMAGES_DIR}/aosp/vendor_boot"
fi

ZIP_NAME="${AUTHOR}"
ZIP_NAME+="_${BUILD_DATE}"
ZIP_NAME+="_${ROM_TYPE}"
if [[ "$BRANCH" == "susfs" ]]; then
    ZIP_NAME+="_SUSFS"
fi
ZIP_NAME+="_${KSU_NAME}-${KSU_VERSION}"
ZIP_NAME+="_${DEVICE}"
ZIP_NAME+="_${SHA}"
ZIP_NAME+=".zip"

# ─── Step 9: boot.img ────────────────────────────────────────────────────────
find "${IMAGES_DIR}" -mindepth 1 -delete
info "Repacking boot.img..."
cd "${MAGISKBOOT_BOOT_DIR}" || die "Missing ${MAGISKBOOT_BOOT_DIR}"
rm -f kernel ramdisk.cpio new-boot.img
magiskboot unpack boot.img || die "magiskboot unpack boot.img failed"

cp "$KERNEL_IMAGE" kernel

magiskboot repack boot.img || die "magiskboot repack boot.img failed"
mkdir -p "${IMAGES_DIR}"
cp new-boot.img "${IMAGES_DIR}/boot.img" || die "new-boot.img not found after repack"
# Clean up unpacked artefacts left by magiskboot (kernel, ramdisk.cpio, new-boot.img)
rm -f kernel ramdisk.cpio new-boot.img
cd "${KERNEL_ROOT}"
success "boot.img repacked and placed in ${IMAGES_DIR}/"

# ─── Step 10: dtbo.img ───────────────────────────────────────────────────────
info "Copying dtbo.img..."
DTBO_SRC="${OUT_DIR}/arch/arm64/boot/dtbo.img"
[[ -f "$DTBO_SRC" ]] || die "dtbo.img not found at ${DTBO_SRC}"
cp "$DTBO_SRC" "${IMAGES_DIR}/dtbo.img"
success "dtbo.img placed in ${IMAGES_DIR}/"

# ─── Step 11: vendor_boot.img ────────────────────────────────────────────────
info "Repacking vendor_boot.img..."
cd "${MAGISKBOOT_VENDOR_DIR}" || die "Missing ${MAGISKBOOT_VENDOR_DIR}"
rm -f dtb header ramdisk.cpio new-boot.img
rm -rf ramdisk
set +e
magiskboot unpack -h vendor_boot.img
ret=$?
set -e

if [[ "$ret" -ne 0 && "$ret" -ne 3 ]]; then
    die "magiskboot unpack vendor_boot.img failed (exit code $ret)"
fi

# Replace dtb with yupik.dtb
YUPIK_DTB="${OUT_DIR}/arch/arm64/boot/dts/vendor/qcom/yupik.dtb"
[[ -f "$YUPIK_DTB" ]] || die "yupik.dtb not found at ${YUPIK_DTB}"
cp "$YUPIK_DTB" dtb

# Patch header: replace board name value, preserving the key and all other fields
[[ -f header ]] || die "vendor_boot header file not found after unpack"
sed -i 's/^name=.*/name=SRPUE26A001/' header

# Extract ramdisk
mkdir -p ramdisk
cd ramdisk || die "Failed to cd into ramdisk"
cpio -idmu < ../ramdisk.cpio || die "cpio extract failed"

# ── Surgical module replacement ───────────────────────────────────────────────
# Remove only what we own: stale .ko files, stale modules.* files, 5.4-gki contents
# Leave everything else untouched: first_stage_ramdisk/, lib/firmware/
rm -f lib/modules/*.ko
rm -f lib/modules/modules.alias \
        lib/modules/modules.dep \
        lib/modules/modules.load \
        lib/modules/modules.softdep
# Wipe contents of any *-gki dirs including dotfiles, preserving the directories themselves
if [ -d "lib/modules" ]; then
    find lib/modules -maxdepth 1 -type d -name '*-gki' -print0 |
        while IFS= read -r -d '' gki_dir; do
            find "${gki_dir:?}" -mindepth 1 -delete
        done
fi
# Copy fresh .ko files flat into lib/modules/
mkdir -p lib/modules
find "${MODULES_VERSIONED_DIR}" -name "*.ko" -exec cp -t lib/modules/ {} + \
    || die "Failed to copy .ko files into ramdisk"

# Copy generated modules.* files
cp "${FLAT_VERSIONED_DIR}/modules.dep"     lib/modules/ || die "Failed to copy modules.dep"
cp "${FLAT_VERSIONED_DIR}/modules.alias"   lib/modules/ || die "Failed to copy modules.alias"
cp "${FLAT_VERSIONED_DIR}/modules.softdep" lib/modules/ || die "Failed to copy modules.softdep"
cp "${FLAT_VERSIONED_DIR}/modules.load"    lib/modules/ || die "Failed to copy modules.load"

# Copy firmware file (static, but must be present for any vendor_boot.img)
FIRMWARE_SRC="${KERNEL_ROOT}/firmware/tsp_stm"
[[ -d "$FIRMWARE_SRC" ]] || die "Firmware source not found at ${FIRMWARE_SRC}"
mkdir -p lib/firmware/tsp_stm
cp "${FIRMWARE_SRC}"/fts5cu56a_a52sxq* lib/firmware/tsp_stm/ \
    || die "Failed to copy firmware files"

if [[ "$ROM_TYPE" == "One-UI" ]]; then
    echo "Applying fstab patch..."
    if patch --fuzz=0 first_stage_ramdisk/fstab.qcom "$FSTAB_PATCH"; then
        echo "fstab patch: success."
    else
        die "fstab patch: match error, file structure changed and patch needs an update."
    fi
fi

# Fix permissions
find . -type d -exec chmod 755 '{}' \;
find . -type f -exec chmod 644 '{}' \;

# Repack ramdisk cpio
find . -mindepth 1 -print0 \
    | cpio --null -o -H newc --owner root:root > ../ramdisk.cpio \
    || die "cpio repack failed"

cd ..
rm -rf ramdisk/

magiskboot repack vendor_boot.img || die "magiskboot repack vendor_boot.img failed"
cp new-boot.img "${IMAGES_DIR}/vendor_boot.img" || die "new-boot.img not found after vendor_boot repack"
# Clean up unpacked artefacts left by magiskboot (dtb, header, ramdisk.cpio, new-boot.img)
rm -f dtb header ramdisk.cpio new-boot.img
cd "${KERNEL_ROOT}"
success "vendor_boot.img repacked and placed in ${IMAGES_DIR}/"

# ─── Step 12: Patch update-binary ────────────────────────────────────────────
info "Patching update-binary (ROM, Root, Build date)..."
[[ -f "$UPDATE_BINARY" ]] || die "update-binary not found at ${UPDATE_BINARY}"

# Escape strings for sed
ROM_ESC="$(printf '%s\n' "$ROM_TYPE" | sed 's/[\/&]/\\&/g')"
ROOT_ESC="$(printf '%s\n' "$ROOT_DISPLAY" | sed 's/[\/&]/\\&/g')"
DATE_ESC="$(printf '%s\n' "$BUILD_DATE" | sed 's/[\/&]/\\&/g')"

sed -i \
    -e "s|^ui_print \"ROM:.*\";$|ui_print \"ROM:        ${ROM_ESC}\";|" \
    -e "s|^ui_print \"Root:.*\";$|ui_print \"Root:       ${ROOT_ESC}\";|" \
    -e "s|^ui_print \"Build date:.*\";$|ui_print \"Build date: ${DATE_ESC}\";|" \
    "$UPDATE_BINARY" || die "sed patch of update-binary failed"

# Verify the patches actually landed
grep -Fq "ROM:        ${ROM_TYPE}"     "$UPDATE_BINARY" || die "update-binary ROM patch did not apply"
grep -Fq "Root:       ${ROOT_DISPLAY}" "$UPDATE_BINARY" || die "update-binary Root patch did not apply"
grep -Fq "Build date: ${BUILD_DATE}"   "$UPDATE_BINARY" || die "update-binary Build date patch did not apply"
success "update-binary patched and verified"

# ─── Step 13: Make flashable zip ─────────────────────────────────────────────
info "Creating flashable zip: ${ZIP_NAME}..."
[[ ! -f "${RELEASE_DIR}/${ZIP_NAME}" ]] || warn "Overwriting existing zip: ${ZIP_NAME}"
cd "${TEMPLATE_ZIP_DIR}" || die "Missing ${TEMPLATE_ZIP_DIR}"
zip -X -r -9 "${RELEASE_DIR}/${ZIP_NAME}" META-INF/ images/ \
    || die "zip creation failed"
cd "${KERNEL_ROOT}"
success "Flashable zip created: release/${ZIP_NAME}"

SUCCESSFUL_ZIPS+=("release/${ZIP_NAME}")

# ─── Done ────────────────────────────────────────────────────────────────────
echo ""
echo -e "${GREEN}${BOLD}══════════════════════════════════════════════${NC}"
echo -e "${GREEN}${BOLD}  Build complete!${NC}"
echo -e "  Author:     ${AUTHOR}"
echo -e "  Device:     ${DEVICE}"
echo -e "  Root:       ${ROOT_DISPLAY}"
echo -e "  Date:       ${BUILD_DATE}"
echo -e "  Outputs:"
for zip in "${SUCCESSFUL_ZIPS[@]}"; do
    echo -e "    - ${zip}"
done
    echo -e "    - release/.config"
echo -e "${GREEN}${BOLD}══════════════════════════════════════════════${NC}"

exit 0
