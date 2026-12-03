#!/usr/bin/env bash
#
# Kernel build script
# Builds a GKI 6.12 kernel (android16) with KernelSU-Next, Baseband Guard,
# DroidSpaces, NTSync and assorted config patches, then packages AnyKernel3.
#
# Usage: ./build.sh --target <6.12|6.12-susfs> [options]

set -euo pipefail

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

readonly CUSTOM_REPO="https://github.com/Arkael-Dev/arkael-kernel-a12-5.10"
readonly ANDROID_VERSION="android16"
readonly KERNEL_VERSION="6.12"
readonly MANIFEST_SUBLEVEL="38"
readonly OS_PATCH_LEVEL="2025-09"
readonly VERSION="${ANDROID_VERSION}-${KERNEL_VERSION}"
readonly CLANG_REV="clang-r596125"

readonly WORKSPACE="$(pwd)"
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PATCH_DIR="${SCRIPT_DIR}/patches"
readonly KERNEL_DIR="${WORKSPACE}/kernel"
readonly OUT_DIR="/home/runner/out"
readonly AK3_DIR="${WORKSPACE}/AnyKernel"

readonly BOT_NAME="cressylic-bot"
readonly BOT_EMAIL="cressylic-bot@users.noreply.github.com"

# ---------------------------------------------------------------------------
# CLI parsing
# ---------------------------------------------------------------------------

TARGET=""
KSU_BRANCH=""
KERNEL_NAME_OVERRIDE=""
SUSFS=0

usage() {
  cat <<EOF
Usage: $0 --target <6.12|6.12-susfs> [options]

Options:
  --target <6.12|6.12-susfs>     Which kernel source branch to build (required)
  --ksu-branch <ref>       KernelSU-Next branch/commit (default: next tip)
  --kernel-name <tag>      Override branding tag (default: Cressylic)
  --susfs                  Pasang SUSFS gki-android16-6.12 (hanya --target 6.12)
  -h, --help                Show this help
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --target)       TARGET="$2"; shift 2 ;;
      --ksu-branch)   KSU_BRANCH="$2"; shift 2 ;;
      --kernel-name)  KERNEL_NAME_OVERRIDE="$2"; shift 2 ;;
      --susfs)        SUSFS=1; shift ;;
      -h|--help)      usage; exit 0 ;;
      *)
        echo "Unknown argument: $1" >&2
        usage
        exit 1
        ;;
    esac
  done

  if [[ "$TARGET" != "6.12" && "$TARGET" != "6.12-susfs" ]]; then
    echo "ERROR: --target must be '6.12' or '6.12-susfs' (got: '${TARGET:-<empty>}')" >&2
    usage
    exit 1
  fi
}

# ---------------------------------------------------------------------------
# Logging helpers
# ---------------------------------------------------------------------------

log()  { echo -e "\n\033[1;36m==> $*\033[0m"; }
warn() { echo -e "\033[1;33m[warn] $*\033[0m"; }
die()  { echo "ERROR: $*" >&2; exit 1; }

on_error() {
  local exit_code=$?
  local line_no=$1
  echo -e "\033[1;31m[fail] build.sh exited ${exit_code} at line ${line_no}\033[0m" >&2
}
trap 'on_error $LINENO' ERR

# ---------------------------------------------------------------------------
# Derived / runtime globals (populated as the build progresses)
# ---------------------------------------------------------------------------

CUSTOM_BRANCH=""
BUILD_EPOCH=""
KERNEL_NAME_TAG=""
SUBLEVEL=""
FILE_NAME=""
KSU_VERSION=""
KSU_GIT_TAG=""

resolve_custom_branch() {
  if [[ "$TARGET" == "6.12" ]]; then
    CUSTOM_BRANCH="6.12"
  else
    CUSTOM_BRANCH="6.12-susfs24"
  fi
}

# ---------------------------------------------------------------------------
# kconfig helper — merges "KEY=value" / "KEY" lines into gki_defconfig
# ---------------------------------------------------------------------------

