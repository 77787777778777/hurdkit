#!/usr/bin/env bash
# Check or repair the ext2 root filesystem of a disk image in place.
#
# The image may be a raw file or a qcow2 file with a backing chain.  A qcow2
# image is served by qemu-nbd and nbdfuse exposes that server as a plain file
# with the raw content of the disk; e2fsck opens the partition inside that
# file by its byte offset ("FILE?offset=BYTES", see scripts/partition.sh),
# and its writes travel through the chain back into the original image.  A
# raw image needs no chain: e2fsck opens the partition inside the image file
# itself.  Either way no loop device, no root privileges and no conversion
# to a raw file are needed.
#
# The GNU/Hurd root filesystem is ext2 without a journal, so a guest that was
# shut down without a clean unmount leaves the inode and block bitmaps out of
# sync with the inode table.  The metadata is intact and only the bookkeeping
# is stale, so e2fsck repairs such an image completely.
#
# Usage: fsck_qcow2.sh [--check|--repair] <image> [partition-number]
#
#   --check    report the state of the filesystem, change nothing
#              (default; exits 0 when the filesystem is clean)
#   --repair   fix the filesystem, then verify that it is clean
#
# With ALL_DISK=1 in the environment the image is checked as a whole:
# the partition table lookup is skipped and e2fsck opens the raw disk
# content directly.  Use it for unpartitioned disks such as the VM's
# aux scratch disk: ALL_DISK=1 fsck_qcow2.sh image.qcow2
#
# The image must not be in use elsewhere: qemu-nbd takes an exclusive lock
# on it.

set -euo pipefail

MODE="check"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --check)  MODE="check"; shift ;;
        --repair) MODE="repair"; shift ;;
        -h|--help)
            sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        --) shift; break ;;
        -*)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
        *) break ;;
    esac
done

IMG="${1:?Usage: $0 [--check|--repair] <image> [partition-number]}"
PART_NUM="${2:-2}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/partition.sh
source "$SCRIPT_DIR/partition.sh"
# shellcheck source=scripts/nbd_image.sh
source "$SCRIPT_DIR/nbd_image.sh"

if [[ ! -f "$IMG" ]]; then
    echo "Image not found: $IMG" >&2
    exit 1
fi

if [[ "${ALL_DISK:-0}" == "1" ]]; then
    # The whole disk is one filesystem (no partition table to walk).
    if ! nbd_require_tools e2fsck qemu-img; then
        echo "required to check the filesystem" >&2
        exit 1
    fi
else
    if ! nbd_require_tools e2fsck qemu-img partx; then
        echo "required to check the filesystem" >&2
        exit 1
    fi
fi

# The image format is needed for qemu-nbd; the file name gives no hint.
# The format is parsed from the plain output instead of the JSON output,
# so that the script does not need jq.
if ! IMAGE_FORMAT="$(nbd_image_format "$IMG")"; then
    echo "Could not determine the format of $IMG" >&2
    exit 1
fi

TMP_DIR="$(mktemp -d)"
MNT_DIR="$TMP_DIR/mnt"
SOCKET="$TMP_DIR/nbd.sock"
QEMU_NBD_PID=""
NBDFUSE_PID=""
# The file with the raw content of the disk: the image itself when it is a
# raw image, the file that nbdfuse exposes otherwise.
DISK_FILE=""

# Teardown via the shared library: unmount the nbdfuse view first
# (the FUSE daemon has to stop before its mount point can be removed;
# it mounts a file, registered at the parent on nbdfuse 1.x), then stop
# the daemons with graceful-shutdown grace.
cleanup() {
    if [[ -n "$NBDFUSE_PID" ]]; then
        nbd_unmount_file "$MNT_DIR/disk.raw"
        nbd_stop_daemon "$NBDFUSE_PID"
    fi
    nbd_stop_daemon "$QEMU_NBD_PID"
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

if [[ "$IMAGE_FORMAT" == "raw" ]]; then
    # A raw image is the disk content already.
    DISK_FILE="$IMG"
else
    if ! nbd_require_tools qemu-nbd nbdfuse; then
        echo "required to check a $IMAGE_FORMAT image" >&2
        exit 1
    fi

    mkdir -p "$MNT_DIR"
    DISK_FILE="$MNT_DIR/disk.raw"

    if ! nbd_start "$IMG" "$IMAGE_FORMAT" "$SOCKET" "$DISK_FILE" "$TMP_DIR"; then
        exit 1
    fi
    QEMU_NBD_PID="$NBD_QEMU_NBD_PID"
    NBDFUSE_PID="$NBD_NBDFUSE_PID"

fi

# The name under which e2fsck opens the partition inside the disk file:
# "<disk file>?offset=<byte offset of the partition>".  With ALL_DISK=1
# the raw disk file itself is the target (unpartitioned image).
if [[ "${ALL_DISK:-0}" == "1" ]]; then
    PART_FILE="$DISK_FILE"
    TARGET_DESC="whole disk"
elif ! PART_FILE="$(partition_target "$DISK_FILE" "$PART_NUM")"; then
    echo "Partition $PART_NUM not found in $IMG" >&2
    exit 1
else
    TARGET_DESC="partition $PART_NUM"
fi

if [[ "$MODE" == "check" ]]; then
    # -f: the filesystem is not mounted, but it may carry the "needs
    # recovery" flag; -n: answer no to every question, change nothing.
    set +e
    e2fsck -fn "$PART_FILE"
    FSCK_RC=$?
    set -e
    if (( FSCK_RC & ~1 )); then
        echo "Filesystem of $IMG is not clean (e2fsck status $FSCK_RC)" >&2
        exit 1
    fi
    echo "Filesystem of $IMG is clean"
    exit 0
fi

# -f: the filesystem is not mounted, but it carries the "needs recovery"
# flag; -y: answer every question with yes so that the repair is not
# interactive.
#
# e2fsck exits with 1 when it corrected errors and with 2 when it corrected
# errors and the filesystem should be rebooted; both are success here.
echo "Repairing $TARGET_DESC of $IMG"
set +e
e2fsck -fy "$PART_FILE"
FSCK_RC=$?
set -e
if (( FSCK_RC & ~3 )); then
    echo "e2fsck failed with status $FSCK_RC" >&2
    exit 1
fi

# The writes have to reach the image before the daemons are stopped.
sync "$DISK_FILE"

# Verify the repaired filesystem.
e2fsck -fn "$PART_FILE"

echo "Filesystem repaired: $IMG"
