#!/bin/bash
# CachyOS style Kernel Build Script for Ubuntu Noble 24.04
# Properly handles modern Ubuntu's merged-usr filesystem structure
# Outputs split Arch (.pkg.tar.zst) and Debian (.deb) packages for image & headers
set -eo pipefail

# ======================== COLOR & UTILS ========================
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
print_info()    { echo -e "${BLUE}[INFO]${NC} $1"; }
print_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
print_warning() { echo -e "${YELLOW}[WARNING]${NC} $1"; }
print_error()   { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }
print_step()    { echo -e "\n${GREEN}==>${NC} ${YELLOW}$1${NC}"; }

# ======================== BUILD CONFIGURATION ========================
# All options can be overridden via environment variables: _var=value ./script.sh
_cachy_config=${_cachy_config:-yes}
_cpusched=${_cpusched:-bore}             # bore, bmq, cachyos, eevdf, rt, rt-bore
_makenconfig=${_makenconfig:-no}
_makexconfig=${_makexconfig:-no}
_localmodcfg=${_localmodcfg:-no}
_localmodcfg_path=${_localmodcfg_path:-"$HOME/.config/modprobed.db"}
_cc_harder=${_cc_harder:-yes}
# Default CPU governor: performance, powersave, or schedutil (upstream CachyOS default)
_default_gov=${_default_gov:-performance}
_tcp_bbr3=${_tcp_bbr3:-yes}
_HZ_ticks=${_HZ_ticks:-500}
_tickrate=${_tickrate:-full}
_preempt=${_preempt:-full}
_hugepage=${_hugepage:-always}
_processor_opt=${_processor_opt:-native}
_use_llvm_lto=${_use_llvm_lto:-full}     # none, thin, full, thin-dist
_use_lto_suffix=${_use_lto_suffix:-yes}
_use_gcc_suffix=${_use_gcc_suffix:-no}
_use_kcfi=${_use_kcfi:-no}
_build_zfs=${_build_zfs:-yes}
_build_debug=${_build_debug:-no}         # yes = build & package headers
_autofdo=${_autofdo:-no}
_autofdo_profile_name=${_autofdo_profile_name:-}
_propeller=${_propeller:-no}
_propeller_profiles=${_propeller_profiles:-no}
_build_r8125=${_build_r8125:-yes}
# r8125 source: "v7" (default, flap fix) or "oldtag" to pin to the
# last known-good version before the 9.018.00 regression
_r8125_src=${_r8125_src:-v7}
_build_nvidia=${_build_nvidia:-no}
_nv_ver=580.196.11
_cuda_setup=${_cuda_setup:-yes}          # ship nvcc PATH profile + toolkit dependency
_cuda_ver=${_cuda_ver:-12-9}             # 12.9 is the last toolkit targeting Pascal
# CUDA meta-package named by the NVIDIA deb (as Recommends or Depends, per
# _cuda_toolkit_dep). With _cuda_download=yes the script also downloads this
# meta-package and everything it depends on from NVIDIA's repo.
#   cuda-minimal-build-12-9 -> compiler, runtime, CCCL, profiler headers (~81 MiB)
#   cuda-toolkit-12-9       -> adds docs, Nsight and visual tools (~3.7 GiB)
# Change this together with _cuda_ver.
_cuda_meta=${_cuda_meta:-cuda-minimal-build-${_cuda_ver}}
_cuda_toolkit_dep=${_cuda_toolkit_dep:-recommends}  # none | recommends | depends
# yes = download NVIDIA's verified .debs into BUILD_DIR for manual installation.
# Nothing is installed automatically and no apt source is added.
_cuda_download=${_cuda_download:-no}
# NVIDIA publishes CUDA 12.x only for Ubuntu 24.04; main always uses ubuntu2404.
_cuda_repo_suite=${_cuda_repo_suite:-ubuntu2404}
_nv_pkg="NVIDIA-Linux-x86_64-${_nv_ver}"
_nv_open_pkg="NVIDIA-kernel-module-source-${_nv_ver}"
_build_nvidia_open=${_build_nvidia_open:-yes}
_build_nvidia_580xx=${_build_nvidia_580xx:-yes}

# Package targets...
_build_archpkg=${_build_archpkg:-yes}    # yes = build Arch .pkg.tar.zst + mkinitcpio preset
_build_deb=${_build_deb:-yes}            # yes = build Debian .deb

# EAC lockdown blockers
_eac=${_eac:-yes}

# Kernel version info
_major=7.3
_minor=9
_tagrel=1
pkgver=${_major}.${_minor}
_stable=${_major}.${_minor}
pkgrel=1
_srcver=${_major}.${_minor}-${_tagrel}
_srcname=cachyos-${_srcver}

# Checksums (Update per release)
_kernel_b2sum=${_kernel_b2sum:-dd6d5bf09ed0edafd56b8a4421aa9c431e3d169bb3701ad377240edc674ae49b3a92df396a3a2f4b791fbafb6391aeb62f488054285e7910d0c93e75531e214d}
_config_b2sum=${_config_b2sum:-e6fc382da6b317f14b0ffe1e22e120ea8c9efa03a95ee58360765629b7b81f89e98f04349134232215ae0ff8aa10c2200a7551a3c3aeb1e5d1fb1e4c5673f0e9}
# b2sum of misc/dkms-clang.patch from the CachyOS patch repo (LLVM LTO builds).
_dkms_clang_patch_b2sum=${_dkms_clang_patch_b2sum:-c992567bd7dd8553432be496ffa1c17e2f5ebe9c7edb51945cf977e1b742dd6517c210d8843bb82744ca704efd07f8027cd7dde41b50215ebd707a34aa81462e}

# GPG keys for signature verification
_validpgpkeys=(
    E18447AC260021D31F3FF6C4C8A2A4774B8B63C4  # Eric Naim <dnaim@cachyos.org>
    E8B9AA39F054E30E8290D492C3C4820857F654FE  # Peter Jung <admin@ptr1337.dev>
    FA8F4EED8E0A3C02E087A18E886DC30D41BCA90F  # Peter Jung <ptr1337@cachyos.org>
)
_eac_sbsign_key=${_eac_sbsign_key:-}
_eac_sbsign_cert=${_eac_sbsign_cert:-}

# Sign the kernel image for Secure Boot with sbsign.
# Both have to be set. With _eac enabled, the build stops without them, so that
# no unsigned EAC kernel gets packaged.
# _eac_sbsign_key is either a PEM key file or a PKCS#11 URI of a key on a
# hardware token. PKCS#11 keys load through the libp11 OpenSSL provider;
# PKCS11_MODULE_PATH selects the token's module (default: p11-kit-proxy).
_eac_sbsign_args=()
if [ -n "${_eac_sbsign_key}" ] && [ -n "${_eac_sbsign_cert}" ]; then
    [ -e "${_eac_sbsign_cert}" ] || print_error "Failed to find file ${_eac_sbsign_cert}"
    _eac_sbsign_cert="$(realpath "${_eac_sbsign_cert}")"
    if [[ "${_eac_sbsign_key}" = pkcs11:* ]]; then
        # OpenSSL 4 dropped ENGINEs, use the libp11 provider. Loading a
        # provider explicitly disables the implicit default one, so load both.
        _eac_sbsign_args=(--provider default --provider pkcs11prov)
    else
        [ -e "${_eac_sbsign_key}" ] || print_error "Failed to find file ${_eac_sbsign_key}"
        _eac_sbsign_key="$(realpath "${_eac_sbsign_key}")"
    fi
fi

# An unsigned kernel does not pass the Easy Anti-Cheat checks (upstream eac behavior).
if [ "$_eac" = "yes" ] && { [ -z "${_eac_sbsign_key}" ] || [ -z "${_eac_sbsign_cert}" ]; }; then
    print_error "_eac_sbsign_key and _eac_sbsign_cert have to be set, an unsigned kernel does not pass the Easy Anti-Cheat checks"
fi

# EAC lockdown (Easy Anti-Cheat)

_patchsource="https://raw.githubusercontent.com/cachyos/kernel-patches/master/${_major}"
BUILD_DIR="${PWD}/linux-cachyos-${_cpusched}-${_stable}-${pkgrel}-${_processor_opt}"
SRC_DIR="${BUILD_DIR}/src"
DOWNLOAD_DIR="${BUILD_DIR}/downloads"

# Prevent sourcing
SCRIPT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]:-${0}}")" && pwd -P)"
SCRIPT_PATH="${SCRIPT_DIR}/$(basename "${BASH_SOURCE[0]:-${0}}")"
SCRIPT_PATH="$(readlink -f "$SCRIPT_PATH" 2>/dev/null || realpath "$SCRIPT_PATH" 2>/dev/null || echo "$SCRIPT_PATH")"
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
    print_error "This script is being sourced. Please run it, don't source it:"
    echo "  bash ${SCRIPT_PATH}"
    return 1 2>/dev/null || exit 1
fi

# ======================== PRE-CHECKS & DEPS ========================
print_step "Step 1: Checking Ubuntu Noble System and usr-merge status"
if ! command -v lsb_release >/dev/null 2>&1 || ! lsb_release -cs 2>/dev/null | grep -q "noble"; then
    print_warning "This script is optimized for Ubuntu Noble 24.04. Current system: $(lsb_release -cs 2>/dev/null || echo 'Unknown')"
    read -p "Continue anyway? (y/N): " -n 1 -r
    echo
    [[ ! $REPLY =~ ^[Yy]$ ]] && exit 1
fi

print_info "Checking usr-merge status..."
USR_MERGED=false
if [ -L "/lib" ] && [ "$(readlink -f /lib)" = "/usr/lib" ]; then
    USR_MERGED=true
    print_success "System is using merged-usr layout (modern Ubuntu)"
