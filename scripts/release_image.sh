#!/usr/bin/env bash
# Master a distributable release image from a provisioned Hurd VM image.
#
#   release_image.sh <vm.qcow2> <out.qcow2.xz> [version]
#
# Pipeline (the input image is only ever read, never modified):
#   1. qemu-img convert the qcow2 (resolving its backing chain into a
#      standalone working qcow2).
#   2. Serve the working qcow2 read-write through qemu-nbd + nbdfuse,
#      exposing it as a plain raw file. debugfs scrubs per-installation
#      identity (SSH host keys, authorized_keys, dbus machine id, ...)
#      and patches /etc/init.d/ssh for first-boot host key generation.
#   3. e2fsck repairs filesystem metadata, then zerofree zeros every
#      ext partition's free blocks so deleted data does not leak.
#   4. qemu-nbd is stopped gracefully (flushing its write cache) and
#      the qcow2 is synced.
#   5. xz-compress the qcow2 directly to the output path (written to a
#      temporary file and renamed into place, so a failed run never
#      leaves a truncated release behind) and record its SHA-256 in a
#      .sha256 sidecar next to it. The qcow2 is kept alongside the .xz.
#
# SSH host keys are deleted, and a Debian sshd "not to be run" marker
# (which would suppress sshd entirely) is removed if present. Because
# the SysV ssh init script never generates host keys (and its start
# case does not even run the config check), the released image's
# /etc/init.d/ssh is patched to run ssh-keygen -A when no host key
# exists, from the start case itself. Patching the init script keeps
# generation ordered before sshd starts regardless of insserv link
# ordering; every release copy generates its own host keys on first
# boot instead of sharing the keys of the build machine. The systemd
# sshd-keygen.service would do the same on a systemd image.
#
# The released image keeps whatever accounts, passwords (root password
# included), network configuration and GRUB serial console the source
# image carries: it is the same image, minus SSH identity. The root
# filesystem partition is auto-detected (the ext2 partition holding
# /etc/ssh); there is no assumption about its partition number.
#
# Environment:
#   XZ_PRESET   xz compression preset (default -6e; -9e is much slower
#               for a few percent on an already-zeroed image)
#   RELEASE_ROOT_PARTITION  partition number of the root filesystem,
#                             overriding auto-detection (default: probe)
#
# The modified qcow2 is always kept alongside the .xz (the .xz name minus
# its .xz suffix, so <out.qcow2.xz> ships with a <out.qcow2> beside it).
#
# Tools required (no root, no loop device): qemu-img, qemu-nbd,
# nbdfuse, xz, sha256sum, partx (util-linux), debugfs/e2fsck
# (e2fsprogs) and zerofree.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/partition.sh"
source "$SCRIPT_DIR/nbd_image.sh"

# Every log line carries a timestamp: a release run takes minutes
# (convert, zerofree, xz), and correlating a failure with the step
# that produced it is much easier with wall-clock times. Errors go
# to stderr; progress to stdout.
log() {
    printf '%s release-image: %s\n' "$(date '+%H:%M:%S')" "$*"
}
log_err() {
    printf '%s release-image: %s\n' "$(date '+%H:%M:%S')" "$*" >&2
}

SRC_IMG="${1:?Usage: $0 <vm.qcow2> <out.qcow2.xz> [version]}"
OUT_XZ="${2:?Usage: $0 <vm.qcow2> <out.qcow2.xz> [version]}"
VERSION="${3:-}"

XZ_PRESET="${XZ_PRESET:--6e}"
ROOT_PARTITION="${RELEASE_ROOT_PARTITION:-2}"
# The superseded boot.d hook path, kept only so images released by an
# older release_image.sh have it scrubbed (see the init patch below).
BOOT_HOOK="/etc/boot.d/10-release-ssh-hostkeys"
# Block size in bytes for the raw dd zero write to swap. Larger than the
# 512-byte sector default to cut FUSE/nbdfuse per-block write overhead; the
# offset/length alignment this requires is checked at the write site.
ZERO_BLOCK_SIZE=4096