apply_kconfig() {
  local defconfig="${KERNEL_DIR}/common/arch/arm64/configs/gki_defconfig"
  [[ -f "$defconfig" ]] || die "gki_defconfig not found at ${defconfig}"

  local line key value
  while IFS= read -r line; do
    line="$(echo "$line" | xargs)"
    [[ -z "$line" || "$line" == \#* ]] && continue

    if [[ "$line" == *"="* ]]; then
      key="${line%%=*}"
      value="${line#*=}"
    else
      key="$line"
      value="y"
    fi

    if grep -q "^${key}=" "$defconfig"; then
      sed -i "s|^${key}=.*|${key}=${value}|g" "$defconfig"
    elif grep -q "^# ${key} is not set" "$defconfig"; then
      sed -i "s|^# ${key} is not set|${key}=${value}|g" "$defconfig"
    else
      echo "${key}=${value}" >> "$defconfig"
    fi
  done <<< "$1"
}

# ---------------------------------------------------------------------------
# Stage: environment setup
# ---------------------------------------------------------------------------

setup_build_environment() {
  log "Setting up build environment"

  git config --global user.name "$BOT_NAME"
  git config --global user.email "$BOT_EMAIL"

  mkdir -p "$KERNEL_DIR" "${WORKSPACE}/git-repo"

  if [[ ! -x "${WORKSPACE}/git-repo/repo" ]]; then
    curl -LSs https://storage.googleapis.com/git-repo-downloads/repo -o "${WORKSPACE}/git-repo/repo"
    chmod +x "${WORKSPACE}/git-repo/repo"
  fi
  export PATH="${WORKSPACE}/git-repo:${PATH}"

  rm -rf "${WORKSPACE}/kernel_patches"
  git clone --depth=1 https://github.com/WildKernels/kernel_patches.git "${WORKSPACE}/kernel_patches"

  rm -rf "$AK3_DIR"
  git clone --depth=1 https://github.com/Arkael-Dev/AnyKernel.git -b gki-2.0 "$AK3_DIR"

  sudo apt-get update -qq
  sudo apt-get install -y -qq dwarves libelf-dev

  if [[ $(swapon --show | wc -l) -le 1 ]]; then
    log "Adding 10GB swapfile"
    sudo fallocate -l 10G /swapfile || sudo dd if=/dev/zero of=/swapfile bs=1M count=10240
    sudo chmod 600 /swapfile
    sudo mkswap /swapfile
    sudo swapon /swapfile
    free -h
  fi
}

# ---------------------------------------------------------------------------
# Stage: kernel source
# ---------------------------------------------------------------------------

_repo_init() {
  local formatted_branch="$1"
  repo init -u https://android.googlesource.com/kernel/manifest \
    -b "common-${formatted_branch}" --depth=1

  if [[ -f ".repo/repo/repo" ]]; then
    cp ".repo/repo/repo" "${WORKSPACE}/git-repo/repo"
    chmod +x "${WORKSPACE}/git-repo/repo"
    echo "Updated repo launcher: $("${WORKSPACE}/git-repo/repo" --version 2>&1 || true)"
  fi

  local remote_branch
  remote_branch=$(git ls-remote https://android.googlesource.com/kernel/common "${formatted_branch}")
  if grep -q deprecated <<<"$remote_branch"; then
    sed -i "s/\"${formatted_branch}\"/\"deprecated\/${formatted_branch}\"/g" .repo/manifests/default.xml
    warn "Branch ${formatted_branch} is deprecated upstream."
  fi
}

_repo_sync_with_retries() {
  local max_retries=3 attempt=1
  while (( attempt <= max_retries )); do
    echo "repo sync attempt ${attempt}/${max_retries}..."
    if timeout 15m repo sync -c --current-branch --no-clone-bundle --no-tags --jobs-checkout=4 -j4; then
      return 0
    fi
    if (( attempt < max_retries )); then
      rm -rf .repo
      sleep 15
      _repo_init "$1"
    else
      die "repo sync failed after ${max_retries} attempts"
    fi
    attempt=$((attempt + 1))
  done
}

_clone_custom_common() {
  log "Overriding kernel/common with ${CUSTOM_REPO} (branch: ${CUSTOM_BRANCH})"
  rm -rf common

  local attempt=1
  while (( attempt <= 3 )); do
    if git clone --branch "$CUSTOM_BRANCH" --depth=1 "$CUSTOM_REPO" common; then
      echo "kernel/common HEAD: $(git -C common rev-parse HEAD)"
      return 0
    fi
    rm -rf common
    if (( attempt == 3 )); then
      die "failed to clone ${CUSTOM_REPO} (${CUSTOM_BRANCH})"
    fi
    attempt=$((attempt + 1))
    sleep 10
  done
}

download_kernel() {
  log "Downloading AOSP GKI manifest ($VERSION, os_patch_level=$OS_PATCH_LEVEL)"

  local formatted_branch="${ANDROID_VERSION}-${KERNEL_VERSION}-${OS_PATCH_LEVEL}"
  cd "$KERNEL_DIR"

  _repo_init "$formatted_branch"
  _repo_sync_with_retries "$formatted_branch"
  _clone_custom_common
}

# ---------------------------------------------------------------------------
# Stage: Clang 22 (clang-r596125) + Kleaf toolchain declaration
# ---------------------------------------------------------------------------

_patch_kleaf_clang_version() {
  local clang_parent="${KERNEL_DIR}/prebuilts/clang/host/linux-x86"
  local clang_dest="${clang_parent}/${CLANG_REV}"
  local rev_num="${CLANG_REV#clang-}"

  [[ -d "${KERNEL_DIR}/build/kernel/kleaf" ]] || return 0

  python3 - "${KERNEL_DIR}" "$CLANG_REV" "$rev_num" <<'PY'
import glob, os, re, sys

kdir, clang_rev, rev_num = sys.argv[1:4]
clang_dir = os.path.join(kdir, "prebuilts/clang/host/linux-x86")

old_revs = set()
for p in glob.glob(os.path.join(clang_dir, "*")):
    b = os.path.basename(p)
    if re.fullmatch(r"clang-r[0-9]{5,}", b) and b != clang_rev:
        old_revs.add(b.replace("clang-", ""))

files = (
    glob.glob(os.path.join(clang_dir, "*.bzl"))
    + glob.glob(os.path.join(clang_dir, "BUILD.bazel"))
    + glob.glob(os.path.join(kdir, "build/kernel/kleaf/**/*.bzl"), recursive=True)
    + glob.glob(os.path.join(kdir, "build/kernel/kleaf/**/BUILD.bazel"), recursive=True)
    + glob.glob(os.path.join(kdir, "common/build.config*"))
)

for path in files:
    if not os.path.isfile(path):
        continue
    with open(path, "r", encoding="utf-8") as f:
        orig = f.read()
    t = orig
    for old_r in old_revs:
        t = t.replace(f"clang-{old_r}", clang_rev)
        t = re.sub(rf'(?<![0-9a-zA-Z_]){re.escape(old_r)}(?![0-9a-zA-Z_])', rev_num, t)
    if t != orig:
        with open(path, "w", encoding="utf-8") as f:
            f.write(t)
        print(f"Replaced clang rev -> {rev_num} in {os.path.relpath(path, kdir)}")
PY

  local res_ver
  res_ver="$(basename "$(find "${clang_dest}/lib/clang" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -n1)" 2>/dev/null || true)"
  echo "Detected ${CLANG_REV} resource dir version: ${res_ver:-unknown}"

  if [[ ! -f "${clang_dest}/BUILD.bazel" ]]; then
    local template_build
    template_build="$(find "$clang_parent" -maxdepth 2 -mindepth 2 -path "${clang_parent}/clang-r[0-9]*/BUILD.bazel" ! -path "${clang_dest}/*" | head -n1 || true)"
    if [[ -n "$template_build" ]]; then
      cp "$template_build" "${clang_dest}/BUILD.bazel"
      sed -i -E "s/clang-r[0-9]{5,}/${CLANG_REV}/g" "${clang_dest}/BUILD.bazel"
      sed -i -E "s/r[0-9]{5,}/${rev_num}/g" "${clang_dest}/BUILD.bazel"
    else
      cat > "${clang_dest}/BUILD.bazel" <<'EOF'
package(default_visibility = ["//visibility:public"])

exports_files(glob(["**"]))

filegroup(
    name = "binaries",
    srcs = glob([
        "bin/*",
        "lib/*.so*",
        "lib/clang/**",
    ]),
)

filegroup(
    name = "includes",
    srcs = glob([
        "include/**",
        "lib/clang/*/include/**",
    ]),
)
EOF
    fi
  fi

  python3 - "${KERNEL_DIR}" "$clang_parent" "$CLANG_REV" "$res_ver" <<'PY'
import glob, os, re, sys

kdir, clang_parent, clang_rev, res_ver = sys.argv[1:5]
targets = (
    [os.path.join(clang_parent, "BUILD.bazel"), os.path.join(clang_parent, clang_rev, "BUILD.bazel")]
    + glob.glob(os.path.join(clang_parent, "*.bzl"))
    + glob.glob(os.path.join(kdir, "build/kernel/kleaf/**/*.bzl"), recursive=True)
    + glob.glob(os.path.join(kdir, "build/kernel/kleaf/**/BUILD.bazel"), recursive=True)
)
for bzl in targets:
    if not os.path.isfile(bzl):
        continue
    with open(bzl, "r", encoding="utf-8") as f:
        orig = f.read()
    t = orig
    if res_ver:
        t = re.sub(r'(lib/clang/)[0-9]+(?:\.[0-9]+)*', rf'\g<1>{res_ver}', t)
        t = re.sub(r'("clang_version"\s*:\s*")[0-9]+(?:\.[0-9]+)*(")', rf'\g<1>{res_ver}\g<2>', t)
        t = re.sub(r'(CLANG_VERSION\s*=\s*")[0-9]+(?:\.[0-9]+)*(")', rf'\g<1>{res_ver}\g<2>', t)
    if bzl == os.path.join(clang_parent, clang_rev, "BUILD.bazel") and '"include/**"' not in t:
        t, n = re.subn(
            r'(\bname\s*=\s*)(["\'])includes\2',
            r'\1\2orig_includes\2',
            t,
            count=1,
        )
        if n > 0:
            t += '\nfilegroup(\n    name = "includes",\n    srcs = [":orig_includes"] + glob(["include/**"]),\n    visibility = ["//visibility:public"],\n)\n'
        else:
            t += '\nfilegroup(\n    name = "includes",\n    srcs = glob(["include/**", "lib/clang/*/include/**"]),\n    visibility = ["//visibility:public"],\n)\n'
    if t != orig:
        with open(bzl, "w", encoding="utf-8") as f:
            f.write(t)
        print(f"Patched clang toolchain metadata in {os.path.relpath(bzl, kdir)}")
PY
}

setup_aosp_clang22() {
  log "Setting up Clang 22 only (${CLANG_REV})"

  local clang_parent="${KERNEL_DIR}/prebuilts/clang/host/linux-x86"
  mkdir -p "$clang_parent"

  local clang22_dest="${clang_parent}/${CLANG_REV}"
  local aosp_clang_dir="${WORKSPACE}/aosp-clang22"

  if [[ ! -f "${clang22_dest}/include/c++/v1/filesystem" || ! -x "${clang22_dest}/bin/clang++" ]]; then
    rm -rf "$aosp_clang_dir"

    git clone --depth=1 --sparse \
      https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86 \
      "$aosp_clang_dir" \
      || die "gagal clone AOSP prebuilts clang"

    git -C "$aosp_clang_dir" sparse-checkout set --cone "$CLANG_REV" \
      || die "gagal checkout ${CLANG_REV}"

    local clang22_src="${aosp_clang_dir}/${CLANG_REV}"
    [[ -x "${clang22_src}/bin/clang++" ]] || die "binary clang++ ${CLANG_REV} tidak ditemukan"
    [[ -f "${clang22_src}/include/c++/v1/filesystem" ]] || die "header <filesystem> tidak ditemukan di ${CLANG_REV}"

    rm -rf "$clang22_dest"
    mkdir -p "$clang22_dest"
    cp -a "${clang22_src}/." "${clang22_dest}/"
    rm -rf "$aosp_clang_dir"
  fi

  [[ -f "${clang22_dest}/include/c++/v1/filesystem" ]] || die "header <filesystem> tidak ada di ${clang22_dest}"

  _patch_kleaf_clang_version

  export PATH="${clang22_dest}/bin:${PATH}"
  export LLVM=1 CC="clang" CXX="clang++" HOSTCC="clang" HOSTCXX="clang++"

  "${clang22_dest}/bin/clang++" --version | head -n2
}

# ---------------------------------------------------------------------------
# Stage: build metadata (timestamp, branding tag, output file name)
# ---------------------------------------------------------------------------

set_build_timestamp() {
  log "Setting build timestamp / branding tag"

  BUILD_EPOCH=$(date -u +%s)
  export SOURCE_DATE_EPOCH="$BUILD_EPOCH"

  export KBUILD_BUILD_TIMESTAMP
  KBUILD_BUILD_TIMESTAMP=$(date -u -d "@${BUILD_EPOCH}" '+%a %b %d %H:%M:%S UTC %Y')

  export GIT_COMMITTER_DATE GIT_AUTHOR_DATE
  GIT_COMMITTER_DATE=$(date -u -d "@${BUILD_EPOCH}" '+%Y-%m-%dT%H:%M:%SZ')
  GIT_AUTHOR_DATE="$GIT_COMMITTER_DATE"

  if [[ -n "$KERNEL_NAME_OVERRIDE" ]]; then
    KERNEL_NAME_TAG=$(echo "$KERNEL_NAME_OVERRIDE" | sed 's/[^A-Za-z0-9._-]/-/g')
  elif [[ "$TARGET" == "6.12" ]]; then
    KERNEL_NAME_TAG="Cressylic"
  else
    KERNEL_NAME_TAG="Cressylic"
  fi

  echo "Kernel branding tag: $KERNEL_NAME_TAG"
}

extract_sublevel_and_name() {
  log "Extracting sublevel / composing file name"

  SUBLEVEL="$MANIFEST_SUBLEVEL"
  if [[ -f "${KERNEL_DIR}/common/Makefile" ]]; then
    local extracted
    extracted=$(grep '^SUBLEVEL = ' "${KERNEL_DIR}/common/Makefile" | awk '{print $3}')
    [[ -n "$extracted" ]] && SUBLEVEL="$extracted"
  fi

  local stamp label
  stamp=$(date -u -d "@${BUILD_EPOCH}" '+%Y%m%d-%H%M')
  label="${KERNEL_VERSION}.${SUBLEVEL}"

  FILE_NAME="AK3-${label}-${KERNEL_NAME_TAG}-${stamp}"
  echo "File name: $FILE_NAME"
}

# ---------------------------------------------------------------------------
# Stage: toolchain / Makefile fixes
# ---------------------------------------------------------------------------

apply_kernel_fixes() {
  log "Applying kernel fixes"
  cd "${KERNEL_DIR}/common"

  if [[ -f "kernel/trace/trace_probe.c" ]]; then
    sed -i 's/const struct btf_param \*params;/const struct btf_param *params = NULL;/' "kernel/trace/trace_probe.c"
  fi

  local glibc_version
  glibc_version="$(ldd --version 2>/dev/null | head -n1 | awk '{print $NF}')"

  if [[ "$(printf '%s\n' "2.38" "$glibc_version" | sort -V | head -n1)" != "2.38" ]]; then
    echo "GLIBC ${glibc_version} < 2.38, skipping resolve_btfids Makefile fix"
    return
  fi

  echo "GLIBC ${glibc_version} >= 2.38, checking resolve_btfids Makefile..."
  local target="tools/bpf/resolve_btfids/Makefile"

  if grep -q '$(Q)$(MAKE) -C $(SUBCMD_SRC) OUTPUT=$(abspath $(dir $@))/ $(abspath $@)' "$target"; then
    sed -i '/\$(Q)\$(MAKE) -C \$(SUBCMD_SRC) OUTPUT=\$(abspath \$(dir \$@))\/ \$(abspath \$@)/s//$(Q)$(MAKE) -C $(SUBCMD_SRC) EXTRA_CFLAGS="$(CFLAGS)" OUTPUT=$(abspath $(dir $@))\/ $(abspath $@)/' "$target"
    echo "  -> Makefile EXTRA_CFLAGS fix applied"
  else
    echo "  -> pattern not found / already fixed, skipping"
  fi
}

# ---------------------------------------------------------------------------
# Stage: KernelSU-Next
# ---------------------------------------------------------------------------

_ksu_checkout_branch() {
  local ksu_repo="https://github.com/KernelSU-Next/KernelSU-Next.git"
  local ksu_input="${KSU_BRANCH:-next}"

  [[ -z "$KSU_BRANCH" || "$KSU_BRANCH" == "next" ]] && return

  git -C KernelSU-Next/kernel fetch --depth=50 origin "$ksu_input"
  if git ls-remote --heads "$ksu_repo" "$ksu_input" | grep -q .; then
    git -C KernelSU-Next/kernel checkout "origin/${ksu_input}"
  else
    git -C KernelSU-Next/kernel checkout "$ksu_input"
  fi
}

_ksu_stamp_version() {
  local commits_count base_version=30000
  commits_count=$(git rev-list --count HEAD)
  KSU_VERSION=$((commits_count + base_version))
  sed -i "s/^KSU_VERSION_FALLBACK := 1$/KSU_VERSION_FALLBACK := ${KSU_VERSION}/" Kbuild

  KSU_GIT_TAG="$(git describe --tags --abbrev=0 2>/dev/null || echo v0.0.1)"
  sed -i "s/^KSU_VERSION_TAG_FALLBACK := v0.0.1$/KSU_VERSION_TAG_FALLBACK := ${KSU_GIT_TAG}/" Kbuild
}

_ksu_apply_more_managers() {
  log "Applying more managers support to KernelSU-Next"

  local ksu_kernel_dir=""
  local dir_candidate
  for dir_candidate in \
    "${KERNEL_DIR}/KernelSU-Next/kernel" \
    "${KERNEL_DIR}/common/drivers/kernelsu/kernel" \
    "${KERNEL_DIR}/common/drivers/kernelsu"; do
    if [[ -d "$dir_candidate" ]]; then
      ksu_kernel_dir="$dir_candidate"
      break
    fi
  done

  [[ -n "$ksu_kernel_dir" ]] || die "KernelSU-Next kernel directory not found"

  local target_file
  target_file="$(grep -rl 'KSU_NEXT_MANAGER_LIST' "$ksu_kernel_dir" 2>/dev/null | head -n1 || true)"

  if [[ -z "$target_file" ]]; then
    warn "KSU_NEXT_MANAGER_LIST not found in ${ksu_kernel_dir}; skipping"
    return 0
  fi

  local mambosu_entry="${MAMBOSU_ENTRY:-0x110af1d:a9462b8b98ea1ca7901b0cbdcebfaa35f0aa95e51b01d66e6b6d2c81b97746d8}"
  local extra_managers="0x375:484fcba6e6c43b1fb09700633bf2fb4758f13cb0b2f4457b80d075084b26c588,0x384:a9462b8b98ea1ca7901b0cbdcebfaa35f0aa95e51b01d66e6b6d2c81b97746d8,0x396:f415f4ed9435427e1fdf7f1fccd4dbc07b3d6b8751e4dbcec6f19671f427870b,0x381:52d52d8c8bfbe53dc2b6ff1c613184e2c03013e090fe8905d8e3d5dc2658c2e4,0x377:d3469712b6214462764a1d8d3e5cbe1d6819a0b629791b9f4101867821f1df64,0x35c:947ae944f3de4ed4c21a7e4f7953ecf351bfa2b36239da37a34111ad29993eef,0x385:2b8a1087ec94d19ed3c0aa468fb6dcc3e0af5ea0d683bd64da20051847184e8e,0x2cc:2d89b50aaf1db013c2b6738f973f48b62ea21a3a8d7216bfec3521065d448458,${mambosu_entry}"

  MAMBOSU_ENTRY="$mambosu_entry" EXTRA_MANAGERS="$extra_managers" TARGET_FILE="$target_file" python3 - <<'PY'
import os, re, sys

path = os.environ["TARGET_FILE"]
mambosu = os.environ["MAMBOSU_ENTRY"].strip()
extra = os.environ["EXTRA_MANAGERS"]

if not re.fullmatch(r"0x[0-9a-fA-F]+:[0-9a-fA-F]{64}", mambosu):
    print(f"Invalid MAMBOSU_ENTRY format: {mambosu}", file=sys.stderr)
    sys.exit(1)

with open(path, "r", encoding="utf-8") as f:
    content = f.read()

def append_entry(match):
    line = match.group(0)
    to_add = [item.strip() for item in extra.split(",") if item.strip() and item.strip() not in line]
    if not to_add:
        return line
    return line.rstrip() + "," + ",".join(to_add)

new_content, count = re.subn(
    r"^KSU_NEXT_MANAGER_LIST\s*:=\s*.+$",
    append_entry,
    content,
    flags=re.M,
)

if count == 0:
    sys.exit(0)

with open(path, "w", encoding="utf-8") as f:
    f.write(new_content)
print(f"Updated KSU_NEXT_MANAGER_LIST in {path}")
PY
}

_ksu_fix_selinux_hide_linkage() {
  local patch_file="${PATCH_DIR}/kernelsu-static.patch"
  [[ -f "$patch_file" ]] || die "${patch_file} not found"

  local hide_file="${KERNEL_DIR}/common/drivers/kernelsu/feature/selinux_hide.c"
  if [[ ! -f "$hide_file" ]]; then
    hide_file="${KERNEL_DIR}/KernelSU-Next/kernel/feature/selinux_hide.c"
  fi
  [[ -f "$hide_file" ]] || die "selinux_hide.c not found in any known location"

  local rel_path="${hide_file#"${KERNEL_DIR}"/}"
  log "Checking selinux_hide.c static-linkage patch state (${rel_path})"

  if grep -q '^static int security_context_to_sid_with_policy' "$hide_file"; then
    echo "selinux_hide.c already has the static-linkage fix upstream — skipping patch"
    return 0
  fi

  local dry_run_output
  if dry_run_output=$(patch -p0 --forward --dry-run "$hide_file" < "$patch_file" 2>&1); then
    log "Applying kernelsu-static.patch to ${rel_path}"
    patch -p0 --forward "$hide_file" < "$patch_file"
  elif grep -q "Reversed (or previously applied)" <<<"$dry_run_output"; then
    echo "selinux_hide.c already has the static-linkage fix upstream — skipping patch"
  else
    echo "$dry_run_output" >&2
    die "kernelsu-static.patch failed to apply to ${rel_path}"
  fi
}

_ksu_fix_sus_path_uid_filter() {
  local hdr="common/include/linux/susfs.h"
  local tracker="KernelSU-Next/kernel/manager/throne_tracker.h"
  local dispatch="KernelSU-Next/kernel/supercall/dispatch.c"

  [[ -f "$hdr" ]] || die "${hdr} not found"
  if grep -q 'susfs_parse_sus_path_app_strings' "$hdr"; then
    echo "kernel SUSFS has sus_path_uid_filter, nothing to remove"
    return 0
  fi

  log "Removing sus_path_uid_filter calls (not in kernel SUSFS)"
  sed -i '/susfs_parse_sus_path_app_strings();/d' "$tracker"
  sed -i '/case CMD_SUSFS_SET_SUS_PATH_UID_FILTER:/,/return 0;/d' "$dispatch"

  ! grep -qE 'susfs_parse_sus_path_app_strings|susfs_set_sus_path_uid_filter' "$tracker" "$dispatch" \
    || die "failed to remove sus_path_uid_filter calls"
}

setup_kernelsu() {
  cd "$KERNEL_DIR"

  if (( SUSFS )); then
    local ksu_fork="https://github.com/pershoot/KernelSU-Next.git"
    local ksu_fork_ref="${KSU_BRANCH:-dev-susfs}"
    log "Setting up KernelSU-Next (pershoot fork @ ${ksu_fork_ref}, SUSFS)"
    rm -rf KernelSU-Next
    git clone --branch "$ksu_fork_ref" "$ksu_fork" KernelSU-Next \
      || die "gagal clone ${ksu_fork} (${ksu_fork_ref})"
    curl -LSs "https://raw.githubusercontent.com/pershoot/KernelSU-Next/${ksu_fork_ref}/kernel/setup.sh" | bash -s "$ksu_fork_ref"
  else
    log "Setting up KernelSU-Next (official next)"
    curl -LSs "https://raw.githubusercontent.com/KernelSU-Next/KernelSU-Next/next/kernel/setup.sh" | bash -s next
    _ksu_checkout_branch
  fi

  (cd KernelSU-Next/kernel && _ksu_stamp_version)
  _ksu_apply_more_managers

  if (( SUSFS )); then
    _ksu_fix_sus_path_uid_filter
  fi

  bash "${GITHUB_WORKSPACE:-$PWD}/patches/ksu-fix-sched.sh" "${KERNEL_DIR}"

  if (( SUSFS )); then
    ( _ksu_fix_selinux_hide_linkage ) || warn "kernelsu-static.patch dilewati untuk fork SUSFS"
  else
    _ksu_fix_selinux_hide_linkage
  fi

  apply_kconfig "CONFIG_KSU=y"
  echo "KSU version: $KSU_VERSION (tag: $KSU_GIT_TAG)"
}

# ---------------------------------------------------------------------------
# Stage: Baseband Guard
# ---------------------------------------------------------------------------

setup_bbg() {
  log "Setting up Baseband Guard"
  cd "$KERNEL_DIR"

  wget -O- https://github.com/vc-teahouse/Baseband-guard/raw/main/setup.sh | bash

  sed -i '/^config LSM$/,/^help$/{ /^[[:space:]]*default/ { /baseband_guard/! s/selinux/selinux,baseband_guard/ } }' \
    common/security/Kconfig

  grep -q "baseband_guard" common/security/Kconfig \
    || die "baseband_guard not found in common/security/Kconfig"

  apply_kconfig "CONFIG_BBG=y"
}

# ---------------------------------------------------------------------------
# Stage: networking configs
# ---------------------------------------------------------------------------

setup_networking() {
  log "Setting up networking configs"

  apply_kconfig "$(cat <<'EOF'
CONFIG_IP_SET=y
CONFIG_IP_SET_MAX=65534
CONFIG_IP_SET_BITMAP_IP=y
CONFIG_IP_SET_BITMAP_IPMAC=y
CONFIG_IP_SET_BITMAP_PORT=y
CONFIG_IP_SET_HASH_IP=y
CONFIG_IP_SET_HASH_IPMARK=y
CONFIG_IP_SET_HASH_IPPORT=y
CONFIG_IP_SET_HASH_IPPORTIP=y
CONFIG_IP_SET_HASH_IPPORTNET=y
CONFIG_IP_SET_HASH_IPMAC=y
CONFIG_IP_SET_HASH_MAC=y
CONFIG_IP_SET_HASH_NETPORTNET=y
CONFIG_IP_SET_HASH_NET=y
CONFIG_IP_SET_HASH_NETNET=y
CONFIG_IP_SET_HASH_NETPORT=y
CONFIG_IP_SET_HASH_NETIFACE=y
CONFIG_IP_SET_LIST_SET=y
CONFIG_NETFILTER_XT_MATCH_ADDRTYPE=y
CONFIG_NETFILTER_XT_SET=y
CONFIG_NETFILTER_XT_TARGET_LOG=y
CONFIG_NETFILTER_XT_MATCH_RECENT=y
CONFIG_IP6_NF_NAT=y
CONFIG_IP6_NF_TARGET_MASQUERADE=y
CONFIG_TCP_CONG_ADVANCED=y
CONFIG_TCP_CONG_BBR=y
CONFIG_TCP_CONG_CUBIC=y
CONFIG_TCP_CONG_BIC=y
CONFIG_TCP_CONG_WESTWOOD=y
CONFIG_TCP_CONG_HTCP=y
CONFIG_DEFAULT_BBR=y
CONFIG_DEFAULT_TCP_CONG="bbr"
CONFIG_NET_SCH_FQ=y
CONFIG_NET_SCH_FQ_CODEL=y
CONFIG_NET_SCH_CAKE=y
CONFIG_NET_ACT_CONNMARK=y
CONFIG_IP_NF_TARGET_TTL=y
CONFIG_IP6_NF_TARGET_HL=y
CONFIG_IP6_NF_MATCH_HL=y
CONFIG_WIREGUARD=y
CONFIG_CIFS=y
CONFIG_NETWORK_FILESYSTEMS=y
CONFIG_NETFS_SUPPORT=y
CONFIG_KEYS=y
CONFIG_CIFS_XATTR=y
CONFIG_CIFS_POSIX=y
EOF
)"

  cd "${KERNEL_DIR}/common"
  sed -i '/"fs\/netfs\/netfs\.ko",/d' modules.bzl
}

# ---------------------------------------------------------------------------
# Stage: DroidSpaces-OSS
# ---------------------------------------------------------------------------

setup_droidspaces() {
  log "Setting up DroidSpaces-OSS"
  cd "$WORKSPACE"
  rm -rf Droidspaces-OSS
  git clone --depth=1 https://github.com/ravindu644/Droidspaces-OSS.git

  cd "${KERNEL_DIR}/common"
  cp "${WORKSPACE}/Droidspaces-OSS/Documentation/resources/kernel-patches/GKI/kernel-6.12/001.GKI-6.12-or-above-fix_sysvipc_kabi.patch" ./
  patch -p1 < 001.GKI-6.12-or-above-fix_sysvipc_kabi.patch

  {
    echo
    echo 'EXPORT_SYMBOL_GPL(put_ipc_ns);'
  } >> "${KERNEL_DIR}/common/ipc/namespace.c"

  {
    echo
    echo 'EXPORT_SYMBOL_GPL(init_ipc_ns);'
  } >> "${KERNEL_DIR}/common/ipc/msgutil.c"

  apply_kconfig "$(cat <<'EOF'
CONFIG_PID_NS=y
CONFIG_SYSVIPC=y
CONFIG_POSIX_MQUEUE=y
CONFIG_IPC_NS=y
CONFIG_DEVTMPFS=y
CONFIG_BINFMT_MISC=y
CONFIG_BINFMT_SCRIPT=y
CONFIG_BINFMT_ELF=y
CONFIG_USER_NS=y
EOF
)"
}