else
    print_warning "System appears to NOT be using merged-usr layout"
    read -p "Continue anyway? (y/N): " -n 1 -r
    echo
    [[ ! $REPLY =~ ^[Yy]$ ]] && exit 1
fi

print_step "Step 2: Dependency Check"
REQUIRED_PACKAGES=(
    build-essential libncurses-dev libelf-dev libssl-dev flex bison
    cpio gettext python3 perl zstd wget curl git pkg-config kmod fakeroot dwarves bc
)
if [ "$_cpusched" != "rt" ] && [ "$_cpusched" != "rt-bore" ]; then
    REQUIRED_PACKAGES+=(rustc rust-src bindgen)
fi
if [[ "$_use_llvm_lto" == "thin" || "$_use_llvm_lto" == "full" || "$_use_llvm_lto" == "thin-dist" ]]; then
    REQUIRED_PACKAGES+=(clang-21 llvm-21 lld-21 libclang-21-dev)
fi
[[ "$_build_archpkg" == "yes" ]] && REQUIRED_PACKAGES+=(libarchive-tools)
[[ "$_build_deb" == "yes" ]] && REQUIRED_PACKAGES+=(dpkg-dev)

MISSING_PACKAGES=()
for pkg in "${REQUIRED_PACKAGES[@]}"; do
    dpkg -l "$pkg" 2>/dev/null | grep -q "^ii" || MISSING_PACKAGES+=("$pkg")
done

if [ ${#MISSING_PACKAGES[@]} -gt 0 ]; then
    print_warning "Missing packages detected!"
    print_info "Please run: sudo apt update && sudo apt install -y ${MISSING_PACKAGES[*]}"
    read -p "Continue without installing? (y/N): " -n 1 -r
    echo
    [[ ! $REPLY =~ ^[Yy]$ ]] && exit 1
fi

# CUDA 12.9 is the last toolkit for Pascal, and NVIDIA publishes 12.x only for
# Ubuntu 24.04. With _cuda_download=yes, fetch the exact .debs from NVIDIA's
# ubuntu2404 repo and verify the index signature and each file's SHA256. Nothing is
# installed and no apt source is added: the verified .debs stay in
# ${DOWNLOAD_DIR}/cuda-<ver> and the install command is printed. Their
# dependencies resolve from Noble's own repositories.
fetch_cuda_packages() {
    if [ "$_build_nvidia" != "yes" ] || [ "$_cuda_setup" != "yes" ] || [ "$_cuda_download" != "yes" ]; then
        return 0
    fi
    local pkg="$_cuda_meta"
    local ver="${_cuda_ver/-/.}"
    local cdir="${DOWNLOAD_DIR}/cuda-${ver}"
    [ -f "${cdir}/.complete" ] && return 0
    if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed'; then
        return 0
    fi
    if [ -x "/usr/local/cuda-${ver}/bin/nvcc" ]; then
        return 0
    fi
    command -v python3 >/dev/null 2>&1 || print_error "python3 is required to resolve the CUDA package set"
    local repo="https://developer.download.nvidia.com/compute/cuda/repos/${_cuda_repo_suite}/x86_64"
    mkdir -p "$cdir"
    print_info "Fetching NVIDIA's CUDA ${ver} repo index..."
    wget -q -O "${cdir}/Packages.gz" "${repo}/Packages.gz" || print_error "Could not fetch ${repo}/Packages.gz"
    wget -q -O "${cdir}/InRelease" "${repo}/InRelease" || print_error "Could not fetch ${repo}/InRelease"
    gzip -dc "${cdir}/Packages.gz" > "${cdir}/Packages"
    # Verify the index with the keyring shipped by this repo. The keyring package
    # name carries its version, so take the current filename from the index.
    local kdir="${cdir}/keyring"
    mkdir -p "$kdir"
    local kfile
    kfile="$(awk -v RS='' '$1=="Package:" && $2=="cuda-keyring" {for(i=1;i<=NF;i++) if($i=="Filename:") print $(i+1)}' "${cdir}/Packages" | tail -n 1)"
    [ -n "$kfile" ] || print_error "cuda-keyring not found in NVIDIA's index"
    wget -q -O "${kdir}/cuda-keyring.deb" "${repo}/${kfile#./}" || print_error "Could not fetch ${kfile}"
    dpkg-deb -x "${kdir}/cuda-keyring.deb" "${kdir}/root" || print_error "Could not extract cuda-keyring"
    local keyring="${kdir}/root/usr/share/keyrings/cuda-archive-keyring.gpg"
    if command -v gpgv >/dev/null 2>&1; then
        gpgv --keyring "$keyring" "${cdir}/InRelease" >/dev/null 2>&1 || print_error "CUDA repo InRelease signature verification failed"
    else
        print_warning "gpgv is unavailable; CUDA repo signature not verified"
    fi
    python3 -I - "${cdir}/Packages" "$pkg" > "${cdir}/filelist.txt" <<'PY'
import re, sys
path, root = sys.argv[1], sys.argv[2]
pkgs = {}
for para in open(path, encoding="utf-8", errors="replace").read().split("\n\n"):
    f = {}
    for line in para.splitlines():
        if not line or line[0] in " \t" or ":" not in line:
            continue
        k, v = line.split(":", 1)
        f[k.strip()] = v.strip()
    if f.get("Package"):
        pkgs.setdefault(f["Package"], []).append(f)
def dep_name(clause):
    c = clause.split("|")[0].split(":")[0].strip()
    m = re.match(r"([A-Za-z0-9.+_-]+)", c)
    return m.group(1) if m else None
seen, stack = set(), [root]
while stack:
    name = stack.pop()
    if name in seen or name not in pkgs:
        continue
    seen.add(name)
    st = pkgs[name][-1]
    fn = st.get("Filename", "").lstrip("./")
    print(fn, st.get("SHA256", ""))
    for clause in st.get("Depends", "").split(","):
        d = dep_name(clause)
        if d in pkgs:
            stack.append(d)
PY
    [ -s "${cdir}/filelist.txt" ] || print_error "Could not resolve ${pkg} from NVIDIA's index"
    print_info "Downloading $(wc -l < "${cdir}/filelist.txt") CUDA packages..."
    local fname sha out
    while read -r fname sha; do
        [ -n "$fname" ] || continue
        out="${cdir}/$(basename "$fname")"
        if [ ! -f "$out" ]; then
            wget -q -O "$out" "${repo}/${fname}" || print_error "Failed to download ${fname}"
        fi
        if [ -n "$sha" ]; then
            if ! printf '%s  %s\n' "$sha" "$out" | sha256sum -c --quiet -; then
                rm -f "$out"
                print_error "SHA256 mismatch for ${fname}"
            fi
        fi
    done < "${cdir}/filelist.txt"
    touch "${cdir}/.complete"
    print_success "CUDA ${ver} packages verified in ${cdir}"
    print_info "Install all build packages with: sudo ${BUILD_DIR}/install-debs.sh (generated at the end of the build)"
}

fetch_cuda_packages

# Robust fakeroot restart
if [[ $EUID -ne 0 && -z "$FAKEROOTKEY" ]]; then
    print_warning "Script not running under fakeroot."
    if command -v fakeroot >/dev/null 2>&1; then
        if [ ! -x "$SCRIPT_PATH" ]; then
            print_info "Fixing execute permission and restarting under fakeroot..."
            chmod +x "$SCRIPT_PATH"
        fi
        exec fakeroot bash "$SCRIPT_PATH"
    else
        print_error "fakeroot is not installed!"
        exit 1
    fi
fi

# ======================== PREPARE & DOWNLOAD ========================
print_step "Step 3: Creating Build Directory Structure"
mkdir -p "${SRC_DIR}" "${DOWNLOAD_DIR}"
cd "${BUILD_DIR}"

print_step "Step 4: Downloading Kernel Sources and Patches"
# Import GPG keys
print_info "Importing CachyOS kernel signing keys..."
for key in "${_validpgpkeys[@]}"; do
    gpg --batch --keyserver keyserver.ubuntu.com --recv-keys "$key" 2>/dev/null || \
    gpg --batch --keyserver hkps://keyserver.ubuntu.com --recv-keys "$key" 2>/dev/null || true
done

if [ ! -f "${DOWNLOAD_DIR}/${_srcname}.tar.gz" ]; then
    print_info "Downloading kernel..."
    wget -P "${DOWNLOAD_DIR}" "https://github.com/CachyOS/linux/releases/download/${_srcname}/${_srcname}.tar.gz"
fi
[[ "$(b2sum "${DOWNLOAD_DIR}/${_srcname}.tar.gz" | cut -d' ' -f1)" == "$_kernel_b2sum" ]] || print_error "Kernel b2sum mismatch"

# Download and verify kernel signature
if [ ! -f "${DOWNLOAD_DIR}/${_srcname}.tar.gz.asc" ]; then
    print_info "Downloading kernel signature..."
    wget -P "${DOWNLOAD_DIR}" "https://github.com/CachyOS/linux/releases/download/${_srcname}/${_srcname}.tar.gz.asc"
fi
print_info "Verifying kernel signature..."
gpg --batch --verify "${DOWNLOAD_DIR}/${_srcname}.tar.gz.asc" "${DOWNLOAD_DIR}/${_srcname}.tar.gz" || print_error "Kernel signature verification failed!"

if [ ! -f "${DOWNLOAD_DIR}/config" ]; then
    wget -O "${DOWNLOAD_DIR}/config" "https://raw.githubusercontent.com/CachyOS/linux-cachyos/d16eb41f38a434414c4c8e9bfdc5a1c3d7c81ed5/linux-cachyos/config"
fi
[[ "$(b2sum "${DOWNLOAD_DIR}/config" | cut -d' ' -f1)" == "$_config_b2sum" ]] || print_error "Config b2sum mismatch"

case "$_cpusched" in
    cachyos|bore|rt-bore)
        [ ! -f "${DOWNLOAD_DIR}/0001-bore-cachy.patch" ] && wget -P "${DOWNLOAD_DIR}" "${_patchsource}/sched/0001-bore-cachy.patch" ;;
    bmq)
        [ ! -f "${DOWNLOAD_DIR}/0001-prjc-cachy.patch" ] && wget -P "${DOWNLOAD_DIR}" "${_patchsource}/sched/0001-prjc-cachy.patch" ;;