log "checking required tools ..."
for tool in qemu-img xz sha256sum partx debugfs e2fsck zerofree qemu-nbd nbdfuse; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        log_err "$tool is required"
        exit 1
    fi
done
log "all required tools present"

if [[ ! -f "$SRC_IMG" ]]; then
    log_err "source image not found: $SRC_IMG"
    exit 1
fi

# Absolute paths: the temporary raw image and the output must be the
# same files no matter which directory the caller runs from.
SRC_IMG="$(cd "$(dirname "$SRC_IMG")" && pwd)/$(basename "$SRC_IMG")"
mkdir -p "$(dirname "$OUT_XZ")"
OUT_XZ="$(cd "$(dirname "$OUT_XZ")" && pwd)/$(basename "$OUT_XZ")"
# The output sits next to its temporary replacement, so promoting it is
# a rename within one filesystem.
OUT_DIR="$(dirname "$OUT_XZ")"
OUT_TMP="$OUT_DIR/.release.tmp.xz.$$"

# The raw working copy lives beside the output image, not in $TMPDIR:
# /tmp may be a small tmpfs, and a 4 GiB working file must never land
# in RAM-backed storage. The output directory is known-writable and
# (for the usual img/ layout) the same filesystem that will hold the
# release. The tiny scratch files (probe dumps, debugfs command file,
# fsck logs) stay in TMPDIR.
WORK_TMP="$OUT_DIR/.release-work.$$"
TMP_DIR="$(mktemp -d)"
cleanup() {
    # Stop daemons if they are still running (e.g. on failure before the
    # normal teardown above). SIGTERM lets qemu-nbd flush its cache.
    nbd_stop_daemon "${NBD_QEMU_NBD_PID:-}" 2>/dev/null || true
    nbd_stop_daemon "${NBD_NBDFUSE_PID:-}" 2>/dev/null || true
    nbd_unmount_file "${RAW_FILE:-}" 2>/dev/null || true
    rm -f "$OUT_TMP"
    rm -rf "$WORK_TMP" "$TMP_DIR" "$RUN_DIR" "$LOG_DIR"
}
trap cleanup EXIT

# 1. Flatten the qcow2 chain into a standalone working qcow2. convert
# reads the whole backing chain, so the release stays valid when the
# chain it came from is rebuilt or deleted. The working qcow2 is then
# served read-write through qemu-nbd + nbdfuse so all scrubbing,
# repair and zerofree writes land back in the qcow2.
log "flattening $SRC_IMG to working qcow2 ..."
mkdir -p "$WORK_TMP"
WORK_QCOW="$WORK_TMP/release.qcow2"
qemu-img convert -O qcow2 "$SRC_IMG" "$WORK_QCOW"

# Serve the working qcow2 read-write through qemu-nbd and expose it as
# a plain raw file via nbdfuse. debugfs/e2fsck/zerofree then open the
# partition at its byte offset inside that raw file; writes flow back
# through the chain into the qcow2.
RUN_DIR="$(mktemp -d)"
LOG_DIR="$(mktemp -d)"
SOCKET="$RUN_DIR/nbd.sock"
RAW_FILE="$RUN_DIR/disk.raw"
log "starting qemu-nbd + nbdfuse on $WORK_QCOW ..."
nbd_start "$WORK_QCOW" "$(nbd_image_format "$WORK_QCOW")" "$SOCKET" "$RAW_FILE" "$LOG_DIR"
# RAW_IMG now refers to the nbdfuse-exposed raw view of the qcow2.
RAW_IMG="$RAW_FILE"

# Partition numbers present in the image (partx prints one row per
# partition; NR is the first column).
PART_NUMBERS="$(partx -s -g -o NR "$RAW_IMG" 2>/dev/null | tr -s ' \t' ' ' | sed 's/^ //;s/ $//')"
if [[ -z "$PART_NUMBERS" ]]; then
    log_err "no partitions found in $SRC_IMG"
    exit 1
fi
log "partitions found: $PART_NUMBERS"

