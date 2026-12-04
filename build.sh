#!/usr/bin/env bash
#
# Kernel build script
# Builds a GKI 6.12 kernel (android16) with MamboSU (xxksu), Baseband Guard,
# DroidSpaces, NTSync and assorted config patches, then packages AnyKernel3.
#
# Usage: ./build.sh --target <6.12|6.12-susfs> [options]

set -euo pipefail

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

readonly CUSTOM_REPO="https://github.com/cressylic/Merge"
readonly ANDROID_VERSION="android16"
readonly KERNEL_VERSION="6.12"
readonly MANIFEST_SUBLEVEL="38"
readonly OS_PATCH_LEVEL="2025-09"
readonly VERSION="${ANDROID_VERSION}-${KERNEL_VERSION}"

readonly WORKSPACE="$(pwd)"
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PATCH_DIR="${SCRIPT_DIR}/patches"
readonly KERNEL_DIR="${WORKSPACE}/kernel"
readonly OUT_DIR="/home/runner/out"
readonly AK3_DIR="${WORKSPACE}/AnyKernel"

readonly BOT_NAME="cressylic-bot"
readonly BOT_EMAIL="cressylic-bot@users.noreply.github.com"

readonly FULL_LOG="/tmp/full-build.log"
readonly ERROR_TXT="${WORKSPACE}/out/build-errors.txt"
readonly ERROR_TXT_TMP="/tmp/build-errors.txt"

# ---------------------------------------------------------------------------
# Silent error log extractor on failure (no extra console output)
# ---------------------------------------------------------------------------

save_error_report_on_exit() {
  local exit_code=$?
  set +e

  if (( exit_code == 0 )); then
    rm -f "$ERROR_TXT" "$ERROR_TXT_TMP" "${WORKSPACE}/out/full-build.log"
    return 0
  fi

  [[ -f "$FULL_LOG" ]] || return 0
  mkdir -p "${WORKSPACE}/out"
  cp -f "$FULL_LOG" "${WORKSPACE}/out/full-build.log"

  python3 - "$FULL_LOG" "$ERROR_TXT" "$exit_code" << 'PY'
import re, sys

log_path, out_path, exit_code = sys.argv[1], sys.argv[2], sys.argv[3]
ansi_re = re.compile(r'\x1b\[[0-9;]*[A-Za-z]')

with open(log_path, 'r', encoding='utf-8', errors='replace') as f:
    raw_lines = [ansi_re.sub('', line.rstrip('\r\n')) for line in f]

patterns = re.compile(
    r'(\[fail\] build\.sh exited|'
    r'(^|[\s:])(fatal )?error:|'
    r'undefined reference to|'
    r'ld\.lld: error:|'
    r'FAILED:|'
    r'Hunk #\d+ FAILED|'
    r"can't find file to patch|"
    r'No such file or directory|'
    r'^ERROR: )',
    re.IGNORECASE
)

blocks = []
seen = set()
for i, line in enumerate(raw_lines):
    if patterns.search(line):
        if '0 errors generated' in line:
            continue
        if 'warning:' in line.lower() and 'error:' not in line.lower():
            continue
        start = max(0, i - 3)
        end = min(len(raw_lines), i + 6)
        chunk = '\n'.join(raw_lines[start:end])
        if chunk not in seen:
            seen.add(chunk)
            blocks.append(f"--- [Log baris ~{i+1}] ---\n{chunk}")

with open(out_path, 'w', encoding='utf-8') as out:
    out.write(f"=== AUTO ERROR REPORT (exit code: {exit_code}) ===\n")
    out.write(f"Total blok error terdeteksi: {len(blocks)}\n\n")
    if blocks:
        out.write('\n\n'.join(blocks) + '\n')
    else:
        out.write("=== 40 BARIS TERAKHIR LOG ===\n")
        out.write('\n'.join(raw_lines[-40:]) + '\n')
PY
  cp -f "$ERROR_TXT" "$ERROR_TXT_TMP" 2>/dev/null || true
}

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
  --ksu-branch <ref>       MamboSU / xxksu branch or ref (default: xxksu)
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
    CUSTOM_BRANCH="merge/6.12.120"
  else
    CUSTOM_BRANCH="merge/6.12.120-susfs24"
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
# Stage: Clang 20 (clang-r547379) only
# ---------------------------------------------------------------------------