esac
[[ "$_cpusched" == "rt" || "$_cpusched" == "rt-bore" ]] && wget -q -N -P "${DOWNLOAD_DIR}" "${_patchsource}/misc/0001-rt-i915.patch"
[[ "$_use_llvm_lto" != "none" ]] && [ ! -f "${DOWNLOAD_DIR}/dkms-clang.patch" ] && wget -P "${DOWNLOAD_DIR}" "${_patchsource}/misc/dkms-clang.patch"
if [[ "$_use_llvm_lto" != "none" ]]; then
    [[ "$(b2sum "${DOWNLOAD_DIR}/dkms-clang.patch" | cut -d' ' -f1)" == "$_dkms_clang_patch_b2sum" ]] || print_error "dkms-clang.patch b2sum mismatch"
fi
[ "$_build_zfs" = "yes" ] && [ ! -d "${SRC_DIR}/zfs" ] && git clone --depth=1 https://github.com/cachyos/zfs.git "${SRC_DIR}/zfs" && git -C "${SRC_DIR}/zfs" fetch origin ee9e4c47d2e1693b5c74ddceda8b528be3870b73 --depth=1 && git -C "${SRC_DIR}/zfs" checkout ee9e4c47d2e1693b5c74ddceda8b528be3870b73
if [ "$_build_r8125" = "yes" ] && [ ! -d "${SRC_DIR}/r8125" ]; then
    if [ "$_r8125_src" = "oldtag" ]; then
        # Pin to 9.017.01 — last known-good before 9.018.00 link-flap regression
        git clone --depth=1 https://github.com/Autisticestradioluser/r8125.git "${SRC_DIR}/r8125"
        git -C "${SRC_DIR}/r8125" fetch origin 68eb2645137288688583bbf3c111ec772b7d7327 --depth=1
        git -C "${SRC_DIR}/r8125" checkout 68eb2645137288688583bbf3c111ec772b7d7327
    else
        git clone --branch=rtl8125bp-fix-v7-aldps-eee-rpm --depth=1 https://github.com/Autisticestradioluser/r8125.git "${SRC_DIR}/r8125"
    fi
fi

# Apply RTLtool removal patch (required for EAC lockdown compatibility)
if [ "$_build_r8125" = "yes" ]; then
    print_info "Applying RtlTool patch (Remove-rtltool):"
    [ ! -f "${DOWNLOAD_DIR}/0001-Remove-rtltool.patch" ] && wget -P "${DOWNLOAD_DIR}" "${_patchsource}/misc/r8125/0001-Remove-rtltool.patch"
    patch -Np1 -d "${SRC_DIR}/r8125" < "${DOWNLOAD_DIR}/0001-Remove-rtltool.patch" || true
fi

if [ "$_build_nvidia" = "yes" ]; then
    [ ! -f "${DOWNLOAD_DIR}/${_nv_pkg}.run" ] && wget -P "${DOWNLOAD_DIR}" "https://download.nvidia.com/XFree86/Linux-x86_64/${_nv_ver}/${_nv_pkg}.run"
    [ ! -f "${DOWNLOAD_DIR}/${_nv_pkg}.run.sha256sum" ] && wget -P "${DOWNLOAD_DIR}" "https://download.nvidia.com/XFree86/Linux-x86_64/${_nv_ver}/${_nv_pkg}.run.sha256sum"
    [ ! -f "${DOWNLOAD_DIR}/0001-nvidia-kms.patch" ] && wget -P "${DOWNLOAD_DIR}" "https://raw.githubusercontent.com/Autisticestradioluser/Build-CachyOS-Kernel-On-Ubuntu/main/patches/nvidia/0001-nvidia-kms.patch"
fi

# ======================== EXTRACT & CONFIGURE ========================
print_step "Step 5: Extracting and Preparing Sources"
cd "${SRC_DIR}"
tar -xf "${DOWNLOAD_DIR}/${_srcname}.tar.gz"
cd "${_srcname}"

echo "-$pkgrel" > localversion.10-pkgrel
echo "-cachyos-${_cpusched}" > localversion.20-pkgname

# Extract NVIDIA proprietary driver source
if [ "$_build_nvidia" = "yes" ]; then
    print_info "Extracting NVIDIA driver source..."
    cd "${DOWNLOAD_DIR}"
    sh "${_nv_pkg}.run" --extract-only
    cd "${SRC_DIR}/${_srcname}"

    # Verify NVIDIA driver sha256sum against NVIDIA's official checksum file
    print_info "Verifying NVIDIA driver sha256sum..."
    _nv_hashed=$(sha256sum "${DOWNLOAD_DIR}/${_nv_pkg}.run" | cut -d' ' -f1)
    _nv_expected=$(awk '{print $1}' "${DOWNLOAD_DIR}/${_nv_pkg}.run.sha256sum")
    [[ "${_nv_hashed}" == "${_nv_expected}" ]] || print_error "NVIDIA sha256sum mismatch"
fi

print_step "Step 6: Applying Patches"
[[ "$_use_llvm_lto" != "none" ]] && patch -Np1 < "${DOWNLOAD_DIR}/dkms-clang.patch"
case "$_cpusched" in
    cachyos|bore|rt-bore) patch -Np1 < "${DOWNLOAD_DIR}/0001-bore-cachy.patch" ;;
    bmq) patch -Np1 < "${DOWNLOAD_DIR}/0001-prjc-cachy.patch" ;;
esac
[[ "$_cpusched" == "rt" || "$_cpusched" == "rt-bore" ]] && patch -Np1 < "${DOWNLOAD_DIR}/0001-rt-i915.patch"

# Apply NVIDIA KMS patch (fetched from repo raw GitHub URL)
if [ "$_build_nvidia" = "yes" ] && [ -f "${DOWNLOAD_DIR}/0001-nvidia-kms.patch" ]; then
    print_info "Applying NVIDIA KMS patch..."
    patch -Np1 -i "${DOWNLOAD_DIR}/0001-nvidia-kms.patch" -d "${DOWNLOAD_DIR}/${_nv_pkg}/kernel"
fi

print_step "Step 7: Configuring Kernel"
cp "${DOWNLOAD_DIR}/config" .config
BUILD_FLAGS=()
[[ "$_use_llvm_lto" != "none" ]] && BUILD_FLAGS=(CC=clang-21 LD=ld.lld-21 LLVM=-21 LLVM_IAS=1)

[ -n "$_processor_opt" ] && MARCH="${_processor_opt^^}" && case "$MARCH" in
    GENERIC_V[1-4]) scripts/config -e GENERIC_CPU -d MZEN4 -d X86_NATIVE_CPU --set-val X86_64_VERSION "${MARCH//GENERIC_V}" ;;
    ZEN4) scripts/config -d GENERIC_CPU -e MZEN4 -d X86_NATIVE_CPU ;;
    NATIVE) scripts/config -d GENERIC_CPU -d MZEN4 -e X86_NATIVE_CPU ;;
esac

[ "$_cachy_config" = "yes" ] && scripts/config -e CACHY

case "$_cpusched" in
    cachyos|bore) scripts/config -e SCHED_BORE ;;
    bmq) scripts/config -e SCHED_ALT -e SCHED_BMQ ;;
    rt) scripts/config -e PREEMPT_RT ;;
    rt-bore) scripts/config -e SCHED_BORE -e PREEMPT_RT ;;
esac

[ "$_use_kcfi" = "yes" ] && scripts/config -e CFI

case "$_use_llvm_lto" in
    thin) scripts/config -e LTO_CLANG_THIN ;; thin-dist) scripts/config -e LTO_CLANG_THIN_DIST ;;
    full) scripts/config -e LTO_CLANG_FULL ;; none) scripts/config -e LTO_NONE ;;
esac

scripts/config -d HZ_300 -e "HZ_${_HZ_ticks}" --set-val HZ "${_HZ_ticks}"
# Backward compat: _per_gov=yes → performance, _per_gov=no → schedutil
if [ -n "${_per_gov:-}" ]; then
    if [ "$_per_gov" = "yes" ]; then _default_gov=performance; else _default_gov=schedutil; fi
fi

case "$_default_gov" in
    performance)
        print_info "Setting performance governor as default..."
        scripts/config -d CPU_FREQ_DEFAULT_GOV_SCHEDUTIL -e CPU_FREQ_DEFAULT_GOV_PERFORMANCE
        ;;
    powersave)
        print_info "Setting powersave governor as default..."
        scripts/config -d CPU_FREQ_DEFAULT_GOV_SCHEDUTIL -d CPU_FREQ_DEFAULT_GOV_PERFORMANCE -e CPU_FREQ_DEFAULT_GOV_POWERSAVE
        ;;
    schedutil)
        print_info "Using schedutil governor as default (upstream CachyOS default)..."
        scripts/config -d CPU_FREQ_DEFAULT_GOV_PERFORMANCE -d CPU_FREQ_DEFAULT_GOV_POWERSAVE -e CPU_FREQ_DEFAULT_GOV_SCHEDUTIL
        ;;
    *)
        print_error "Invalid _default_gov: '$_default_gov'. Use: performance, powersave, or schedutil"
        ;;