# dump_probe <guest-path> <local-out>: dump a guest file, succeeding
# only when debugfs actually wrote a non-empty file. debugfs exits 0
# and creates no output file when the path does not exist, so the
# output file's presence is the existence test.
dump_probe() {
    local path="$1" out="$2"
    rm -f "$out"
    debugfs -R "dump $path $out" "$3" >/dev/null 2>&1 || true
    [[ -s "$out" ]]
}

# The root filesystem is the ext partition that holds /etc/ssh. The
# image layout has a non-filesystem first partition (the Hurd boot
# partition), so probing by content beats trusting a partition number;
# RELEASE_ROOT_PARTITION overrides the detection.
find_root_partition() {
    local n target
    for n in $PART_NUMBERS; do
        if ! target="$(partition_target "$RAW_IMG" "$n")"; then
            continue
        fi
        if dump_probe /etc/ssh/sshd_config "$TMP_DIR/probe-sshd_config" "$target"; then
            printf '%s\n' "$n"
            return 0
        fi
    done
    return 1
}

if [[ -n "${RELEASE_ROOT_PARTITION:-}" ]]; then
    ROOT_PARTITION="$RELEASE_ROOT_PARTITION"
else
    if ! ROOT_PARTITION="$(find_root_partition)"; then
        log_err "no ext partition holding /etc/ssh found in $SRC_IMG"
        exit 1
    fi
    log "root filesystem is partition $ROOT_PARTITION"
fi

# The swap partition is detected by its partition type (0x82, Linux swap)
# read from the partition table via partx. RELEASE_SWAP_PARTITION overrides
# detection.
find_swap_partition() {
    local n type
    for n in $PART_NUMBERS; do
        [[ "$n" == "$ROOT_PARTITION" ]] && continue
        type="$(partx -g -n "$n" -o TYPE "$RAW_IMG" 2>/dev/null | tail -n 1 | tr -d ' \t')"
        if [[ "$type" == "0x82" ]]; then
            printf '%s\n' "$n"
            return 0
        fi
    done
    return 1
}

if [[ -n "${RELEASE_SWAP_PARTITION:-}" ]]; then
    SWAP_PARTITION="$RELEASE_SWAP_PARTITION"
elif ! SWAP_PARTITION="$(find_swap_partition)"; then
    SWAP_PARTITION=""
fi

if ! ROOT_TARGET="$(partition_target "$RAW_IMG" "$ROOT_PARTITION")"; then
    log_err "partition $ROOT_PARTITION not found in $SRC_IMG"
    exit 1
fi

# 2. Scrub SSH identity from the root filesystem with debugfs.
#
# The paths below cover the identities a provisioned Hurd image
# carries: host keys generated by the Debian installer, the authorized
# keys provision_guest.py installs for root and peon, and the dbus
# machine id (a per-installation random id every copy would otherwise
# share). The generated authorized_keys of every account are removed
# by listing each account's ~/.ssh directory; /root and /home/peon are
# the accounts this image ships (provision_guest.py KEY_ACCOUNTS), and
# a missing directory is skipped, not an error.
#
# `rm` in a debugfs command file runs unconditionally, so a path that
# does not exist would only print a diagnostic. The file is built from
# parent-listing probes first: only entries really there get an rm.
# debugfs exits 0 even when a command fails, so the write is verified
# afterwards by re-listing the scrubbed directories (see below).
#
# Host key generation is patched into /etc/init.d/ssh below: the
# start case calls it before launching sshd (start never reaches
# check_config) and check_config calls it too for the
# restart/reload paths, so ordering is guaranteed no matter how
# insserv links rc2.d (rc.local, which runs boot.d hooks, is ordered
# after ssh there).

# guest_dir_entries <guest-dir>: print the entry names of a guest
# directory, one per line. debugfs ls -l puts the name last on each
# line, so awk's $NF recovers it; names containing whitespace would
# be truncated here, and callers treat a truncated name as a failed
# scrub (the verification below re-lists and fails), never as clean.
guest_dir_entries() {
    debugfs -R "ls -l $1" "$ROOT_TARGET" 2>/dev/null \
        | grep -v '^debugfs' | awk '{print $NF}' | grep -v '^\.\{1,2\}$' || true
}