setup_aosp_clang20() {
  log "Setting up Clang 20 only (clang-r547379)"

  local clang_parent="${KERNEL_DIR}/prebuilts/clang/host/linux-x86"
  mkdir -p "$clang_parent"

  local clang20_dest="${clang_parent}/clang-r547379"
  local aosp_clang_dir="${WORKSPACE}/aosp-clang20"

  if [[ ! -f "${clang20_dest}/include/c++/v1/filesystem" || ! -x "${clang20_dest}/bin/clang++" ]]; then
    rm -rf "$aosp_clang_dir"

    git clone --depth=1 --sparse \
      https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86 \
      "$aosp_clang_dir" \
      || die "gagal clone AOSP prebuilts clang"

    git -C "$aosp_clang_dir" sparse-checkout set --cone clang-r547379 \
      || die "gagal checkout clang-r547379"

    local clang20_src="${aosp_clang_dir}/clang-r547379"
    [[ -x "${clang20_src}/bin/clang++" ]] || die "binary clang++ r547379 tidak ditemukan"
    [[ -f "${clang20_src}/include/c++/v1/filesystem" ]] || die "header <filesystem> tidak ditemukan di clang-r547379"

    rm -rf "$clang20_dest"
    mkdir -p "$clang20_dest"
    cp -a "${clang20_src}/." "${clang20_dest}/"
    rm -rf "$aosp_clang_dir"
  fi

  [[ -f "${clang20_dest}/include/c++/v1/filesystem" ]] || die "header <filesystem> tidak ada di ${clang20_dest}"

  local d
  while IFS= read -r d; do
    [[ -n "$d" && "$d" != "$clang20_dest" ]] || continue
    echo "Redirecting ${d} -> clang-r547379 (Clang 20)"
    rm -rf "$d"
    ln -sfn "clang-r547379" "$d"
  done < <(find "$clang_parent" -maxdepth 1 -mindepth 1 -name 'clang-*' | sort -V || true)

  ln -sfn "clang-r547379" "${clang_parent}/clang-r536225"
  ln -sfn "clang-r547379" "${clang_parent}/clang-20"

  export PATH="${clang20_dest}/bin:${PATH}"
  export LLVM=1 CC="clang" CXX="clang++" HOSTCC="clang" HOSTCXX="clang++"

  "${clang20_dest}/bin/clang++" --version | head -n2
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
# Stage: complete 3-way merge & toolchain fixes
# ---------------------------------------------------------------------------

apply_kernel_fixes() {
  log "Applying kernel fixes"
  cd "${KERNEL_DIR}/common"

  if ! git rev-parse -q --verify "refs/tags/v6.12.120" >/dev/null 2>&1; then
    git remote remove linux-stable 2>/dev/null || true
    git remote add linux-stable https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git
    git fetch --no-tags --depth=1 linux-stable \
      "refs/tags/v6.12.38:refs/tags/v6.12.38" \
      "refs/tags/v6.12.119:refs/tags/v6.12.119" \
      "refs/tags/v6.12.120:refs/tags/v6.12.120"
  fi

  if ! git rev-parse -q --verify "refs/tags/aosp-gki-base" >/dev/null 2>&1; then
    local gki_branch="${ANDROID_VERSION}-${KERNEL_VERSION}-${OS_PATCH_LEVEL}"
    git fetch --no-tags --depth=1 https://android.googlesource.com/kernel/common \
      "refs/heads/deprecated/${gki_branch}:refs/tags/aosp-gki-base" 2>/dev/null \
    || git fetch --no-tags --depth=1 https://android.googlesource.com/kernel/common \
      "refs/heads/${gki_branch}:refs/tags/aosp-gki-base" 2>/dev/null \
    || true
  fi

  python3 - << 'PY'
import os, re, subprocess, sys

def git_blob(rev_path):
    return subprocess.check_output(["git", "cat-file", "blob", rev_path])

def git_exists(rev_path):
    return subprocess.run(
        ["git", "cat-file", "-e", rev_path],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
    ).returncode == 0

PURE_120_FILES = [
    "fs/afs/rxrpc.c",
    "fs/btrfs/zoned.c",
    "fs/fs-writeback.c",
    "fs/userfaultfd.c",
    "include/linux/backing-dev-defs.h",
    "include/linux/bpf_verifier.h",
    "include/linux/io_uring.h",
    "include/linux/io_uring_types.h",
    "include/linux/userfaultfd_k.h",
    "include/trace/events/io_uring.h",
    "include/uapi/linux/io_uring.h",
    "kernel/bpf/stackmap.c",
    "kernel/bpf/verifier.c",
    "mm/backing-dev.c",
    "tools/include/nolibc/types.h",
]

restored = 0
for path in PURE_120_FILES:
    rev = f"v6.12.120:{path}"
    if os.path.exists(path) and git_exists(rev):
        data = git_blob(rev)
        with open(path, "rb") as f:
            cur = f.read()
        if cur != data:
            with open(path, "wb") as f:
                f.write(data)
            restored += 1

io_uring_all = subprocess.check_output(
    ["git", "ls-tree", "-r", "--name-only", "v6.12.120", "--", "io_uring/"],
    text=True
).splitlines()
for path in io_uring_all:
    path = path.strip()
    if not path:
        continue
    rev = f"v6.12.120:{path}"
    if git_exists(rev):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        data = git_blob(rev)
        cur = open(path, "rb").read() if os.path.exists(path) else b""
        if cur != data:
            with open(path, "wb") as f:
                f.write(data)
            restored += 1

print(f"  -> Restored {restored} pure-upstream v6.12.120 files cleanly")

SKIP_120_DIFF_FILES = {
    "drivers/usb/dwc3/gadget.c",
    "net/ipv4/inet_connection_sock.c",
}

def apply_120_incremental_diff(path, base_text):
    if path in SKIP_120_DIFF_FILES:
        return
    if git_exists(f"v6.12.119:{path}") and git_exists(f"v6.12.120:{path}"):
        diff_bytes = subprocess.check_output(
            ["git", "diff", "v6.12.119", "v6.12.120", "--", path]
        )
        if diff_bytes:
            res = subprocess.run(
                ["git", "apply", "--3way"],
                input=diff_bytes,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            with open(path, "r", encoding="utf-8", errors="replace") as f:
                post_text = f.read()
            if res.returncode != 0 or "<<<<<<<" in post_text:
                with open(path, "w", encoding="utf-8") as f:
                    f.write(base_text)

def resolve_on_gki_base(path):
    if not os.path.exists(path):
        return False
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        lines = f.readlines()
    if not any(l.startswith("<<<<<<<") for l in lines):
        return False
    out_lines = []
    state = "normal"
    for l in lines:
        if l.startswith("<<<<<<<"):
            state = "ours"
        elif l.startswith("=======") and state == "ours":
            state = "theirs"
        elif l.startswith(">>>>>>>") and state in ("ours", "theirs"):
            state = "normal"
        elif state in ("normal", "ours"):
            out_lines.append(l)
    ours_text = "".join(out_lines)
    with open(path, "w", encoding="utf-8") as f:
        f.write(ours_text)
    apply_120_incremental_diff(path, ours_text)
    return True

AOSP_GKI_RESTORE_FILES = [
    "drivers/usb/dwc3/gadget.c",
    "net/ipv4/inet_connection_sock.c",
]

restored_aosp = 0
for path in AOSP_GKI_RESTORE_FILES:
    if not os.path.exists(path):
        continue
    base_bytes = None
    for ref in (f"aosp-gki-base:{path}", f"v6.12.38:{path}"):
        if git_exists(ref):
            base_bytes = git_blob(ref)
            break
    if base_bytes is not None:
        base_text = base_bytes.decode("utf-8", "replace")
        with open(path, "w", encoding="utf-8") as f:
            f.write(base_text)
        apply_120_incremental_diff(path, base_text)
        restored_aosp += 1

if os.path.exists("net/ipv4/inet_connection_sock.c") and git_exists("v6.12.38:net/ipv4/inet_connection_sock.c"):
    icsk_txt = open("net/ipv4/inet_connection_sock.c", "r", encoding="utf-8", errors="replace").read()
    if "struct inet_bind2_bucket *tb2" not in icsk_txt:
        with open("net/ipv4/inet_connection_sock.c", "wb") as f:
            f.write(git_blob("v6.12.38:net/ipv4/inet_connection_sock.c"))

if os.path.exists("drivers/usb/dwc3/gadget.c") and git_exists("v6.12.38:drivers/usb/dwc3/gadget.c"):
    dwc_txt = open("drivers/usb/dwc3/gadget.c", "r", encoding="utf-8", errors="replace").read()
    if "err_state" in dwc_txt:
        with open("drivers/usb/dwc3/gadget.c", "wb") as f:
            f.write(git_blob("v6.12.38:drivers/usb/dwc3/gadget.c"))

if restored_aosp:
    print(f"  -> Restored {restored_aosp} pre-merged file(s) from GKI 6.12.38 base")

GKI_BASE_WITH_120_DIFF_FILES = [
    "block/blk-mq.c",
    "drivers/gpu/drm/panthor/panthor_gpu.c",
    "drivers/md/dm-integrity.c",
    "drivers/media/rc/rc-main.c",
    "drivers/net/ethernet/stmicro/stmmac/stmmac_main.c",
    "drivers/net/ppp/pppoe.c",
    "drivers/net/team/team_core.c",
    "drivers/net/wireless/ath/ath12k/mac.c",
    "drivers/net/wireless/mediatek/mt76/mt7925/mac.c",
    "drivers/net/wireless/mediatek/mt76/mt7996/regs.h",
    "drivers/net/wireless/realtek/rtl8xxxu/core.c",
    "drivers/nvme/host/tcp.c",
    "drivers/ptp/ptp_vclock.c",
    "drivers/usb/dwc3/gadget.c",
    "drivers/usb/host/xhci.c",
    "drivers/usb/typec/ucsi/ucsi.c",
    "drivers/vdpa/vdpa_sim/vdpa_sim.c",
    "drivers/vhost/scsi.c",
    "drivers/vhost/vdpa.c",
    "include/linux/ppp_channel.h",
    "include/net/gso.h",
    "net/bluetooth/hci_event.c",
    "net/bluetooth/hci_sync.c",
    "net/bluetooth/l2cap_core.c",
    "net/core/lwt_bpf.c",
    "net/ipv4/inet_connection_sock.c",
    "net/mac80211/link.c",
    "net/netfilter/nf_conntrack_helper.c",
    "net/netfilter/nf_flow_table_core.c",
    "net/netfilter/nf_tables_api.c",
    "net/netfilter/nft_ct.c",
    "net/rxrpc/sendmsg.c",
    "net/sched/act_ife.c",
    "net/tls/tls_sw.c",
    "net/unix/garbage.c",
    "net/wireless/nl80211.c",
    "sound/drivers/aloop.c",
]

resolved_gki_files = 0
for path in GKI_BASE_WITH_120_DIFF_FILES:
    if resolve_on_gki_base(path):
        resolved_gki_files += 1

if resolved_gki_files:
    print(f"  -> Resolved {resolved_gki_files} GKI-sensitive files on GKI 6.12.38 base")

nf_exp_h = "include/net/netfilter/nf_conntrack_expect.h"
if os.path.exists(nf_exp_h):
    with open(nf_exp_h, "r", encoding="utf-8", errors="replace") as f:
        nf_src = f.read()
    if "assign_helper" not in nf_src:
        new_nf_src, n_sub = re.subn(
            r'(^[ \t]*(?:const\s+)?struct\s+nf_conntrack_helper\s+(?:__rcu\s+)?\*helper;\s*\n)',
            r'\1\tconst struct nf_conntrack_helper __rcu *assign_helper;\n',
            nf_src,
            count=1,
            flags=re.MULTILINE,
        )
        if n_sub:
            with open(nf_exp_h, "w", encoding="utf-8") as f:
                f.write(new_nf_src)
            print("  -> Added assign_helper to struct nf_conntrack_expect")

blkmq_c = "block/blk-mq.c"
blkmq_h = "include/linux/blk-mq.h"
if os.path.exists(blkmq_c):
    has_tag_set_quiesce = False
    if os.path.exists(blkmq_h):
        bmq_h_src = open(blkmq_h, "r", encoding="utf-8", errors="replace").read()
        m_ts = re.search(r'struct\s+blk_mq_tag_set\s*\{.*?\};', bmq_h_src, flags=re.DOTALL)
        if m_ts and "quiesce_lock" in m_ts.group(0):
            has_tag_set_quiesce = True
    if not has_tag_set_quiesce:
        bmq_c_src = open(blkmq_c, "r", encoding="utf-8", errors="replace").read()
        new_bmq_c_src = re.sub(
            r'spin_(?:un)?lock(?:_irq(?:save|restore)?)?\s*\(\s*&[A-Za-z0-9_]+->quiesce_lock[^)]*\)',
            '(void)0',
            bmq_c_src,
        )
        if new_bmq_c_src != bmq_c_src:
            with open(blkmq_c, "w", encoding="utf-8") as f:
                f.write(new_bmq_c_src)
            print("  -> Neutralized unsupported set->quiesce_lock calls in block/blk-mq.c")

itw_c = "net/ipv4/inet_timewait_sock.c"
if os.path.exists(itw_c):
    with open(itw_c, "r", encoding="utf-8", errors="replace") as f:
        itw_src = f.read()
    orig_itw_src = itw_src
    if re.search(r'^[ \t]*const\s+struct\s+inet_connection_sock\s+\*icsk\s*=', itw_src, flags=re.MULTILINE) and \
       re.search(r'^[ \t]*struct\s+inet_connection_sock\s+\*icsk\s*=', itw_src, flags=re.MULTILINE):
        itw_src = re.sub(
            r'^[ \t]*const\s+struct\s+inet_connection_sock\s+\*icsk\s*=\s*inet_csk\(sk\);\s*\n',
            '',
            itw_src,
            count=1,
            flags=re.MULTILINE,
        )
    if len(re.findall(r'^[ \t]*const\s+struct\s+inet_sock\s+\*inet\s*=\s*inet_sk\(sk\);', itw_src, flags=re.MULTILINE)) > 1:
        itw_src = re.sub(
            r'^[ \t]*const\s+struct\s+inet_sock\s+\*inet\s*=\s*inet_sk\(sk\);\s*\n',
            '',
            itw_src,
            count=1,
            flags=re.MULTILINE,
        )
    if itw_src != orig_itw_src:
        with open(itw_c, "w", encoding="utf-8") as f:
            f.write(itw_src)
        print("  -> Removed duplicate icsk/inet declarations in net/ipv4/inet_timewait_sock.c")

gpiolib_c = "drivers/gpio/gpiolib.c"
if os.path.exists(gpiolib_c):
    with open(gpiolib_c, "r", encoding="utf-8", errors="replace") as f:
        gp_src = f.read()
    orig_gp_src = gp_src

    if git_exists("v6.12.120:drivers/gpio/gpiolib.c"):
        gp_120 = git_blob("v6.12.120:drivers/gpio/gpiolib.c").decode("utf-8", "replace")
        for helper_fn in ("gpio_set_open_drain_value_commit", "gpio_set_open_source_value_commit"):
            if re.search(rf'static\s+void\s+{helper_fn}\s*\(', gp_src):
                m_120 = re.search(
                    rf'static\s+int\s+{helper_fn}\s*\([^;{{}}]*?\)\s*\{{.*?\n\}}',
                    gp_120,
                    flags=re.DOTALL,
                )
                m_cur = re.search(
                    rf'static\s+void\s+{helper_fn}\s*\([^;{{}}]*?\)\s*\{{.*?\n\}}',
                    gp_src,
                    flags=re.DOTALL,
                )
                if m_120 and m_cur:
                    gp_src = gp_src[:m_cur.start()] + m_120.group(0) + gp_src[m_cur.end():]

    m_call = re.search(r'\bret\s*=\s*gpio_set_open_drain_value_commit\(', gp_src)
    if m_call:
        brace_open = gp_src.rfind("\n{\n", 0, m_call.start())
        fn_end = gp_src.find("\n}\n", m_call.end())
        if brace_open != -1 and fn_end != -1 and brace_open < m_call.start() < fn_end:
            prev_sep = max(gp_src.rfind("\n}\n", 0, brace_open), gp_src.rfind("\n\n", 0, brace_open))
            sig = gp_src[(prev_sep if prev_sep != -1 else 0):brace_open]
            body = gp_src[brace_open + 1:fn_end + 2]
            if not re.search(r'\bint\s+ret\b', body):
                body = "{\n\tint ret = 0;\n" + body[2:]
            if re.search(r'\bvoid\b', sig):
                body = re.sub(r'\breturn\s+ret\s*;', 'return;', body)
                body = re.sub(r'\breturn\s+0\s*;', 'return;', body)
            gp_src = gp_src[:brace_open + 1] + body + gp_src[fn_end + 2:]

    if gp_src != orig_gp_src:
        with open(gpiolib_c, "w", encoding="utf-8") as f:
            f.write(gp_src)
        print("  -> Fixed ret / open-drain commit handling in drivers/gpio/gpiolib.c")

bpf_h = "include/linux/bpf.h"
cap_h = "include/linux/capability.h"
if os.path.exists(bpf_h):
    with open(bpf_h, "r", encoding="utf-8", errors="replace") as f:
        bpf_src = f.read()
    cap_src = open(cap_h, "r", encoding="utf-8", errors="replace").read() if os.path.exists(cap_h) else ""
    if "bpf_net_capable" not in bpf_src and "bpf_net_capable" not in cap_src:
        net_cap_helper = (
            "\n#ifndef bpf_net_capable\n"
            "static inline bool bpf_net_capable(void)\n"
            "{\n"
            "\treturn capable(CAP_NET_ADMIN) || capable(CAP_SYS_ADMIN);\n"
            "}\n"
            "#endif\n"
        )
        if "#include <linux/capability.h>\n" in bpf_src:
            bpf_src = bpf_src.replace(
                "#include <linux/capability.h>\n",
                "#include <linux/capability.h>\n" + net_cap_helper,
                1,
            )
        elif "#endif /* _LINUX_BPF_H */" in bpf_src:
            bpf_src = bpf_src.replace(
                "#endif /* _LINUX_BPF_H */",
                net_cap_helper + "\n#endif /* _LINUX_BPF_H */",
                1,
            )
        with open(bpf_h, "w", encoding="utf-8") as f:
            f.write(bpf_src)
        print("  -> Added bpf_net_capable() compat helper to include/linux/bpf.h")

syscall_c = "kernel/bpf/syscall.c"
if os.path.exists(syscall_c):
    with open(syscall_c, "r", encoding="utf-8", errors="replace") as f:
        sc_src = f.read()
    new_sc_src = re.sub(
        r'\nstatic bool bpf_net_capable\(void\)\s*\{[^}]*\}\n',
        '\n',
        sc_src,
        count=1,
    )
    if new_sc_src != sc_src:
        with open(syscall_c, "w", encoding="utf-8") as f:
            f.write(new_sc_src)
        print("  -> Removed duplicate static bpf_net_capable() from kernel/bpf/syscall.c")

stackmap_c = "kernel/bpf/stackmap.c"
mmap_work_h = "kernel/bpf/mmap_unlock_work.h"
perf_h = "include/linux/perf_event.h"
if os.path.exists(stackmap_c) and os.path.exists(bpf_h):
    with open(stackmap_c, "r", encoding="utf-8", errors="replace") as f:
        sm_src = f.read()
    with open(bpf_h, "r", encoding="utf-8", errors="replace") as f:
        bpf_src = f.read()
    mw_src = open(mmap_work_h, "r", encoding="utf-8", errors="replace").read() if os.path.exists(mmap_work_h) else ""
    perf_src = open(perf_h, "r", encoding="utf-8", errors="replace").read() if os.path.exists(perf_h) else ""

    orig_sm_src = sm_src
    if "bpf_mmap_unlock_guard_get(" in sm_src and "bpf_mmap_unlock_guard_get" not in bpf_src and "bpf_mmap_unlock_guard_get" not in mw_src:
        if "bpf_mmap_unlock_get_irq_work" in bpf_src or "bpf_mmap_unlock_get_irq_work" in mw_src:
            guard_compat = (
                "\nstatic inline struct mmap_unlock_irq_work *bpf_mmap_unlock_guard_get(void)\n"
                "{\n"
                "\tstruct mmap_unlock_irq_work *work = NULL;\n\n"
                "\tbpf_mmap_unlock_get_irq_work(&work);\n"
                "\treturn work;\n"
                "}\n\n"
                "static inline void bpf_mmap_unlock_guard_put(struct mmap_unlock_irq_work *work)\n"
                "{\n"
                "\tif (work)\n"
                "\t\tirq_work_queue(&work->irq_work);\n"
                "}\n"
            )
        else:
            guard_compat = (
                "\nstatic inline struct mmap_unlock_irq_work *bpf_mmap_unlock_guard_get(void)\n"
                "{\n"
                "\treturn NULL;\n"
                "}\n\n"
                "static inline void bpf_mmap_unlock_guard_put(struct mmap_unlock_irq_work *work)\n"
                "{\n"
                "\t(void)work;\n"
                "}\n"
            )
        includes = list(re.finditer(r'^#include\s+[<"][^>"]+[>"]\s*$', sm_src, flags=re.MULTILINE))
        if includes:
            ins_pos = includes[-1].end()
            sm_src = sm_src[:ins_pos] + "\n" + guard_compat + sm_src[ins_pos:]
        else:
            sm_src = guard_compat + "\n" + sm_src

    if "u32 init_nr" in perf_src and "get_perf_callchain(regs, kernel," in sm_src:
        sm_src = sm_src.replace("get_perf_callchain(regs, kernel,", "get_perf_callchain(regs, 0, kernel,")

    if sm_src != orig_sm_src:
        with open(stackmap_c, "w", encoding="utf-8") as f:
            f.write(sm_src)
        print("  -> Applied GKI BPF compat fixes to kernel/bpf/stackmap.c")

verifier_c = "kernel/bpf/verifier.c"
filter_h = "include/linux/filter.h"
tnum_h = "include/linux/tnum.h"
if os.path.exists(verifier_c) and os.path.exists(bpf_h):
    with open(verifier_c, "r", encoding="utf-8", errors="replace") as f:
        v_src = f.read()
    with open(bpf_h, "r", encoding="utf-8", errors="replace") as f:
        bpf_src = f.read()
    flt_src = open(filter_h, "r", encoding="utf-8", errors="replace").read() if os.path.exists(filter_h) else ""
    tnum_src = open(tnum_h, "r", encoding="utf-8", errors="replace").read() if os.path.exists(tnum_h) else ""

    orig_v_src = v_src
    v_src = re.sub(
        r'(btf_struct_ids_match\([^;{}]*?),\s*!type_is_alloc\(reg->type\)\s*\)',
        r'\1)',
        v_src,
        flags=re.DOTALL,
    )
    if "ARG_SCALAR" not in bpf_src:
        v_src = re.sub(r'^\s*\[ARG_SCALAR\]\s*=.*,\s*\n', '', v_src, flags=re.MULTILINE)

    compat_blocks = []
    if "bpf_jit_supports_private_stack" in v_src and "bpf_jit_supports_private_stack" not in flt_src:
        compat_blocks.append(
            "static inline bool bpf_jit_supports_private_stack(void)\n"
            "{\n"
            "\treturn false;\n"
            "}\n"
        )
    if "tnum_overlap(" in v_src and "tnum_overlap" not in tnum_src:
        compat_blocks.append(
            "static inline bool tnum_overlap(struct tnum a, struct tnum b)\n"
            "{\n"
            "\tu64 mu = ~a.mask & ~b.mask;\n"
            "\treturn (a.value & mu) == (b.value & mu);\n"
            "}\n"
        )
    if "bpf_trampoline_set_flags(" in v_src and "bpf_trampoline_set_flags" not in bpf_src:
        compat_blocks.append(
            "#ifndef BPF_TRAMP_F_TAIL_CALL_CTX\n"
            "#define BPF_TRAMP_F_TAIL_CALL_CTX 0\n"
            "#endif\n"
            "static inline void bpf_trampoline_set_flags(struct bpf_trampoline *tr, u32 flags)\n"
            "{\n"
            "\t(void)tr;\n"
            "\t(void)flags;\n"
            "}\n"
        )

    if compat_blocks and "#include <linux/bpf_verifier.h>\n" in v_src:
        v_src = v_src.replace(
            "#include <linux/bpf_verifier.h>\n",
            "#include <linux/bpf_verifier.h>\n\n" + "\n".join(compat_blocks) + "\n",
            1,
        )

    if v_src != orig_v_src:
        with open(verifier_c, "w", encoding="utf-8") as f:
            f.write(v_src)
        print("  -> Applied GKI BPF header compat fixes to kernel/bpf/verifier.c")

coredump_c = "fs/coredump.c"
sig_hdr = "include/linux/sched/signal.h"
jobctl_hdr = "include/linux/sched/jobctl.h"
if os.path.exists(coredump_c) and os.path.exists(sig_hdr):
    with open(coredump_c, "r", encoding="utf-8", errors="replace") as f:
        cd_src = f.read()
    with open(sig_hdr, "r", encoding="utf-8", errors="replace") as f:
        sig_src = f.read()
    if "no_notify_signal_save(" in cd_src and "no_notify_signal_save" not in sig_src:
        sig_120 = git_blob("v6.12.120:include/linux/sched/signal.h").decode("utf-8", "replace") if git_exists("v6.12.120:include/linux/sched/signal.h") else ""
        m = re.search(
            r'(static inline[^\n]*\bno_notify_signal_save\s*\([^)]*\)\s*\{.*?\}\s*static inline[^\n]*\bno_notify_signal_restore\s*\([^)]*\)\s*\{.*?\})',
            sig_120,
            flags=re.DOTALL,
        )
        use_upstream = False
        if m:
            block = m.group(1)
            if os.path.exists(jobctl_hdr) and git_exists("v6.12.120:include/linux/sched/jobctl.h"):
                jc_src = open(jobctl_hdr, "r", encoding="utf-8", errors="replace").read()
                jc_120 = git_blob("v6.12.120:include/linux/sched/jobctl.h").decode("utf-8", "replace")
                jc_changed = False
                for macro in set(re.findall(r'\bJOBCTL_[A-Z0-9_]+\b', block)):
                    if macro not in jc_src:
                        mm = re.search(rf'^#define\s+{macro}\b.*$', jc_120, flags=re.MULTILINE)
                        if mm and "#endif" in jc_src:
                            idx = jc_src.rfind("#endif")
                            jc_src = jc_src[:idx] + mm.group(0) + "\n" + jc_src[idx:]
                            jc_changed = True
                if jc_changed:
                    with open(jobctl_hdr, "w", encoding="utf-8") as jf:
                        jf.write(jc_src)
            if "JOBCTL_" in block and "notify_signal" not in block:
                use_upstream = True

        if use_upstream:
            inject = "\n" + m.group(1) + "\n\n"
        else:
            inject = (
                "\nstatic inline unsigned long no_notify_signal_save(void)\n"
                "{\n"
                "\treturn 0;\n"
                "}\n\n"
                "static inline void no_notify_signal_restore(unsigned long flags)\n"
                "{\n"
                "\t(void)flags;\n"
                "}\n\n"
            )
        if "#endif /* _LINUX_SCHED_SIGNAL_H */" in sig_src:
            sig_src = sig_src.replace("#endif /* _LINUX_SCHED_SIGNAL_H */", inject + "#endif /* _LINUX_SCHED_SIGNAL_H */", 1)
        elif "#endif" in sig_src:
            idx = sig_src.rfind("#endif")
            sig_src = sig_src[:idx] + inject + sig_src[idx:]
        with open(sig_hdr, "w", encoding="utf-8") as f:
            f.write(sig_src)
        print("  -> Added no_notify_signal_save/restore helpers to include/linux/sched/signal.h")

bdev_c = "mm/backing-dev.c"
if os.path.exists(bdev_c):
    with open(bdev_c, "r", encoding="utf-8", errors="replace") as f:
        src = f.read()
    if "inode_switch_wbs_work_fn" in src and "void inode_switch_wbs_work_fn(" not in src:
        decl = "extern void inode_switch_wbs_work_fn(struct work_struct *work);\n\n"
        if "static int wb_init(" in src:
            src = src.replace("static int wb_init(", decl + "static int wb_init(", 1)
        elif "static void wb_exit(" in src:
            src = src.replace("static void wb_exit(", decl + "static void wb_exit(", 1)
        with open(bdev_c, "w", encoding="utf-8") as f:
            f.write(src)
        print("  -> Declared extern inode_switch_wbs_work_fn in mm/backing-dev.c")

epoll_c = "fs/eventpoll.c"
if os.path.exists(epoll_c):
    with open(epoll_c, "r", encoding="utf-8", errors="replace") as f:
        src = f.read()
    if ("write_lock_irq(&ep->lock)" in src or "read_lock_irq(&ep->lock)" in src) and "spin_lock" in src:
        new_src = (
            src.replace("spin_lock_irq(&ep->lock)", "write_lock_irq(&ep->lock)")
               .replace("spin_unlock_irq(&ep->lock)", "write_unlock_irq(&ep->lock)")
               .replace("spin_lock(&ep->lock)", "write_lock(&ep->lock)")
               .replace("spin_unlock(&ep->lock)", "write_unlock(&ep->lock)")
               .replace("spin_lock_irqsave(&ep->lock,", "write_lock_irqsave(&ep->lock,")
               .replace("spin_unlock_irqrestore(&ep->lock,", "write_unlock_irqrestore(&ep->lock,")
        )
        if new_src != src:
            with open(epoll_c, "w", encoding="utf-8") as f:
                f.write(new_src)
            print("  -> Converted spin_lock(&ep->lock) to write_lock(&ep->lock) in fs/eventpoll.c")

smb_has_conflict = False
for root, _, files in os.walk("fs/smb"):
    for fn in files:
        fp = os.path.join(root, fn)
        try:
            with open(fp, "rb") as f:
                if b"<<<<<<<" in f.read():
                    smb_has_conflict = True
                    break
        except OSError:
            pass
    if smb_has_conflict:
        break

if smb_has_conflict:
    smb_all = subprocess.check_output(
        ["git", "ls-tree", "-r", "--name-only", "v6.12.120", "--", "fs/smb/"],
        text=True
    ).splitlines()
    smb_restored = 0
    for path in smb_all:
        path = path.strip()
        if not path:
            continue
        rev = f"v6.12.120:{path}"
        if git_exists(rev):
            os.makedirs(os.path.dirname(path), exist_ok=True)
            data = git_blob(rev)
            cur = open(path, "rb").read() if os.path.exists(path) else b""
            if cur != data:
                with open(path, "wb") as f:
                    f.write(data)
                smb_restored += 1
    print(f"  -> Synced {smb_restored} fs/smb/ files to v6.12.120")

smb_connect = "fs/smb/client/connect.c"
sock_hdr = "include/net/sock.h"
if os.path.exists(smb_connect) and os.path.exists(sock_hdr):
    with open(smb_connect, "r", encoding="utf-8", errors="replace") as f:
        conn_src = f.read()
    with open(sock_hdr, "r", encoding="utf-8", errors="replace") as f:
        sock_src = f.read()
    if "sk_net_refcnt_upgrade(" in conn_src and "sk_net_refcnt_upgrade" not in sock_src:
        helper = (
            "static inline void sk_net_refcnt_upgrade(struct sock *sk)\n"
            "{\n"
            "\tif (!sk->sk_net_refcnt) {\n"
            "\t\tget_net_track(sock_net(sk), &sk->ns_tracker, GFP_KERNEL);\n"
            "\t\tsk->sk_net_refcnt = 1;\n"
            "\t}\n"
            "}\n\n"
        )
        conn_src = conn_src.replace("static int\nip_connect(", helper + "static int\nip_connect(", 1)
        with open(smb_connect, "w", encoding="utf-8") as f:
            f.write(conn_src)
        print("  -> Added compat sk_net_refcnt_upgrade to fs/smb/client/connect.c")

xmit_hdr = "include/linux/netdevice_xmit.h"
if os.path.exists(xmit_hdr):
    with open(xmit_hdr, "r", encoding="utf-8", errors="replace") as f:
        src = f.read()
    if "MIRRED_NEST_LIMIT" in src and "#define MIRRED_NEST_LIMIT" not in src and "sch_generic.h" not in src:
        guard = "#ifndef MIRRED_NEST_LIMIT\n#define MIRRED_NEST_LIMIT 4\n#endif\n"
        if "#include <linux/types.h>\n" in src:
            src = src.replace("#include <linux/types.h>\n", "#include <linux/types.h>\n\n" + guard, 1)
        else:
            src = guard + "\n" + src
        with open(xmit_hdr, "w", encoding="utf-8") as f:
            f.write(src)
        print("  -> Added MIRRED_NEST_LIMIT to include/linux/netdevice_xmit.h")

fs_hdr = "include/linux/fs.h"
if os.path.exists(fs_hdr):
    with open(fs_hdr, "r", encoding="utf-8", errors="replace") as f:
        src = f.read()
    needle = "static inline void inode_lock(struct inode *inode)"
    idx = src.find(needle)
    if idx != -1:
        end_brace = src.find("}", idx)
        if end_brace != -1:
            additions = ""
            if "inode_lock_killable(" not in src:
                additions += "\n\nstatic inline int inode_lock_killable(struct inode *inode)\n{\n\treturn down_write_killable(&inode->i_rwsem);\n}"
            if "inode_lock_shared_killable(" not in src:
                additions += "\n\nstatic inline int inode_lock_shared_killable(struct inode *inode)\n{\n\treturn down_read_killable(&inode->i_rwsem);\n}"
            if additions:
                src = src[:end_brace + 1] + additions + src[end_brace + 1:]
                with open(fs_hdr, "w", encoding="utf-8") as f:
                    f.write(src)
                print("  -> Added killable inode_lock helpers to include/linux/fs.h")

ptrace_c = "arch/arm64/kernel/ptrace.c"
if os.path.exists(ptrace_c):
    with open(ptrace_c, "r", encoding="utf-8", errors="replace") as f:
        src = f.read()
    old_fn = "static void update_syscall_orig_x0_after_ptrace("
    new_fn = "static void __maybe_unused update_syscall_orig_x0_after_ptrace("
    if old_fn in src:
        src = src.replace(old_fn, new_fn, 1)
        with open(ptrace_c, "w", encoding="utf-8") as f:
            f.write(src)
        print("  -> Marked update_syscall_orig_x0_after_ptrace as __maybe_unused")

fair_c = "kernel/sched/fair.c"
sched_h = "kernel/sched/sched.h"
if os.path.exists(fair_c) and git_exists("v6.12.120:kernel/sched/fair.c"):
    with open(fair_c, "r", encoding="utf-8", errors="replace") as f:
        cur_lines = f.readlines()
    if any("dl_server_update_idle_time" in l for l in cur_lines):
        lines_120 = git_blob("v6.12.120:kernel/sched/fair.c").decode("utf-8", "replace").splitlines(keepends=True)

        def find_idx(lines, substr, start=0, end=None):
            if end is None:
                end = len(lines)
            for i in range(start, min(end, len(lines))):
                if substr in lines[i]:
                    return i
            return -1

        def find_rev_idx(lines, substr, before):
            for i in range(before - 1, -1, -1):
                if substr in lines[i]:
                    return i
            return -1

        buddy_cur = find_idx(cur_lines, "static void set_next_buddy(struct sched_entity *se);")
        buddy_120 = find_idx(lines_120, "static void set_next_buddy(struct sched_entity *se);")

        e_cur = find_rev_idx(cur_lines, "enqueue_task_fair(struct rq *rq", buddy_cur) if buddy_cur != -1 else -1
        e_120 = find_rev_idx(lines_120, "enqueue_task_fair(struct rq *rq", buddy_120) if buddy_120 != -1 else -1

        while e_cur > 0 and cur_lines[e_cur - 1].strip() and not cur_lines[e_cur - 1].strip().endswith("}") and not cur_lines[e_cur - 1].strip().endswith("*/"):
            e_cur -= 1
        while e_120 > 0 and lines_120[e_120 - 1].strip() and not lines_120[e_120 - 1].strip().endswith("}") and not lines_120[e_120 - 1].strip().endswith("*/"):
            e_120 -= 1

        if e_cur != -1 and e_120 != -1 and buddy_cur > e_cur and buddy_120 > e_120:
            raw_rep = list(lines_120[e_120:buddy_120])
            has_h_nr_queued = False
            if os.path.exists(sched_h):
                with open(sched_h, "r", encoding="utf-8", errors="replace") as sf:
                    has_h_nr_queued = "h_nr_queued" in sf.read()

            if not has_h_nr_queued:
                cleaned = []
                for l in raw_rep:
                    s = l.strip()
                    if "h_nr_runnable++;" in s or "h_nr_runnable--;" in s:
                        indent = l[:len(l) - len(l.lstrip())]
                        cleaned.append(f"{indent}(void)0;\n")
                        continue
                    l = l.replace("h_nr_queued", "h_nr_running").replace("h_nr_runnable", "h_nr_running")
                    cleaned.append(l)
                raw_rep = cleaned

            if "requeue_delayed_entity(struct sched_entity *se, int flags)" in "".join(cur_lines[:e_cur]):
                raw_rep = [
                    l.replace("requeue_delayed_entity(se);", "requeue_delayed_entity(se, flags);")
                    for l in raw_rep
                ]

            cur_lines = cur_lines[:e_cur] + raw_rep + cur_lines[buddy_cur:]
            with open(fair_c, "w", encoding="utf-8") as f:
                f.writelines(cur_lines)
            print(f"  -> Replaced enqueue_task_fair in kernel/sched/fair.c cleanly (lines {e_cur+1}..{buddy_cur})")
        else:
            print(f"ERROR: fair.c anchors not found (e_cur={e_cur}, buddy_cur={buddy_cur}, e_120={e_120}, buddy_120={buddy_120})", file=sys.stderr)
            sys.exit(1)

        with open(fair_c, "r", encoding="utf-8", errors="replace") as f:
            if "dl_server_update_idle_time" in f.read():
                print("ERROR: dl_server_update_idle_time still present in kernel/sched/fair.c", file=sys.stderr)
                sys.exit(1)

remaining_resolved = 0
for root, dirs, files in os.walk("."):
    if ".git" in dirs:
        dirs.remove(".git")
    for fn in files:
        fp = os.path.join(root, fn)
        if fp.startswith("./"):
            fp = fp[2:]
        if resolve_on_gki_base(fp):
            remaining_resolved += 1

if remaining_resolved:
    print(f"  -> Resolved {remaining_resolved} remaining conflicted file(s) on GKI 6.12.38 base")
PY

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
# Stage: MamboSU (xxksu)
# ---------------------------------------------------------------------------

_ksu_stamp_version() {
  local commits_count base_version=30000
  commits_count=$(git rev-list --count HEAD 2>/dev/null || echo 0)
  KSU_VERSION=$((commits_count + base_version))
  if [[ -f Kbuild ]]; then
    sed -i "s/^KSU_VERSION_FALLBACK := .*/KSU_VERSION_FALLBACK := ${KSU_VERSION}/" Kbuild || true
    KSU_GIT_TAG="$(git describe --tags --abbrev=0 2>/dev/null || echo xxksu)"
    sed -i "s/^KSU_VERSION_TAG_FALLBACK := .*/KSU_VERSION_TAG_FALLBACK := ${KSU_GIT_TAG}/" Kbuild || true
  else
    KSU_GIT_TAG="xxksu"
  fi
}

setup_kernelsu() {
  cd "$KERNEL_DIR"
  rm -rf KernelSU-Next common/drivers/kernelsu

  local mambosu_ref="${KSU_BRANCH:-xxksu}"
  log "Setting up MamboSU (RapliVx/KernelSU @ ${mambosu_ref}, hookless/MamboHook)"

  curl -LSs "https://raw.githubusercontent.com/RapliVx/KernelSU/${mambosu_ref}/kernel/setup.sh" | bash -s "$mambosu_ref" \
    || die "gagal menjalankan setup.sh MamboSU (${mambosu_ref})"

  local ksu_dir=""
  local cand
  for cand in \
    "${KERNEL_DIR}/common/drivers/kernelsu/kernel" \
    "${KERNEL_DIR}/common/drivers/kernelsu" \
    "${KERNEL_DIR}/KernelSU/kernel" \
    "${KERNEL_DIR}/KernelSU-Next/kernel"; do
    if [[ -d "$cand" ]]; then
      ksu_dir="$cand"
      break
    fi
  done

  if [[ -n "$ksu_dir" ]]; then
    (cd "$ksu_dir" && _ksu_stamp_version)
  else
    warn "Direktori driver KSU tidak terdeteksi otomatis; memakai versi default"
    KSU_VERSION="xxksu"
    KSU_GIT_TAG="$mambosu_ref"
  fi

  apply_kconfig "$(cat <<'EOF'
CONFIG_KSU=y
CONFIG_KSU_TAMPER_SYSCALL_TABLE=y
EOF
)"
  echo "MamboSU version: ${KSU_VERSION:-N/A} (ref: ${KSU_GIT_TAG:-N/A})"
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
            "${KERNEL_DIR}/common" "${KERNEL_DIR}/KernelSU" "${KERNEL_DIR}/KernelSU-Next" \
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
CONFIG_HZ_250=n
CONFIG_HZ_300=y
CONFIG_HZ=300
EOF
)"
}

setup_gsi_aosp() {
  log "Applying GSI & AOSP compatibility configs"
  apply_kconfig "$(cat <<'EOF'
CONFIG_IKCONFIG=y
CONFIG_IKCONFIG_PROC=y
CONFIG_SECURITY_SELINUX=y
CONFIG_SECURITY_SELINUX_DEVELOP=y
CONFIG_PSI=y
CONFIG_PSI_DEFAULT_DISABLED=n
CONFIG_ANDROID_BINDER_IPC=y
CONFIG_ANDROID_BINDERFS=y
CONFIG_DMABUF_HEAPS=y
CONFIG_DMABUF_HEAPS_SYSTEM=y
CONFIG_DMABUF_HEAPS_CMA=y
CONFIG_MEMFD_CREATE=y
CONFIG_EROFS_FS=y
CONFIG_EROFS_FS_ZIP=y
CONFIG_F2FS_FS=y
CONFIG_EXT4_FS=y
CONFIG_INCREMENTAL_FS=y
CONFIG_DM_VERITY=y
CONFIG_DM_SNAPSHOT=y
CONFIG_DM_LINEAR=y
CONFIG_BPF=y
CONFIG_BPF_SYSCALL=y
CONFIG_BPF_JIT=y
CONFIG_BPF_JIT_ALWAYS_ON=y
CONFIG_CGROUPS=y
CONFIG_CGROUP_SCHED=y
CONFIG_CGROUP_BPF=y
CONFIG_MEMCG=y
CONFIG_BLK_CGROUP=y
CONFIG_NET_CLS_BPF=y
CONFIG_NET_ACT_BPF=y
CONFIG_NET_SCH_INGRESS=y
CONFIG_NET_CLS_ACT=y
CONFIG_LWTUNNEL_BPF=y
CONFIG_INET_DIAG=y
CONFIG_INET_TCP_DIAG=y
CONFIG_INET_UDP_DIAG=y
CONFIG_INET_RAW_DIAG=y
CONFIG_NETFILTER_XT_MATCH_OWNER=y
CONFIG_INPUT_UINPUT=y
CONFIG_UHID=y
CONFIG_USB_CONFIGFS_F_FFS=y
CONFIG_USB_CONFIGFS_F_MTP=y
EOF
)"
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
  tools/bazel build \
    --config=fast \
    --config=stamp \
    --disk_cache="${HOME}/.cache/bazel" \
    //common:kernel_aarch64/Image \
  || tools/bazel build \
    --config=fast \
    --config=stamp \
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
  resolve_custom_branch

  echo "============================================================"
  echo " Cressylic Kernel build — target: ${TARGET} (${VERSION}, branch ${CUSTOM_BRANCH})"
  echo "============================================================"

  setup_build_environment
  download_kernel
  setup_aosp_clang20
  set_build_timestamp
  extract_sublevel_and_name
  apply_kernel_fixes
  setup_kernelsu
  setup_susfs
  setup_bbg
  setup_networking
  setup_droidspaces
  setup_ntsync
  apply_ptrace_patch
  apply_unicode_fix
  setup_misc_and_btf
  setup_gsi_aosp
  setup_performance
  apply_kernel_branding
  remove_protected_exports
  clean_kernel_flags
  scan_patch_rejects
  setup_aosp_clang20
  build_kernel
  package_output

  echo
  echo "============================================================"
  echo " Done. MamboSU=${KSU_VERSION:-N/A} (${KSU_GIT_TAG:-N/A})"
  echo " Output: ${WORKSPACE}/out/${FILE_NAME}.zip"
  echo "============================================================"
}

parse_args "$@"
: > "$FULL_LOG"
trap 'save_error_report_on_exit' EXIT
main "$@" 2>&1 | tee "$FULL_LOG"