esac

case "$_tickrate" in
    periodic) scripts/config -d NO_HZ_IDLE -d NO_HZ_FULL -d NO_HZ -d NO_HZ_COMMON -e HZ_PERIODIC ;;
    idle) scripts/config -d HZ_PERIODIC -d NO_HZ_FULL -e NO_HZ_IDLE -e NO_HZ -e NO_HZ_COMMON ;;
    full) scripts/config -d HZ_PERIODIC -d NO_HZ_IDLE -d CONTEXT_TRACKING_FORCE -e NO_HZ_FULL_NODEF -e NO_HZ_FULL -e NO_HZ -e NO_HZ_COMMON -e CONTEXT_TRACKING ;;
esac

[[ "$_cpusched" != "rt" && "$_cpusched" != "rt-bore" ]] && case "$_preempt" in
    full) scripts/config -e PREEMPT_DYNAMIC -e PREEMPT -d PREEMPT_VOLUNTARY -d PREEMPT_LAZY -d PREEMPT_NONE ;;
    lazy) scripts/config -e PREEMPT_DYNAMIC -d PREEMPT -d PREEMPT_VOLUNTARY -e PREEMPT_LAZY -d PREEMPT_NONE ;;
    voluntary) scripts/config -d PREEMPT_DYNAMIC -d PREEMPT -e PREEMPT_VOLUNTARY -d PREEMPT_LAZY -d PREEMPT_NONE ;;
    none) scripts/config -d PREEMPT_DYNAMIC -d PREEMPT -d PREEMPT_VOLUNTARY -d PREEMPT_LAZY -e PREEMPT_NONE ;;
esac

[ "$_cc_harder" = "yes" ] && scripts/config -d CC_OPTIMIZE_FOR_PERFORMANCE -e CC_OPTIMIZE_FOR_PERFORMANCE_O3
[ "$_tcp_bbr3" = "yes" ] && scripts/config -m TCP_CONG_CUBIC -d DEFAULT_CUBIC -e TCP_CONG_BBR -e DEFAULT_BBR --set-str DEFAULT_TCP_CONG bbr -m NET_SCH_FQ_CODEL -e NET_SCH_FQ -d CONFIG_DEFAULT_FQ_CODEL -e CONFIG_DEFAULT_FQ

case "$_hugepage" in
    always) scripts/config -d TRANSPARENT_HUGEPAGE_MADVISE -e TRANSPARENT_HUGEPAGE_ALWAYS ;;
    madvise) scripts/config -d TRANSPARENT_HUGEPAGE_ALWAYS -e TRANSPARENT_HUGEPAGE_MADVISE ;;
esac

scripts/config -e USER_NS

# EAC lockdown (Easy Anti-Cheat)
if [ "$_eac" = "yes" ]; then
    scripts/config -e SECURITY_LOCKDOWN_LSM
    scripts/config -e SECURITY_LOCKDOWN_LSM_EARLY
    scripts/config -e BPF_LSM
    scripts/config -e LOCK_DOWN_KERNEL_FORCE_INTEGRITY
    scripts/config -e MODULE_SIG
    scripts/config -e MODULE_SIG_ALL
    scripts/config -e MODULE_SIG_FORCE
    scripts/config -d INTEGRITY_MACHINE_KEYRING
    scripts/config -e SECONDARY_TRUSTED_KEYRING_SIGNED_BY_BUILTIN
    scripts/config -d HIBERNATION
    scripts/config -e INTEL_IOMMU_DEFAULT_ON
    scripts/config -d IOMMU_DEFAULT_PASSTHROUGH
    scripts/config -d PCI_ACS_OVERRIDE
fi

[ "$_use_current" = "yes" ] && [ -f /proc/config.gz ] && zcat /proc/config.gz > .config
[ "$_localmodcfg" = "yes" ] && [ -e "$_localmodcfg_path" ] && make "${BUILD_FLAGS[@]}" LSMOD="${_localmodcfg_path}" localmodconfig

make "${BUILD_FLAGS[@]}" olddefconfig

# Post-olddefconfig EAC verification: CONFIG_LSM must contain bpf
if [ "$_eac" = "yes" ]; then
    if ! grep -q 'CONFIG_LSM.*bpf' .config; then
        print_error "EAC requires CONFIG_LSM to contain bpf — config verification failed."
    fi
fi

make -s kernelrelease > version
KERNEL_VERSION=$(cat version)
print_success "Prepared kernel version: ${KERNEL_VERSION}"

[ "$_makenconfig" = "yes" ] && make "${BUILD_FLAGS[@]}" nconfig
[ "$_makexconfig" = "yes" ] && make "${BUILD_FLAGS[@]}" xconfig

cp .config "${BUILD_DIR}/config-${KERNEL_VERSION}"

# ======================== BUILD ========================
print_step "Step 8: Building Kernel"
cd "${SRC_DIR}/${_srcname}"
make "${BUILD_FLAGS[@]}" -j"$(nproc)" all
make -C tools/bpf/bpftool vmlinux.h feature-clang-bpf-co-re=1

[ "$_build_zfs" = "yes" ] && {
    cd "${SRC_DIR}/zfs"
    CONFIGURE_FLAGS=()
    [[ "$_use_llvm_lto" != "none" ]] && CONFIGURE_FLAGS+=("KERNEL_LLVM=1")
    ./autogen.sh && sed -i "s|\$(uname -r)|${KERNEL_VERSION}|g" configure
    ./configure "${CONFIGURE_FLAGS[@]}" --prefix=/usr --sysconfdir=/etc --sbindir=/usr/bin --libdir=/usr/lib --datadir=/usr/share --includedir=/usr/include --with-udevdir=/lib/udev --libexecdir=/usr/lib/zfs --with-config=kernel --with-linux="${SRC_DIR}/${_srcname}"
    make "${BUILD_FLAGS[@]}"
    cd "${SRC_DIR}/${_srcname}"
}

[ "$_build_r8125" = "yes" ] && {
    cd "${SRC_DIR}/r8125"
    make "${BUILD_FLAGS[@]}" KERNELDIR="${SRC_DIR}/${_srcname}" modules
    cd "${SRC_DIR}/${_srcname}"
}

if [ "$_build_nvidia" = "yes" ]; then
    print_info "Building NVIDIA proprietary kernel modules..."
    cd "${DOWNLOAD_DIR}/${_nv_pkg}/kernel"
    MODULE_FLAGS=(
        KERNEL_UNAME="${KERNEL_VERSION}"
        IGNORE_PREEMPT_RT_PRESENCE=1
        SYSSRC="${SRC_DIR}/${_srcname}"
        SYSOUT="${SRC_DIR}/${_srcname}"
    )
    MODULE_FLAGS+=(NV_EXCLUDE_BUILD_MODULES='__EXCLUDE_MODULES')
    make "${BUILD_FLAGS[@]}" "${MODULE_FLAGS[@]}" -j"$(nproc)" modules
    cd "${SRC_DIR}/${_srcname}"
fi

# ======================== STAGING ========================
print_step "Step 9: Preparing Installation Archive - USR-MERGE AWARE VERSION"
INSTALL_DIR="${BUILD_DIR}/install"
rm -rf "${INSTALL_DIR}"
mkdir -p "${INSTALL_DIR}/boot"

if [ "$USR_MERGED" = true ]; then
    MODULES_BASE_DIR="${INSTALL_DIR}/usr/lib/modules"
else
    MODULES_BASE_DIR="${INSTALL_DIR}/lib/modules"
fi
mkdir -p "${MODULES_BASE_DIR}/${KERNEL_VERSION}"

cd "${SRC_DIR}/${_srcname}"
install -Dm644 "$(make -s image_name)" "${INSTALL_DIR}/boot/vmlinuz-${KERNEL_VERSION}"
if [ -n "${_eac_sbsign_key}" ] && [ -n "${_eac_sbsign_cert}" ]; then
    print_info "Signing boot image with sbsign..."
    command -v sbsign >/dev/null 2>&1 || print_error "sbsign is required for EAC Secure Boot signing (install sbsigntools)"
    sbsign "${_eac_sbsign_args[@]}" --key "${_eac_sbsign_key}" --cert "${_eac_sbsign_cert}" \
        --output "${INSTALL_DIR}/boot/vmlinuz-${KERNEL_VERSION}.signed" "${INSTALL_DIR}/boot/vmlinuz-${KERNEL_VERSION}"
    mv -f "${INSTALL_DIR}/boot/vmlinuz-${KERNEL_VERSION}.signed" "${INSTALL_DIR}/boot/vmlinuz-${KERNEL_VERSION}"
    chmod 644 "${INSTALL_DIR}/boot/vmlinuz-${KERNEL_VERSION}"
fi
install -Dm644 System.map "${INSTALL_DIR}/boot/System.map-${KERNEL_VERSION}"
install -Dm644 .config "${INSTALL_DIR}/boot/config-${KERNEL_VERSION}"

if [ "$USR_MERGED" = true ]; then
    make INSTALL_MOD_PATH="${INSTALL_DIR}/usr" INSTALL_MOD_STRIP=1 modules_install
else
    make INSTALL_MOD_PATH="${INSTALL_DIR}" INSTALL_MOD_STRIP=1 modules_install
fi