# guest_exists <guest-path>: true when the entry appears in its parent
# directory listing. A parent listing is the reliable existence test:
# debugfs stat of a missing path fails on stderr, and grepping its
# stdout for "Inode:" would silently pass if a future debugfs printed
# that word for deleted inodes. The root "/" is its own parent.
guest_exists() {
    local path="$1" parent base
    if [[ "$path" == "/" ]]; then
        return 0
    fi
    parent="${path%/*}"
    [[ -n "$parent" ]] || parent="/"
    base="${path##*/}"
    guest_dir_entries "$parent" | grep -qxF "$base"
}

# guest_dump <guest-path> <local-out>: copy a guest file to the host,
# succeeding only when debugfs actually wrote a non-empty file.
guest_dump() {
    rm -f "$2"
    debugfs -R "dump $1 $2" "$ROOT_TARGET" >/dev/null 2>&1 || true
    [[ -s "$2" ]]
}

CMDS_FILE="$TMP_DIR/debugfs.cmds"
: > "$CMDS_FILE"

scrub_file() {
    # Append an rm command for one guest file that exists.
    if guest_exists "$1"; then
        echo "rm $1" >> "$CMDS_FILE"
        log "scrubbing $1"
    fi
}

scrub_dir_files() {
    # Append rm commands for every regular file in one guest directory.
    # Names are validated before they reach a debugfs command file: a
    # name with whitespace or a leading dash would corrupt the command
    # (extra argument, option-like token), so it fails the release
    # loudly instead of being silently skipped.
    local dir="$1" name path
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        if [[ ! "$name" =~ ^[A-Za-z0-9._-]+$ ]]; then
            log_err "refusing to scrub unexpected entry name in $dir: $name"
            exit 1
        fi
        path="$dir/$name"
        scrub_file "$path"
    done < <(guest_dir_entries "$dir")
}

# SSH host keys (Debian installer generated them at image build time),
# plus the sshd_not_to_be_run marker when present: shipping it would
# make sshd refuse to start on every release copy.
for key in rsa ecdsa ed25519 dsa; do
    scrub_file "/etc/ssh/ssh_host_${key}_key"
    scrub_file "/etc/ssh/ssh_host_${key}_key.pub"
done
scrub_file /etc/ssh/sshd_not_to_be_run

# Authorized keys of the provisioned accounts.
for d in /root/.ssh /home/peon/.ssh; do
    scrub_dir_files "$d"
done

# Per-installation identity files that are not SSH keys.
scrub_file /var/lib/dbus/machine-id
scrub_file /etc/machine-id

# Per-user provisioning artefacts: the Hurd translator state files and
# root's shell history, so a release copy does not carry the build
# session's traces. (The .wipe-me marker provision_guest.py drops is
# deliberately not listed: a release copy is not wiped.)
scrub_file /root/.viminfo
scrub_file /root/.bash_history
scrub_file /root/.provisioned
scrub_file /root/.wget-hsts
scrub_file /root/translator_primer
scrub_file /home/peon/translator_primer
scrub_file /home/peon/.Xauthority
scrub_file /home/peon/.sudo_as_admin_successful
scrub_file /home/peon/.fortune

# The released image ships without host keys, which sshd refuses.
# Debian's SysV /etc/init.d/ssh never generates them (its systemd
# unit relies on sshd-keygen.service instead), and its start case
# does not even call check_config -- so neither the config check nor
# an rc.local/boot.d hook (insserv orders rc.local after ssh) can be
# relied on to create keys before sshd starts. Generate them inside
# the init script itself: a helper function called from the start
# case (before start-stop-daemon launches sshd) and from
# check_config (so restart/reload paths are covered too). Ordering
# is then guaranteed regardless of rc link order, and every boot
# with keys present is a no-op. Existing keys are never overwritten
# because ssh-keygen -A only creates missing ones, and the guard
# tests the rsa key specifically.
#
# The patch anchors on the "start)" case label (exactly one in the
# script): a future Debian whose init script word changes fails
# here instead of shipping an image whose sshd cannot start.
# Idempotent: a script that already carries the marker is left
# alone, so re-running the release on a released image is safe.
SSH_INIT="/etc/init.d/ssh"
SSH_INIT_MARKER="release-image: generate host keys on first boot"
if ! guest_dump "$SSH_INIT" "$TMP_DIR/ssh.init"; then
    log_err "cannot read $SSH_INIT in $SRC_IMG; refusing to ship an image without first-boot key generation"
    exit 1