# ---------------------------------------------------------------------------
# Stage: NTSync
# ---------------------------------------------------------------------------

setup_ntsync() {
  log "Applying NTSync patches"
  cd "${KERNEL_DIR}/common"

  echo "Removing pre-existing ntsync files for android16-6.12"
  rm -f include/uapi/linux/ntsync.h
  rm -f drivers/misc/ntsync.c

  patch -p1 < "${WORKSPACE}/kernel_patches/common/ntsync/ntsync_compat_${VERSION}.patch"
  patch -p1 < "${WORKSPACE}/kernel_patches/common/ntsync/ntsync_base.patch"

  apply_kconfig "CONFIG_NTSYNC=y"
}

# ---------------------------------------------------------------------------
# Stage: SUSFS (opsional, --susfs, hanya target 6.12)
# ---------------------------------------------------------------------------

setup_susfs() {
  (( SUSFS )) || return 0
  [[ "$TARGET" == "6.12" || "$TARGET" == "6.12-susfs" ]] || die "--susfs hanya didukung untuk --target 6.12 (patch gki-android16-6.12)"

  local sdir="${PATCH_DIR}/susfs"
  [[ -f "${sdir}/apply-susfs.sh" ]] || die "${sdir}/apply-susfs.sh tidak ditemukan"

  log "Applying SUSFS (gki-android16-6.12)"
  bash "${sdir}/apply-susfs.sh" "${KERNEL_DIR}/common" \
    || die "SUSFS gagal dipasang (patch tidak cocok dengan source kernel)"

  FILE_NAME="${FILE_NAME}-susfs"
  KERNEL_NAME_TAG="${KERNEL_NAME_TAG}-susfs"

  local cfgs
  cfgs="$(grep -RhoE '^config KSU_SUSFS[A-Z0-9_]*' \
            "${KERNEL_DIR}/common" "${KERNEL_DIR}/KernelSU-Next" \
            --include='Kconfig*' 2>/dev/null \
          | awk '{print "CONFIG_"$2"=y"}' | sort -u || true)"
  if [[ -n "$cfgs" ]]; then
    echo "SUSFS kconfig:"; echo "$cfgs"
    apply_kconfig "$cfgs"
  else
    warn "Tidak ada symbol KSU_SUSFS* di Kconfig; SUSFS terpasang tanpa config tambahan"
  fi
}