sign_modules() {
    local moduledir="$1"
    if grep -q "CONFIG_MODULE_SIG=y" .config; then
        print_info "Signing kernel modules..."
        local sign_script="${SRC_DIR}/${_srcname}/scripts/sign-file"
        local sign_key="$(grep -Po 'CONFIG_MODULE_SIG_KEY="\K[^"]*' .config)"
        [[ ! "$sign_key" =~ ^/ ]] && sign_key="${SRC_DIR}/${_srcname}/${sign_key}"
        local sign_cert="${SRC_DIR}/${_srcname}/certs/signing_key.x509"
        local hash_algo="$(grep -Po 'CONFIG_MODULE_SIG_HASH="\K[^"]*' .config)"
        if [ -f "$sign_script" ] && [ -f "$sign_key" ] && [ -f "$sign_cert" ]; then
            find "$moduledir" -type f -name '*.ko' -print -exec "${sign_script}" "${hash_algo}" "${sign_key}" "${sign_cert}" '{}' \;
        fi
    fi
}

[ "$_build_zfs" = "yes" ] && {
    ZFS_DIR="${MODULES_BASE_DIR}/${KERNEL_VERSION}/kernel/extra"
    mkdir -p "${ZFS_DIR}"
    find "${SRC_DIR}/zfs/module" -name "*.ko" -exec cp {} "${ZFS_DIR}/" \;
    sign_modules "${ZFS_DIR}"
}

[ "$_build_r8125" = "yes" ] && {
    print_info "Installing r8125 module"
    r8125_DIR="${MODULES_BASE_DIR}/${KERNEL_VERSION}/kernel/extra"
    mkdir -p "${r8125_DIR}"
    cp "${SRC_DIR}/r8125/src"/*.ko "$r8125_DIR/"
    sign_modules "${r8125_DIR}"
}

if [ "$_build_nvidia" = "yes" ]; then
    print_info "Installing NVIDIA modules"
    nvidia_DIR="${MODULES_BASE_DIR}/${KERNEL_VERSION}/kernel/extra"
    mkdir -p "${nvidia_DIR}"
    find "${DOWNLOAD_DIR}/${_nv_pkg}/kernel" -name "*.ko" -exec cp {} "${nvidia_DIR}/" \;
    install -Dm644 "${DOWNLOAD_DIR}/${_nv_pkg}/LICENSE" "${INSTALL_DIR}/usr/share/licenses/linux-cachyos-nvidia/LICENSE" 2>/dev/null || true
    sign_modules "${nvidia_DIR}"
fi

print_info "Compressing kernel modules with zstd..."
find "${MODULES_BASE_DIR}/${KERNEL_VERSION}" -type f -name '*.ko' | while read -r module; do
    zstd --rm -T0 -19 "$module"
done

if [ "$USR_MERGED" = true ]; then
    depmod -b "${INSTALL_DIR}/usr" "${KERNEL_VERSION}"
else
    depmod -b "${INSTALL_DIR}" "${KERNEL_VERSION}"
fi
[ ! -f "${MODULES_BASE_DIR}/${KERNEL_VERSION}/modules.builtin" ] && cp "${SRC_DIR}/${_srcname}/modules.builtin" "${MODULES_BASE_DIR}/${KERNEL_VERSION}/" 2>/dev/null || true

# Headers staging
if [ "$_build_debug" = "yes" ]; then
    print_info "Installing kernel headers..."
    HEADERS_DIR="${INSTALL_DIR}/usr/src/linux-headers-${KERNEL_VERSION}"
    mkdir -p "${HEADERS_DIR}/include" "${HEADERS_DIR}/arch"
    cp -r "${SRC_DIR}/${_srcname}/include/config" "${HEADERS_DIR}/include"
    cp -r "${SRC_DIR}/${_srcname}/include/generated" "${HEADERS_DIR}/include"
    cp -r "${SRC_DIR}/${_srcname}/scripts" "${HEADERS_DIR}/"
    cp -r "${SRC_DIR}/${_srcname}/arch/x86" "${HEADERS_DIR}/arch/"
    cp -r "${SRC_DIR}/${_srcname}/tools" "${HEADERS_DIR}/"
    cp "${SRC_DIR}/${_srcname}/vmlinux" "${HEADERS_DIR}/"
    cp "${SRC_DIR}/${_srcname}/Module.symvers" "${HEADERS_DIR}/"
    cp "${SRC_DIR}/${_srcname}/.config" "${HEADERS_DIR}/"
    cp "${SRC_DIR}/${_srcname}/Makefile" "${HEADERS_DIR}/"
    echo "${KERNEL_VERSION}" > "${HEADERS_DIR}/version"

    # Remove dangling symlinks that reference source-tree paths (scripts/dtc, tools, etc.)
    # These are not needed for out-of-tree module building from installed headers
    find "${HEADERS_DIR}" -xtype l -delete 2>/dev/null || true
fi

fix_permissions() {
    local root="${INSTALL_DIR}"
    print_info "=== Fixing permissions for ${root} ==="
    find "${root}" -type d -exec chmod 0755 {} + 2>/dev/null || true
    find "${root}" -type f -exec chmod 0644 {} + 2>/dev/null || true
    find "${root}" -perm -g=w -exec chmod g-w {} + 2>/dev/null || true
}
fix_permissions

# ======================== PACKAGING ========================
print_step "Step 10: Packaging"

# Make the CUDA toolkit's nvcc available in login shells. The toolkit itself is
# declared via package metadata (NVIDIA repo), not bundled into the kernel deb.
install_cuda_profile() {
    local pkgroot="$1"
    mkdir -p "${pkgroot}/etc/profile.d"
    cat > "${pkgroot}/etc/profile.d/cachyos-cuda.sh" <<'EOF'
# Managed by the CachyOS NVIDIA kernel package
export CUDA_HOME=/usr/local/cuda
export PATH="$CUDA_HOME/bin:$PATH"
EOF
}
# Generate dynamic description
DESC="Linux ${KERNEL_VERSION} CachyOS kernel [${_cpusched^^} sched] [${_preempt} preempt] [${_HZ_ticks}Hz] [BBRv3]"
[[ "$_use_llvm_lto" != "none" ]] && DESC+=" [Clang-${_use_llvm_lto^^} LTO]" || DESC+=" [GCC]"
[[ "$_cc_harder" == "yes" ]] && DESC+=" [-O3]"
[[ "$_hugepage" == "always" ]] && DESC+=" [THP=always]"
[[ "$_build_zfs" == "yes" ]] && DESC+=" [ZFS]"
[[ "$_build_r8125" == "yes" ]] && DESC+=" [r8125]"
[[ "$_build_nvidia" == "yes" ]] && DESC+=" [nvidia]"

# --- ARCH PACKAGING ---
if [[ "$_build_archpkg" == "yes" ]]; then
    print_info "Building Arch packages..."
    ARCH_IMG="${BUILD_DIR}/pkg-arch-img"
    ARCH_HDR="${BUILD_DIR}/pkg-arch-hdr"
    rm -rf "${ARCH_IMG}" "${ARCH_HDR}"
    mkdir -p "${ARCH_IMG}" "${ARCH_HDR}"

    # Image tree
    cp -a "${INSTALL_DIR}/boot" "${ARCH_IMG}/"
    mkdir -p "${ARCH_IMG}/usr/lib"
    
    # Strict Arch Filesystem Layout: Always use /usr/lib/modules regardless of host USR_MERGED status
    if [ "$USR_MERGED" = true ]; then
        cp -a "${INSTALL_DIR}/usr/lib/modules" "${ARCH_IMG}/usr/lib/"
    else
        mkdir -p "${ARCH_IMG}/usr/lib/modules"
        cp -a "${INSTALL_DIR}/lib/modules/${KERNEL_VERSION}" "${ARCH_IMG}/usr/lib/modules/"
    fi
    cp -a "${INSTALL_DIR}/etc" "${ARCH_IMG}/" 2>/dev/null || true

    # mkinitcpio preset
    mkdir -p "${ARCH_IMG}/etc/mkinitcpio.d"
    cat > "${ARCH_IMG}/etc/mkinitcpio.d/kernel-${KERNEL_VERSION}.preset" << EOF
ALL_kver="/boot/vmlinuz-${KERNEL_VERSION}"
PRESETS=('default' 'fallback')
default_image="/boot/initramfs-${KERNEL_VERSION}.img"
fallback_image="/boot/initramfs-${KERNEL_VERSION}-fallback.img"
fallback_options="-S autodetect"
EOF

    # Implement the .INSTALL Script (Arch standard name: .INSTALL with leading dot)
    cat > "${ARCH_IMG}/.INSTALL" << EOF
post_install() {
    depmod ${KERNEL_VERSION}
}
post_upgrade() {
    depmod ${KERNEL_VERSION}
}
post_remove() {
    depmod ${KERNEL_VERSION}
}
EOF

    # Arch pkgver: hyphens become dots, pkgrel appended after final hyphen
    PACMAN_PKGVER="${KERNEL_VERSION//-/.}-${pkgrel}"
    PKG_IMG_FILENAME="linux-cachyos-eac-${_cpusched}-${PACMAN_PKGVER}-x86_64.pkg.tar.zst"

    # Calculate size for .PKGINFO (installed size only, excluding metadata files)
    PKG_SIZE=$(find "${ARCH_IMG}" -mindepth 1 -maxdepth 1 \
        ! -name '.PKGINFO' ! -name '.MTREE' ! -name '.BUILDINFO' ! -name '.INSTALL' \
        -exec du -sb {} + | awk '{sum+=$1} END {print sum+0}')

    # Strict Arch PKGINFO format
    cat > "${ARCH_IMG}/.PKGINFO" << EOF
pkgname = linux-cachyos-eac-${_cpusched}
pkgbase = linux-cachyos-eac
pkgver = ${PACMAN_PKGVER}
pkgdesc = ${DESC}
url = https://github.com/CachyOS/linux-cachyos
builddate = $(date +%s)
packager = GitHub User
size = ${PKG_SIZE}
arch = x86_64
license = GPL-2.0-only
depends = coreutils
depends = kmod
install = .INSTALL
EOF

    cat > "${ARCH_IMG}/.BUILDINFO" << EOF
format = 1
pkgname = linux-cachyos-eac-${_cpusched}
pkgver = ${PACMAN_PKGVER}
EOF

    # Correct .MTREE Generation (exclude all metadata files)
    cd "${ARCH_IMG}"
    find . -mindepth 1 -maxdepth 1 ! -name '.MTREE' ! -name '.PKGINFO' ! -name '.BUILDINFO' ! -name '.INSTALL' -print0 | \
        bsdtar -czf .MTREE --format=mtree --options='!gname,!uname' --null -T -
    cd - >/dev/null

    # Enforce Archive Ordering using piped zstd (bsdtar --zstd not supported on Ubuntu)
    # Order: .PKGINFO, .MTREE, .BUILDINFO, .INSTALL, then directories/files
    # Root ownership is handled by fakeroot wrapper
    cd "${ARCH_IMG}"
    bsdtar -cf - \
        .PKGINFO .MTREE .BUILDINFO .INSTALL \
        $(find . -mindepth 1 -maxdepth 1 -type d | sort) \
        $(find . -mindepth 1 -maxdepth 1 -type f ! -name '.PKGINFO' ! -name '.MTREE' ! -name '.BUILDINFO' ! -name '.INSTALL' | sort) | \
        zstd -19 -T0 -o "${BUILD_DIR}/${PKG_IMG_FILENAME}"
    cd - >/dev/null

    # Final Validation Step
    if ! bsdtar -tf "${BUILD_DIR}/${PKG_IMG_FILENAME}" | head -n 1 | grep -q "^\.PKGINFO$"; then
        print_error "Arch package validation failed: .PKGINFO is not the first file in the archive."
    fi
    print_success "Arch image: ${BUILD_DIR}/${PKG_IMG_FILENAME}"

    # NVIDIA separate split package
    if [ "$_build_nvidia" = "yes" ]; then
        print_info "Building NVIDIA Arch package..."
        NVIDIA_DIR="${BUILD_DIR}/pkg-arch-nvidia"
        rm -rf "${NVIDIA_DIR}"
        mkdir -p "${NVIDIA_DIR}/usr/lib/modules/${KERNEL_VERSION}/kernel/extra"
        mkdir -p "${NVIDIA_DIR}/usr/share/licenses/linux-cachyos-nvidia"

        # Copy NVIDIA .ko.zst modules (already compressed in staging)
        find "${MODULES_BASE_DIR}/${KERNEL_VERSION}/kernel/extra" -name "nvidia*.ko.zst" -exec cp {} "${NVIDIA_DIR}/usr/lib/modules/${KERNEL_VERSION}/kernel/extra/" \;

        # Copy NVIDIA LICENSE
        if [ -f "${INSTALL_DIR}/usr/share/licenses/linux-cachyos-nvidia/LICENSE" ]; then
            cp "${INSTALL_DIR}/usr/share/licenses/linux-cachyos-nvidia/LICENSE" "${NVIDIA_DIR}/usr/share/licenses/linux-cachyos-nvidia/"
        elif [ -f "${DOWNLOAD_DIR}/${_nv_pkg}/LICENSE" ]; then
            cp "${DOWNLOAD_DIR}/${_nv_pkg}/LICENSE" "${NVIDIA_DIR}/usr/share/licenses/linux-cachyos-nvidia/"
        fi

        # .PKGINFO
        NVIDIA_PKGVER="${KERNEL_VERSION//-/.}-${pkgrel}"
        NVIDIA_FILENAME="linux-cachyos-eac-${_cpusched}-nvidia-${NVIDIA_PKGVER}-x86_64.pkg.tar.zst"

        NVIDIA_SIZE=$(find "${NVIDIA_DIR}" -mindepth 1 -maxdepth 1 \
            ! -name '.PKGINFO' ! -name '.MTREE' ! -name '.BUILDINFO' ! -name '.INSTALL' \
            -exec du -sb {} + | awk '{sum+=$1} END {print sum+0}')

        cat > "${NVIDIA_DIR}/.PKGINFO" << EOF
pkgname = linux-cachyos-eac-${_cpusched}-nvidia
pkgbase = linux-cachyos-eac-nvidia
pkgver = ${NVIDIA_PKGVER}
pkgdesc = NVIDIA proprietary modules for Linux ${KERNEL_VERSION} CachyOS kernel
url = https://github.com/CachyOS/linux-cachyos
builddate = $(date +%s)
packager = GitHub User
size = ${NVIDIA_SIZE}
arch = x86_64
license = MIT
depends = linux-cachyos-eac-${_cpusched}=${NVIDIA_PKGVER}
install = .INSTALL
EOF

        cat > "${NVIDIA_DIR}/.BUILDINFO" << EOF
format = 1
pkgname = linux-cachyos-eac-${_cpusched}-nvidia
pkgver = ${NVIDIA_PKGVER}
EOF

        # .INSTALL script
        cat > "${NVIDIA_DIR}/.INSTALL" << EOF
post_install() {
    depmod ${KERNEL_VERSION}
}
post_upgrade() {
    depmod ${KERNEL_VERSION}
}
post_remove() {
    depmod ${KERNEL_VERSION}
}
EOF

        # .MTREE
        cd "${NVIDIA_DIR}"
        find . -mindepth 1 -maxdepth 1 ! -name '.MTREE' ! -name '.PKGINFO' ! -name '.BUILDINFO' ! -name '.INSTALL' -print0 | \
            bsdtar -czf .MTREE --format=mtree --options='!gname,!uname' --null -T -
        cd - >/dev/null

        # Build package using tar | zstd pipeline
        cd "${NVIDIA_DIR}"
        bsdtar -cf - \
            .PKGINFO .MTREE .BUILDINFO .INSTALL \
            $(find . -mindepth 1 -maxdepth 1 -type d | sort) \
            $(find . -mindepth 1 -maxdepth 1 -type f ! -name '.PKGINFO' ! -name '.MTREE' ! -name '.BUILDINFO' ! -name '.INSTALL' | sort) | \
            zstd -19 -T0 -o "${BUILD_DIR}/${NVIDIA_FILENAME}"
        cd - >/dev/null

        # Validation
        if ! bsdtar -tf "${BUILD_DIR}/${NVIDIA_FILENAME}" | head -n 1 | grep -q "^\.PKGINFO$"; then
            print_error "NVIDIA Arch package validation failed"
        fi
        print_success "Arch NVIDIA package: ${BUILD_DIR}/${NVIDIA_FILENAME}"
    fi

    # Headers tree
    if [ "$_build_debug" = "yes" ]; then
        mkdir -p "${ARCH_HDR}/usr/src" "${ARCH_HDR}/usr/lib/modules/${KERNEL_VERSION}"
        cp -a "${INSTALL_DIR}/usr/src/linux-headers-${KERNEL_VERSION}" "${ARCH_HDR}/usr/src/"
        ln -srf "${ARCH_HDR}/usr/src/linux-headers-${KERNEL_VERSION}" "${ARCH_HDR}/usr/lib/modules/${KERNEL_VERSION}/build"

        PKG_HDR_FILENAME="linux-cachyos-eac-${_cpusched}-headers-${PACMAN_PKGVER}-x86_64.pkg.tar.zst"

        # Create .INSTALL script for headers (runs depmod on install/upgrade/remove)
        cat > "${ARCH_HDR}/.INSTALL" << EOF
post_install() {
    depmod ${KERNEL_VERSION}
}
post_upgrade() {
    depmod ${KERNEL_VERSION}
}
post_remove() {
    depmod ${KERNEL_VERSION}
}
EOF

        # Calculate size for headers .PKGINFO (exclude metadata files)
        cd "${ARCH_HDR}"
        HDR_PKG_SIZE=$(find . -mindepth 1 -maxdepth 1 ! -name '.PKGINFO' ! -name '.MTREE' ! -name '.BUILDINFO' ! -name '.INSTALL' -print0 | \
            xargs -0 du -sb 2>/dev/null | awk '{sum+=$1} END {print sum+0}')
        cd - >/dev/null

        cat > "${ARCH_HDR}/.PKGINFO" << EOF
pkgname = linux-cachyos-eac-${_cpusched}-headers
pkgbase = linux-cachyos-eac
pkgver = ${PACMAN_PKGVER}
pkgdesc = Headers for ${DESC}
url = https://github.com/CachyOS/linux-cachyos
builddate = $(date +%s)
packager = GitHub User
size = ${HDR_PKG_SIZE}
arch = x86_64
license = GPL-2.0-only
depends = binutils
depends = glibc
depends = libelf
depends = libgcc
depends = openssl
depends = pahole
depends = xxhash
depends = zlib
depends = zstd
depends = linux-cachyos-eac-${_cpusched}=${PACMAN_PKGVER}
install = .INSTALL
EOF

        cat > "${ARCH_HDR}/.BUILDINFO" << EOF
format = 1
pkgname = linux-cachyos-eac-${_cpusched}-headers
pkgver = ${PACMAN_PKGVER}
EOF

        # Correct .MTREE Generation for headers (exclude ALL metadata files)
        cd "${ARCH_HDR}"
        find . -mindepth 1 -maxdepth 1 ! -name '.MTREE' ! -name '.PKGINFO' ! -name '.BUILDINFO' ! -name '.INSTALL' -print0 | \
            bsdtar -czf .MTREE --format=mtree --options='!gname,!uname' --null -T -
        cd - >/dev/null

        # Create package using tar | zstd pipeline (replaces unsupported bsdtar --zstd flags)
        # Order: .PKGINFO first, then .MTREE, .BUILDINFO, .INSTALL, then directories/files
        # Root ownership is handled by fakeroot wrapper
        cd "${ARCH_HDR}"
        tar -cf - \
            .PKGINFO .MTREE .BUILDINFO .INSTALL \
            $(find . -mindepth 1 -maxdepth 1 -type d | sort) \
            $(find . -mindepth 1 -maxdepth 1 -type f ! -name '.PKGINFO' ! -name '.MTREE' ! -name '.BUILDINFO' ! -name '.INSTALL' | sort) | \
            zstd -19 -T0 -o "${BUILD_DIR}/${PKG_HDR_FILENAME}"
        cd - >/dev/null

        # Final Validation Step for headers
        if ! bsdtar -tf "${BUILD_DIR}/${PKG_HDR_FILENAME}" | head -n 1 | grep -q "^\.PKGINFO$"; then
            print_error "Arch headers package validation failed: .PKGINFO is not the first file in the archive."
        fi
        print_success "Arch headers: ${BUILD_DIR}/${PKG_HDR_FILENAME}"
    fi
fi

# --- DEBIAN PACKAGING ---
if [[ "$_build_deb" == "yes" ]]; then
    print_info "Building Debian packages..."
    
    # Debian Policy compliance: Version strings cannot have hyphens in the debian_revision.
    # We replace hyphens in KERNEL_VERSION with '+' to ensure a valid, single-component version string.
    DEB_VERSION="${KERNEL_VERSION//-/+}"
    
    # Co-installable package names (include kernel version to allow side-by-side installations)
    DEB_IMG_PKG="linux-eac-image-${KERNEL_VERSION}"
    DEB_HDR_PKG="linux-eac-headers-${KERNEL_VERSION}"
    
    DEB_IMG="${BUILD_DIR}/pkg-deb-img"
    DEB_HDR="${BUILD_DIR}/pkg-deb-hdr"
    rm -rf "${DEB_IMG}" "${DEB_HDR}"
    
    # --- IMAGE PACKAGE ---
    mkdir -p "${DEB_IMG}/DEBIAN" "${DEB_IMG}/boot"
    
    # Determine correct module path based on usr-merge status
    if [ "$USR_MERGED" = true ]; then
        MODULES_PATH="usr/lib/modules"
        mkdir -p "${DEB_IMG}/usr/lib/modules"
        cp -a "${INSTALL_DIR}/usr/lib/modules/${KERNEL_VERSION}" "${DEB_IMG}/usr/lib/modules/"
        # Remove build symlink owned by headers package, not image package
        rm -f "${DEB_IMG}/usr/lib/modules/${KERNEL_VERSION}/build"
    else
        MODULES_PATH="lib/modules"
        mkdir -p "${DEB_IMG}/lib/modules"
        cp -a "${INSTALL_DIR}/lib/modules/${KERNEL_VERSION}" "${DEB_IMG}/lib/modules/"
        # Remove build symlink owned by headers package, not image package
        rm -f "${DEB_IMG}/lib/modules/${KERNEL_VERSION}/build"
    fi
    
    cp -a "${INSTALL_DIR}/boot/"* "${DEB_IMG}/boot/"
    
    cat > "${DEB_IMG}/DEBIAN/control" << EOF
Package: ${DEB_IMG_PKG}
Version: ${DEB_VERSION}
Section: kernel
Priority: optional
Maintainer: GitHub User <github@example.com>
Architecture: amd64
Depends: initramfs-tools (>= 0.125) | linux-initramfs-tool, kmod, linux-base (>= 4.0~)
Recommends: dkms
Description: ${DESC}
 CachyOS-patched Linux kernel for Debian/Ubuntu. Includes zstd modules,
 BBRv3, and optimized scheduling/preemption.
EOF
    [[ "$_build_r8125" == "yes" ]] && echo "Conflicts: r8169-dkms" >> "${DEB_IMG}/DEBIAN/control"
    
    # preinst
    cat > "${DEB_IMG}/DEBIAN/preinst" << EOF
#!/bin/sh
set -e
version='${KERNEL_VERSION}'
image_path='/boot/vmlinuz-${KERNEL_VERSION}'

if [ "\$1" = abort-upgrade ] || [ "\$1" = abort-deconfigure ]; then exit 0; fi

# Handle usr-merge dynamically
if [ -L /lib ] && [ "\$(readlink -f /lib)" = "/usr/lib" ]; then
    moddir="/usr/lib/modules/\$version"
else
    moddir="/lib/modules/\$version"
fi

if [ "\$1" = install ] || [ "\$1" = upgrade ]; then
    mkdir -p "\$moddir"
fi

if [ -d /etc/kernel/preinst.d ]; then
    DEB_MAINT_PARAMS="\$*" run-parts --report --exit-on-error --arg=\$version --arg=\$image_path /etc/kernel/preinst.d || true
fi
exit 0
EOF
    chmod +x "${DEB_IMG}/DEBIAN/preinst"
    
    # postinst (Debian Policy §10.3)
    cat > "${DEB_IMG}/DEBIAN/postinst" << EOF
#!/bin/sh
set -e
version='${KERNEL_VERSION}'
image_path='/boot/vmlinuz-${KERNEL_VERSION}'

if [ "\$1" != configure ]; then exit 0; fi

# Handle usr-merge dynamically
if [ -L /lib ] && [ "\$(readlink -f /lib)" = "/usr/lib" ]; then
    moddir="/usr/lib/modules/\$version"
else
    moddir="/lib/modules/\$version"
fi

if [ -d "\$moddir" ]; then
    depmod "\$version" || true
fi

# Regenerate initramfs
if command -v update-initramfs >/dev/null 2>&1; then
    update-initramfs -c -k "\$version" 2>/dev/null || update-initramfs -u -k "\$version" || true
fi

# Rebuild DKMS modules if dkms is installed
if command -v dkms >/dev/null 2>&1; then
    dkms autoinstall -k "\$version" 2>/dev/null || true
fi

# Update bootloader
if command -v update-grub >/dev/null 2>&1; then
    update-grub || true
elif command -v grub-mkconfig >/dev/null 2>&1; then
    grub-mkconfig -o /boot/grub/grub.cfg || true
fi

if [ -d /etc/kernel/postinst.d ]; then
    DEB_MAINT_PARAMS="\$*" run-parts --report --exit-on-error --arg=\$version --arg=\$image_path /etc/kernel/postinst.d || true
fi

exit 0
EOF
    chmod +x "${DEB_IMG}/DEBIAN/postinst"
    
    # prerm (Debian Policy §10.3)
    cat > "${DEB_IMG}/DEBIAN/prerm" << EOF
#!/bin/sh
set -e
version='${KERNEL_VERSION}'
image_path='/boot/vmlinuz-${KERNEL_VERSION}'

if [ "\$1" != remove ] && [ "\$1" != purge ]; then exit 0; fi

if command -v linux-check-removal >/dev/null 2>&1; then
    linux-check-removal "\$version" || true
fi

# Remove initramfs
if command -v update-initramfs >/dev/null 2>&1; then
    update-initramfs -d -k "\$version" 2>/dev/null || true
fi

if [ -d /etc/kernel/prerm.d ]; then
    DEB_MAINT_PARAMS="\$*" run-parts --report --exit-on-error --arg=\$version --arg=\$image_path /etc/kernel/prerm.d || true
fi

exit 0
EOF
    chmod +x "${DEB_IMG}/DEBIAN/prerm"
    
    # postrm (Debian Policy §10.3) - Use rm -rf on purge to prevent "Directory not empty"
    cat > "${DEB_IMG}/DEBIAN/postrm" << EOF
#!/bin/sh
set -e
version='${KERNEL_VERSION}'
image_path='/boot/vmlinuz-${KERNEL_VERSION}'

if [ "\$1" = purge ]; then
    # Aggressively clean up module directories to prevent "Directory not empty" errors
    # caused by leftover DKMS or external modules.
    rm -rf "/lib/modules/\$version" 2>/dev/null || true
    rm -rf "/usr/lib/modules/\$version" 2>/dev/null || true
    
    # Remove any dangling symlinks in /lib/modules that point to this version
    if [ -d /lib/modules ]; then
        find /lib/modules -maxdepth 1 -type l -lname "*\$version*" -delete 2>/dev/null || true
    fi

    # Update bootloader after complete removal
    if command -v update-grub >/dev/null 2>&1; then
        update-grub || true
    elif command -v grub-mkconfig >/dev/null 2>&1; then
        grub-mkconfig -o /boot/grub/grub.cfg || true
    fi
fi

if [ "\$1" = disappear ] || [ "\$1" = purge ] || [ "\$1" = remove ]; then
    if [ -d /etc/kernel/postrm.d ]; then
        DEB_MAINT_PARAMS="\$*" run-parts --report --exit-on-error --arg=\$version --arg=\$image_path /etc/kernel/postrm.d || true
    fi
fi

exit 0
EOF
    chmod +x "${DEB_IMG}/DEBIAN/postrm"
    
    # Build image package
    DEB_IMG_FILE="${BUILD_DIR}/${DEB_IMG_PKG}_${DEB_VERSION}_amd64.deb"
    dpkg-deb --root-owner-group -b "${DEB_IMG}" "${DEB_IMG_FILE}"
    print_success "Debian image: ${DEB_IMG_FILE}"

    # --- NVIDIA PACKAGE ---
    if [ "$_build_nvidia" = "yes" ]; then
        print_info "Building NVIDIA Debian package..."

        DEB_NV_PKG="linux-modules-nvidia-${KERNEL_VERSION}"
        DEB_NV="${BUILD_DIR}/pkg-deb-nvidia"
        rm -rf "${DEB_NV}"
        mkdir -p "${DEB_NV}/DEBIAN" "${DEB_NV}/usr/lib/modules/${KERNEL_VERSION}/kernel/extra"
        mkdir -p "${DEB_NV}/usr/share/doc/linux-cachyos-nvidia"

        # Copy NVIDIA modules (already zstd-compressed from staging)
        find "${MODULES_BASE_DIR}/${KERNEL_VERSION}/kernel/extra" -name "nvidia*.ko.zst" -exec cp {} "${DEB_NV}/usr/lib/modules/${KERNEL_VERSION}/kernel/extra/" \;

        # Copy MODULE.symvers
        cp "${SRC_DIR}/${_srcname}/Module.symvers" "${DEB_NV}/usr/lib/modules/${KERNEL_VERSION}/" 2>/dev/null || true

        # Copy NVIDIA LICENSE
        if [ -f "${DOWNLOAD_DIR}/${_nv_pkg}/LICENSE" ]; then
            cp "${DOWNLOAD_DIR}/${_nv_pkg}/LICENSE" "${DEB_NV}/usr/share/doc/linux-cachyos-nvidia/copyright"
        fi

        # DEBIAN/control
        cat > "${DEB_NV}/DEBIAN/control" << EOF
Package: ${DEB_NV_PKG}
Version: ${DEB_VERSION}
Section: kernel
Priority: optional
Maintainer: GitHub User <github@example.com>
Architecture: amd64
Depends: ${DEB_IMG_PKG} (= ${DEB_VERSION})
Recommends: nvidia-driver, nvidia-dkms
Conflicts: nvidia-driver, nvidia-dkms
Description: NVIDIA proprietary kernel modules for ${DESC}
 Contains the NVIDIA kernel modules (nvidia, nvidia-modeset, nvidia-drm, nvidia-uvm)
 built for the ${KERNEL_VERSION} CachyOS kernel.
EOF

        # DEBIAN/postinst
        cat > "${DEB_NV}/DEBIAN/postinst" << EOF
#!/bin/sh
set -e
version='${KERNEL_VERSION}'

if [ "\$1" = configure ]; then
    moddir="/usr/lib/modules/\$version"
    if [ -d "\$moddir" ]; then
        depmod "\$version" || true
    fi
    if command -v update-initramfs >/dev/null 2>&1; then
        update-initramfs -u -k "\$version" 2>/dev/null || true
    fi
fi
exit 0
EOF
        chmod +x "${DEB_NV}/DEBIAN/postinst"

        # DEBIAN/prerm
        cat > "${DEB_NV}/DEBIAN/prerm" << EOF
#!/bin/sh
set -e
version='${KERNEL_VERSION}'

if [ "\$1" = remove ] || [ "\$1" = purge ]; then
    if command -v update-initramfs >/dev/null 2>&1; then
        update-initramfs -u -k "\$version" 2>/dev/null || true
    fi
fi
exit 0
EOF
        chmod +x "${DEB_NV}/DEBIAN/prerm"

        # DEBIAN/postrm
        cat > "${DEB_NV}/DEBIAN/postrm" << EOF
#!/bin/sh
set -e
version='${KERNEL_VERSION}'

if [ "\$1" = purge ]; then
    rm -rf "/usr/lib/modules/\$version/kernel/extra/nvidia"* 2>/dev/null || true
fi
exit 0
EOF
        chmod +x "${DEB_NV}/DEBIAN/postrm"

        # Build
        DEB_NV_FILE="${BUILD_DIR}/${DEB_NV_PKG}_${DEB_VERSION}_amd64.deb"
        dpkg-deb --root-owner-group -b "${DEB_NV}" "${DEB_NV_FILE}"
        print_success "Debian NVIDIA package: ${DEB_NV_FILE}"
    fi

    # --- HEADERS PACKAGE ---
    if [ "$_build_debug" = "yes" ]; then
        mkdir -p "${DEB_HDR}/DEBIAN" "${DEB_HDR}/usr/src"
        
        # Determine correct module path for headers symlink
        if [ "$USR_MERGED" = true ]; then
            mkdir -p "${DEB_HDR}/usr/lib/modules/${KERNEL_VERSION}"
            ln -srf "${DEB_HDR}/usr/src/linux-headers-${KERNEL_VERSION}" "${DEB_HDR}/usr/lib/modules/${KERNEL_VERSION}/build"
        else
            mkdir -p "${DEB_HDR}/lib/modules/${KERNEL_VERSION}"
            ln -srf "${DEB_HDR}/usr/src/linux-headers-${KERNEL_VERSION}" "${DEB_HDR}/lib/modules/${KERNEL_VERSION}/build"
        fi
        
        cp -a "${INSTALL_DIR}/usr/src/linux-headers-${KERNEL_VERSION}" "${DEB_HDR}/usr/src/"
        
        cat > "${DEB_HDR}/DEBIAN/control" << EOF
Package: ${DEB_HDR_PKG}
Version: ${DEB_VERSION}
Section: kernel
Priority: optional
Maintainer: GitHub User <github@example.com>
Architecture: amd64
Depends: make, gcc, libc6-dev, binutils, ${DEB_IMG_PKG} (= ${DEB_VERSION})
Description: Headers for ${DESC}
 Required for building external kernel modules (DKMS).
EOF
        
        # Headers postinst to ensure DKMS can find the build symlink
        cat > "${DEB_HDR}/DEBIAN/postinst" << EOF
#!/bin/sh
set -e
version='${KERNEL_VERSION}'

if [ "\$1" = configure ]; then
    # Handle usr-merge dynamically
    if [ -L /lib ] && [ "\$(readlink -f /lib)" = "/usr/lib" ]; then
        moddir="/usr/lib/modules/\$version"
    else
        moddir="/lib/modules/\$version"
    fi
    
    # Ensure the build symlink exists and points to the correct location
    if [ -d "/usr/src/linux-headers-\$version" ] && [ ! -e "\$moddir/build" ]; then
        mkdir -p "\$moddir"
        ln -sf "/usr/src/linux-headers-\$version" "\$moddir/build"
    fi
    
    # Trigger DKMS to build for this kernel now that headers are installed
    if command -v dkms >/dev/null 2>&1; then
        dkms autoinstall -k "\$version" 2>/dev/null || true
    fi
fi
exit 0
EOF
        chmod +x "${DEB_HDR}/DEBIAN/postinst"
        
        # Headers postrm to clean up symlinks
        cat > "${DEB_HDR}/DEBIAN/postrm" << EOF
#!/bin/sh
set -e
version='${KERNEL_VERSION}'

if [ "\$1" = purge ]; then
    if [ -L /lib ] && [ "\$(readlink -f /lib)" = "/usr/lib" ]; then
        moddir="/usr/lib/modules/\$version"
    else
        moddir="/lib/modules/\$version"
    fi
    
    # Remove the build symlink
    if [ -L "\$moddir/build" ]; then
        rm -f "\$moddir/build"
    fi
    
    # Try to remove the module directory if it's empty
    rmdir "\$moddir" 2>/dev/null || true
fi
exit 0
EOF
        chmod +x "${DEB_HDR}/DEBIAN/postrm"
        
        DEB_HDR_FILE="${BUILD_DIR}/${DEB_HDR_PKG}_${DEB_VERSION}_amd64.deb"
        dpkg-deb --root-owner-group -b "${DEB_HDR}" "${DEB_HDR_FILE}"
        print_success "Debian headers: ${DEB_HDR_FILE}"
    fi
fi

# ======================== SUMMARY ========================
print_step "Step 11: Verification & Summary"
print_warning "The kernel has been built successfully!"
echo "=========================================="
if [[ "$_build_archpkg" == "yes" ]]; then
    PACMAN_PKGVER="${KERNEL_VERSION//-/.}-${pkgrel}"
    echo " Arch Image:   sudo pacman -U ${BUILD_DIR}/linux-cachyos-eac-${_cpusched}-${PACMAN_PKGVER}-x86_64.pkg.tar.zst"
    [[ "$_build_debug" == "yes" ]] && echo " Arch Headers: sudo pacman -U ${BUILD_DIR}/linux-cachyos-eac-${_cpusched}-headers-${PACMAN_PKGVER}-x86_64.pkg.tar.zst"
    [[ "$_build_nvidia" == "yes" ]] && echo " Arch NVIDIA:  sudo pacman -U ${BUILD_DIR}/linux-cachyos-eac-${_cpusched}-nvidia-${PACMAN_PKGVER}-x86_64.pkg.tar.zst"
fi
if [[ "$_build_deb" == "yes" ]]; then
    echo " Debian Image: sudo dpkg -i ${DEB_IMG_FILE}"
    [[ "$_build_debug" == "yes" ]] && echo " Debian Hdrs:  sudo dpkg -i ${DEB_HDR_FILE}"
    [[ "$_build_nvidia" == "yes" ]] && echo " Debian NVIDIA: sudo dpkg -i ${BUILD_DIR}/linux-modules-nvidia-${KERNEL_VERSION}_${DEB_VERSION}_amd64.deb"
fi
echo "=========================================="
if [ "$USR_MERGED" = true ]; then
    print_success "Your system uses usr-merged filesystem layout"
    print_info "Modules will be installed to /usr/lib/modules/ (accessed via /lib/modules symlink)"
else
    print_warning "Your system uses traditional filesystem layout"
    print_info "Modules will be installed to /lib/modules/"
fi
echo
print_info "Post-install steps:"
echo "sudo depmod -a ${KERNEL_VERSION}"
echo "sudo update-initramfs -c -k ${KERNEL_VERSION}"
echo "sudo update-grub"
echo
print_info "Build directory preserved at: ${BUILD_DIR}"
print_info "Config saved at: ${BUILD_DIR}/config-${KERNEL_VERSION}"
print_info "To clean up: rm -rf ${BUILD_DIR}/src"
print_success "Build process completed successfully!"