fi
if grep -qF "$SSH_INIT_MARKER" "$TMP_DIR/ssh.init"; then
    log "$SSH_INIT already generates host keys on first boot"
else
    # The anchor is the start case label, which launches sshd without
    # ever calling check_config. Matched with its leading whitespace
    # and newline so restart)/try-restart) do not count.
    if ! grep -qF '  start)' "$TMP_DIR/ssh.init"; then
        log_err "$SSH_INIT has no recognizable start case; refusing to patch blind"
        exit 1
    fi
    python3 - "$TMP_DIR/ssh.init" "$TMP_DIR/ssh.init.new" "$SSH_INIT_MARKER" <<'PYEOF'
import sys
src, dst, marker = sys.argv[1], sys.argv[2], sys.argv[3]
text = open(src).read()
anchor = "\n  start)\n"
# Define the helper once, right after the PATH export that precedes
# the case statement, then call it as the first step of start.
helper = (
    "\n# " + marker + ": create host keys when none exist (release\n"
    "# images ship without them; keys are per-installation identity).\n"
    "ensure_host_keys() {\n"
    "\tif [ ! -e /etc/ssh/ssh_host_rsa_key ]; then\n"
    "\t\tssh-keygen -A >/dev/null 2>&1 || true\n"
    "\tfi\n"
    "}\n"
)
assert text.count(anchor) == 1, f"expected 1 anchor, found {text.count(anchor)}"
path_line = 'export PATH="${PATH:+$PATH:}/usr/sbin:/sbin"'
assert text.count(path_line) == 1, f"expected 1 PATH line, found {text.count(path_line)}"
text = text.replace(path_line, path_line + helper, 1)
text = text.replace(anchor, anchor + "\tensure_host_keys\n", 1)
# check_config is reached by restart/reload/try-restart: generate
# there too, so those paths never test a keyless config.
config_anchor = "check_config() {"
assert text.count(config_anchor) == 1, f"expected 1 check_config, found {text.count(config_anchor)}"
text = text.replace(config_anchor, config_anchor + "\n\tensure_host_keys", 1)
open(dst, "w").write(text)
PYEOF
    scrub_file "$SSH_INIT"
    echo "write $TMP_DIR/ssh.init.new $SSH_INIT" >> "$CMDS_FILE"
    echo "sif $SSH_INIT mode 0100755" >> "$CMDS_FILE"
    echo "sif $SSH_INIT uid 0" >> "$CMDS_FILE"
    echo "sif $SSH_INIT gid 0" >> "$CMDS_FILE"
    log "patching $SSH_INIT for first-boot host key generation"
fi

# Remove the previous boot.d hook placement now replaced by the init
# patch: an image released by an older release_image.sh may still
# carry it, and shipping both would generate keys twice (harmless but
# confusing). The init patch above is the single mechanism.
scrub_file "$BOOT_HOOK"

echo quit >> "$CMDS_FILE"

log "scrubbing SSH identity from partition $ROOT_PARTITION ..."
DEBUGFS_LOG="$(debugfs -w -f "$CMDS_FILE" "$ROOT_TARGET" 2>&1)"
if [[ "$DEBUGFS_LOG" == *"Filesystem not open"* || \
      "$DEBUGFS_LOG" == *"while trying to open"* || \
      "$DEBUGFS_LOG" == *"File not found"* ]]; then
    log_err "debugfs failed while scrubbing $SRC_IMG:"
    echo "$DEBUGFS_LOG" >&2
    exit 1
fi