# ---------------------------------------------------------------------------
# Stage: misc patches (ptrace, unicode, extra kconfig)
# ---------------------------------------------------------------------------

_kernel_version_le() {
  [[ "$(printf '%s\n' "$KERNEL_VERSION" "$1" | sort -V | head -n1)" == "$KERNEL_VERSION" ]]
}

apply_ptrace_patch() {
  log "Checking ptrace patch (kernel ${KERNEL_VERSION})"
  if _kernel_version_le "5.16"; then
    cd "${KERNEL_DIR}/common"
    patch -p1 -F3 < "${WORKSPACE}/kernel_patches/gki_ptrace.patch"
  else
    echo "Kernel >= 5.16, skipping ptrace patch"
  fi
}

apply_unicode_fix() {
  log "Applying unicode fix patch"
  cd "${KERNEL_DIR}/common"
  if _kernel_version_le "5.16"; then
    patch -p1 --forward < "${WORKSPACE}/kernel_patches/common/unicode_bypass_fix_6.1-.patch"
  else
    patch -p1 --forward < "${WORKSPACE}/kernel_patches/common/unicode_bypass_fix_6.1+.patch"
  fi
}

setup_misc_and_btf() {
  log "Setting up misc kernel configs"
  apply_kconfig "$(cat <<'EOF'
CONFIG_OVERLAY_FS=y
CONFIG_TMPFS_XATTR=y
CONFIG_TMPFS_POSIX_ACL=y
CONFIG_KALLSYMS=y
CONFIG_KALLSYMS_ALL=y
CONFIG_BPF_EVENTS=y
CONFIG_KPROBE_EVENTS=y
CONFIG_UPROBES=y
CONFIG_UPROBE_EVENTS=y
CONFIG_FUSE_BPF=y
CONFIG_DEBUG_INFO_BTF=y
CONFIG_RUST=n
CONFIG_WERROR=n
CONFIG_LRU_GEN=y
CONFIG_LRU_GEN_ENABLED=y
CONFIG_LRU_GEN_STATS=n
CONFIG_HZ_250=n
CONFIG_HZ_300=y
CONFIG_HZ=300
CONFIG_CRYPTO_LZ4=y
CONFIG_ZRAM_DEF_COMP_LZ4=y
CONFIG_LTO_NONE=n
CONFIG_LTO_CLANG_THIN=y
CONFIG_LTO_CLANG_FULL=n
CONFIG_UBSAN_TRAP=n
CONFIG_SCHED_DEBUG=n
CONFIG_SCHEDSTATS=n
CONFIG_SLUB_DEBUG=n
EOF
)"

  cd "${KERNEL_DIR}/common"
  sed -i '/rust_binder/d' modules.bzl BUILD.bazel android/* 2>/dev/null || true
}

setup_performance() {
  local perf_script="${PATCH_DIR}/perf_compat.py"
  [[ -f "$perf_script" ]] || return 0

  log "Applying performance compatibility patches"
  python3 "$perf_script" "${KERNEL_DIR}/common"
}

# ---------------------------------------------------------------------------
# Stage: branding, protected exports, dirty flag
# ---------------------------------------------------------------------------

apply_kernel_branding() {
  log "Applying kernel branding: $KERNEL_NAME_TAG"
  cd "${KERNEL_DIR}/common"

  local kernel_string="${KERNEL_VERSION}.${SUBLEVEL}"
  sed -i '$d' scripts/setlocalversion
  echo "echo \"${kernel_string}-${KERNEL_NAME_TAG}-${ANDROID_VERSION}\"" >> scripts/setlocalversion
  chmod +x scripts/setlocalversion
}

remove_protected_exports() {
  cd "$KERNEL_DIR"

  if [[ -f "build/build.sh" ]]; then
    echo "Legacy build system detected, skipping protected-exports removal"
    return
  fi

  log "Removing protected exports (Bazel)"
  rm -rf common/android/abi_gki_protected_exports_*

  if grep -q '"protected_exports_list"[[:space:]]*:[[:space:]]*"android/abi_gki_protected_exports_aarch64"' common/BUILD.bazel; then
    perl -pi -e 's/^\s*"protected_exports_list"\s*:\s*"android\/abi_gki_protected_exports_aarch64",\s*$//;' common/BUILD.bazel
  fi

  if grep -q '^protected_modules = ' common/modules.bzl; then
    sed -i 's/protected_modules = \[.*\]/protected_modules = []/' common/modules.bzl
  fi

  if grep -q 'protected_module_names_list' common/BUILD.bazel; then
    perl -pi -e 's/^\s*protected_module_names_list\s*=\s*":gki_(?:aarch64|x86_64)_protected_module_names",\s*$//;' common/BUILD.bazel
  fi

  if grep -q 'kmi_symbol_list_strict_mode' common/BUILD.bazel; then
    sed -i 's/kmi_symbol_list_strict_mode = True/kmi_symbol_list_strict_mode = False/g' common/BUILD.bazel
  fi
}

clean_kernel_flags() {
  log "Cleaning dirty flags"
  cd "$KERNEL_DIR"

  if [[ -f "build/build.sh" ]]; then
    sed -i 's/-dirty//' common/scripts/setlocalversion
  else
    sed -i "/stable_scmversion_cmd/s/-maybe-dirty//g" build/kernel/kleaf/impl/stamp.bzl
    sed -i 's/-dirty//' common/scripts/setlocalversion
  fi

  cd "${KERNEL_DIR}/common"
  git add -A
  git -c user.name="$BOT_NAME" -c user.email="$BOT_EMAIL" \
    commit -m "cressylic: clean dirty flag" --quiet || true
}

# ---------------------------------------------------------------------------
# Stage: build
# ---------------------------------------------------------------------------

_apply_bypass_patch() {
  local target_file="common/kernel/module/version.c"
  sed -i '/bad_version:/{:a;n;/return 0;/{s/return 0;/return 1;/;b};ba}' "$target_file"
  grep -A5 "bad_version:" "$target_file" | grep -q "return 1;" \
    || die "bypass patch failed on $target_file"
}

_disable_defconfig_check() {
  [[ -f "./common/build.config.gki" ]] && sed -i 's/check_defconfig//' ./common/build.config.gki

  if grep -q 'name = "kernel_aarch64"' common/BUILD.bazel; then
    sed -i '/check_defconfig =/d' common/BUILD.bazel
    sed -i '/name = "kernel_aarch64",/a\    check_defconfig = "disabled",' common/BUILD.bazel
  fi
}

_run_legacy_build() {
  BUILD_GKI_ARTIFACTS="" \
  BUILD_GKI_CERTIFICATION_TOOLS=0 \
  BUILD_SYSTEM_DLKM=0 \
  SKIP_VENDOR_BOOT=1 \
  SKIP_EXT_MODULES=1 \
  SKIP_CP_KERNEL_HDR=1 \
  OUT_DIR="$OUT_DIR" \
  LTO=thin \
  BUILD_CONFIG=common/build.config.gki.aarch64 \
  build/build.sh -j"$(nproc)" \
  CC="ccache clang" CXX="ccache clang++" HOSTCC="ccache clang" HOSTCXX="ccache clang++"
}

_run_bazel_build() {
  local clang_rel="prebuilts/clang/host/linux-x86/${CLANG_REV}"
  local cxx_inc="${clang_rel}/include/c++/v1"
  local extra_cxx_flags=(
    "--host_cxxopt=-D_LIBCPP_PROVIDES_DEFAULT_RUNE_TABLE"
    "--cxxopt=-D_LIBCPP_PROVIDES_DEFAULT_RUNE_TABLE"
  )

  local target_cfg_dir="${clang_rel}/include/x86_64-unknown-linux-musl/c++/v1"
  if [[ -d "${KERNEL_DIR}/${target_cfg_dir}" ]]; then
    extra_cxx_flags+=(
      "--host_cxxopt=-isystem" "--host_cxxopt=${target_cfg_dir}"
      "--cxxopt=-isystem" "--cxxopt=${target_cfg_dir}"
    )
  fi

  extra_cxx_flags+=(
    "--host_cxxopt=-isystem" "--host_cxxopt=${cxx_inc}"
    "--cxxopt=-isystem" "--cxxopt=${cxx_inc}"
  )

  tools/bazel \
    --host_jvm_args=-Xmx3g \
    build \
    --verbose_failures \
    --lto=thin \
    --local_ram_resources=11264 \
    --local_cpu_resources=4 \
    --config=stamp \
    --nokmi_symbol_list_strict_mode \
    "${extra_cxx_flags[@]}" \
    --disk_cache="${HOME}/.cache/bazel" \
    //common:kernel_aarch64/Image
}

_locate_built_image() {
  if [[ -f "bazel-bin/common/kernel_aarch64/Image" ]]; then
    echo "bazel-bin/common/kernel_aarch64/Image"
  elif [[ -f "${OUT_DIR}/dist/Image" ]]; then
    echo "${OUT_DIR}/dist/Image"
  else
    die "could not find built Image"
  fi
}

build_variant() {
  local bypass="$1"
  log "Building kernel (bypass=${bypass})"
  cd "$KERNEL_DIR"

  [[ "$bypass" == "true" ]] && _apply_bypass_patch
  _disable_defconfig_check

  if [[ -f "build/build.sh" ]]; then
    _run_legacy_build
  else
    _run_bazel_build
  fi

  local image_out
  image_out="$(_locate_built_image)"

  if [[ "$bypass" == "true" ]]; then
    cp "$image_out" "${AK3_DIR}/Bypass-Image"
    cp "${PATCH_DIR}/anykernel3-bypass.patch" "${AK3_DIR}/bypass.patch"
    (cd "$AK3_DIR" && patch -p1 < bypass.patch)
  else
    cp "$image_out" "${AK3_DIR}/Image"
    local built_banner
    built_banner="$(strings "${AK3_DIR}/Image" | grep -m1 'Linux version' || true)"
    echo "Built banner: ${built_banner}"
    [[ "$built_banner" == *"${CLANG_REV#clang-}"* ]] || die "Clang tidak berubah! Banner: ${built_banner}"
  fi
}

build_kernel() {
  touch "${WORKSPACE}/wild_gki.fragment"
  build_variant "false"
  build_variant "true"
}

# ---------------------------------------------------------------------------
# Stage: post-build (patch rejects, packaging)
# ---------------------------------------------------------------------------

scan_patch_rejects() {
  log "Scanning for .rej files"
  local rejects_dir="${WORKSPACE}/patch-rejects"
  mkdir -p "$rejects_dir"

  local rej_count=0 rej rel
  while IFS= read -r rej; do
    rel="${rej#"$KERNEL_DIR"/}"
    [[ "$(basename "$rel")" == "i2c-nomadik.c.rej" ]] && continue

    mkdir -p "$(dirname "${rejects_dir}/${rel}")"
    cp "$rej" "${rejects_dir}/${rel}"
    rej_count=$((rej_count + 1))
  done < <(find "$KERNEL_DIR" -type f -name '*.rej' 2>/dev/null || true)

  if (( rej_count > 0 )); then
    warn "${rej_count} patch reject(s) found — see ${rejects_dir}"
  else
    echo "No patch rejects."
    rmdir "$rejects_dir" 2>/dev/null || true
  fi
}

package_output() {
  log "Packaging AnyKernel3 as ${FILE_NAME}.zip"
  mkdir -p "${WORKSPACE}/out"

  local zip_path="${WORKSPACE}/out/${FILE_NAME}.zip"
  rm -f "$zip_path"
  ( cd "$AK3_DIR" && zip -r -q -9 "$zip_path" . -x '.git/*' )
  echo "Built: $zip_path"
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

main() {
  parse_args "$@"
  resolve_custom_branch

  echo "============================================================"
  echo " Cressylic Kernel build — target: ${TARGET} (${VERSION}, branch ${CUSTOM_BRANCH})"
  echo "============================================================"

  setup_build_environment
  download_kernel
  setup_aosp_clang22
  set_build_timestamp
  extract_sublevel_and_name
  apply_kernel_fixes
  setup_kernelsu
  setup_susfs
  _ksu_apply_more_managers
  setup_bbg
  setup_networking
  setup_droidspaces
  setup_ntsync
  apply_ptrace_patch
  apply_unicode_fix
  setup_misc_and_btf
  setup_performance
  apply_kernel_branding
  remove_protected_exports
  clean_kernel_flags
  scan_patch_rejects
  setup_aosp_clang22
  build_kernel
  package_output

  echo
  echo "============================================================"
  echo " Done. KSU=${KSU_VERSION:-N/A} (${KSU_GIT_TAG:-N/A})"
  echo " Output: ${WORKSPACE}/out/${FILE_NAME}.zip"
  echo "============================================================"
}

main "$@"