# Verify the scrub: no host key file and no authorized_keys may remain,
# the init script must carry the first-boot generation block, and the
# superseded boot.d hook must be gone. Existence is tested through
# parent listings (guest_exists), which a removed file cannot pass.
scrub_failed=0
for key in rsa ecdsa ed25519 dsa; do
    if guest_exists "/etc/ssh/ssh_host_${key}_key"; then
        log_err "host key survived scrubbing: /etc/ssh/ssh_host_${key}_key"
        scrub_failed=1
    fi
done
for d in /root/.ssh /home/peon/.ssh; do
    if guest_exists "$d/authorized_keys"; then
        log_err "authorized_keys survived scrubbing: $d/authorized_keys"
        scrub_failed=1
    fi
done
if ! guest_dump "$SSH_INIT" "$TMP_DIR/ssh.init.check" || ! grep -qF "$SSH_INIT_MARKER" "$TMP_DIR/ssh.init.check"; then
    log_err "$SSH_INIT does not carry first-boot host key generation"
    scrub_failed=1
fi
if guest_exists "$BOOT_HOOK"; then
    log_err "superseded boot hook survived scrubbing: $BOOT_HOOK"
    scrub_failed=1
fi
if (( scrub_failed )); then
    exit 1
fi
log "SSH identity scrubbed; first-boot key generation installed"

# Repair the filesystem metadata debugfs left behind, so zerofree
# sees a consistent filesystem. e2fsck exit status is a bitmask
# (1 = errors corrected, 2 = reboot advised, 4+ = uncorrected);
# 0..3 are success -- the same convention as scripts/fsck_qcow2.sh.
# This is the only fsck pass: nothing after it modifies filesystem
# metadata (zerofree only writes to free blocks), so a second
# verification walk would only re-read the same metadata. The output
# goes to a log file because the exit status alone does not say what
# was repaired.
log "repairing partition $ROOT_PARTITION ..."
set +e
e2fsck -fy "$ROOT_TARGET" > "$TMP_DIR/e2fsck-repair.log" 2>&1
FSCK_RC=$?
set -e
if (( FSCK_RC & ~3 )); then
    log_err "e2fsck repair failed with status $FSCK_RC:"
    cat "$TMP_DIR/e2fsck-repair.log" >&2
    exit 1
fi
if grep -q "was modified" "$TMP_DIR/e2fsck-repair.log"; then
    log "e2fsck repaired the filesystem (log follows)"
    cat "$TMP_DIR/e2fsck-repair.log"
fi

# 3. Zero free blocks on every ext partition with zerofree.
#
# Partition 1 of this image holds no filesystem (Hurd boot partition);
# zerofree on it would fail, so only partitions whose superblock magic
# is ext2..4 (0xEF53 at offset 1080 from the partition start) are
# processed, and the root partition is always included. Materialised
# zeros scrub the slack left by deleted files so no key material
# survives in freed blocks.
log "zeroing free blocks ..."
for n in $PART_NUMBERS; do
    if [[ "$n" != "$ROOT_PARTITION" ]]; then
        off="$(partition_offset "$RAW_IMG" "$n")" || continue
        magic="$(dd if="$RAW_IMG" bs=1 skip=$((off + 1080)) count=2 status=none 2>/dev/null | od -An -tx1 | tr -d ' \n')"
        if [[ "$magic" != "53ef" ]]; then
            log "partition $n is not ext (magic $magic), skipping"
            continue
        fi
    fi
    target="$(partition_target "$RAW_IMG" "$n")"
    log "zerofree partition $n ..."
    zerofree "$target" >/dev/null 2>&1 || {
        log_err "zerofree failed on partition $n"
        exit 1
    }
done

# Zero the swap partition so no sensitive data survives in swap. dd writes
# directly at the partition's byte offset (seek) for its full length (count)
# through the nbdfuse raw view, so the zeroes land back in the qcow2.
#
# The first 4 KiB page holds the Linux swap signature and header (the last
# ten bytes carry "SWAPSPACE2" or "SWAP-SPACE"); swapped-out data starts at
# page 1. Wiping page 0 removes the signature, so Hurd's swapon refuses the
# partition on boot ("will not use without Linux swap signature"). swapon
# is also what autostarts /hurd/mach-defpager, and without a default pager
# /hurd/proxy-defpager exits immediately ("no default memory manager set!").
# Preserve the header page and zero only the data pages after it.
#
# seek/count are in whole ZERO_BLOCK_SIZE blocks. An offset that is not a
# multiple truncates in the division, so seek would land on the wrong byte
# and zero whatever precedes the partition; a length that is not a multiple
# would silently skip the final partial block. Both abort before any write,
# and the EXIT trap then stops nbd and removes the temp files.
if [[ -n "$SWAP_PARTITION" ]]; then
    swap_off="$(partition_offset "$RAW_IMG" "$SWAP_PARTITION")"
    swap_len="$(partition_length "$RAW_IMG" "$SWAP_PARTITION")"
    if (( swap_off % ZERO_BLOCK_SIZE != 0 )); then
        log_err "swap partition $SWAP_PARTITION offset $swap_off is not $ZERO_BLOCK_SIZE-byte aligned; cannot zero it with bs=$ZERO_BLOCK_SIZE"
        exit 1
    fi
    if (( swap_len % ZERO_BLOCK_SIZE != 0 )); then
        log_err "swap partition $SWAP_PARTITION length $swap_len is not a multiple of $ZERO_BLOCK_SIZE bytes; refusing to leave a partial block unzeroed"
        exit 1
    fi
    swap_blocks=$(( swap_len / ZERO_BLOCK_SIZE ))
    if (( swap_blocks > 1 )); then
        log "zeroing swap partition $SWAP_PARTITION data pages (offset=$swap_off len=$swap_len, preserved header page) ..."
        dd if=/dev/zero of="$RAW_IMG" bs="$ZERO_BLOCK_SIZE" seek=$((swap_off / ZERO_BLOCK_SIZE + 1)) count=$((swap_blocks - 1)) status=none conv=notrunc
    else
        log "swap partition $SWAP_PARTITION has only a header page; nothing to zero"
    fi
fi

# All on-image modifications are complete. Stop the daemons gracefully
# (SIGTERM first so qemu-nbd flushes its write cache into the qcow2),
# then sync the qcow2 file so xz reads the final on-disk contents.
log "stopping qemu-nbd + nbdfuse and syncing $WORK_QCOW ..."
nbd_stop_daemon "$NBD_NBDFUSE_PID"
nbd_stop_daemon "$NBD_QEMU_NBD_PID"
nbd_unmount_file "$RAW_FILE"
sync "$WORK_QCOW"

# 4. Compress and checksum. The .xz is written to a temporary name
# beside the destination and renamed into place, so a failed or
# interrupted run never leaves a truncated release at the final path.
log "compressing $WORK_QCOW to $OUT_XZ (xz $XZ_PRESET) ..."
# shellcheck disable=SC2086 # XZ_PRESET is a word list by design (-6e, -9e, ...)
xz -f $XZ_PRESET -c "$WORK_QCOW" > "$OUT_TMP"
mv -f "$OUT_TMP" "$OUT_XZ"

# The checksum sidecar lets a downloader verify the release without
# decompressing it; it is written after the rename, from the final
# file, and also renamed into place.
log "writing sha256 sidecar ..."
SHA_TMP="$OUT_XZ.sha256.tmp.$$"
( cd "$OUT_DIR" && sha256sum "$(basename "$OUT_XZ")" ) > "$SHA_TMP"
mv -f "$SHA_TMP" "$OUT_XZ.sha256"

# Relocation advice: the released image boots from the qcow2 directly,
# so the file a user copies is the decompressed .qcow2, not a raw .img.
log "wrote $OUT_XZ"
log "sha256: $OUT_XZ.sha256"
if [[ -n "$VERSION" ]]; then
    log "version $VERSION"
fi
# Keep the modified qcow2 alongside the release .xz so the qcow2 can be
# booted or inspected directly. WORK_TMP is cleaned up by the EXIT trap.
mv "$WORK_QCOW" "${OUT_XZ%.xz}"
log "kept qcow2 copy at ${OUT_XZ%.xz}"
