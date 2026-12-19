#!/usr/bin/env bash
# Verify that a qcow2 base image is a prepared offline base, without
# modifying it and without copying it.
#
#   check_base.sh <base.qcow2> [root_password]
#
# debugfs needs a raw disk image, so (like fsck_qcow2.sh) the image is
# served by qemu-nbd and exposed as a raw file by nbdfuse: debugfs then
# reads the partition through that file and no full-image conversion to
# a temporary raw copy is needed. The whole check is read-only:
# qemu-nbd is started with --read-only (it takes no write lock on the
# image, so a base image shared between checkouts can be verified while
# another checkout boots from it), nbdfuse only serves reads, and
# debugfs is used without -w. The verification itself is
# prepare_base.sh --check: it checks the GRUB serial-console settings,
# /etc/default/grub, the sshd drop-in, /run/lock and the root password
# hash in /etc/shadow.
#
# A raw image is checked directly, without the nbd detour.
#
# Exits 0 when the image is prepared, 1 otherwise. Use this before
# reusing a base image that the Makefile timestamps cannot vouch for,
# for example one copied or linked in from another checkout or machine.

set -euo pipefail

BASE_IMG="${1:?Usage: $0 <base.qcow2> [root_password]}"
ROOT_PASSWORD="${2:-${ROOT_PASSWORD:-hurdkit}}"
# The root filesystem is this partition of the disk image.
ROOT_PARTITION=2

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/nbd_image.sh
source "$SCRIPT_DIR/nbd_image.sh"

if [[ ! -f "$BASE_IMG" ]]; then
    echo "Base image not found: $BASE_IMG" >&2
    exit 1
fi

if ! nbd_require_tools qemu-img; then
    echo "required to verify a base image" >&2
    exit 1
fi

# The image format is needed for qemu-nbd; the file name gives no hint.
# The format is parsed from the plain output instead of the JSON output,
# so that the script does not need jq. The qemu-img info call proves the
# image is readable; it does not modify it.
if ! IMAGE_FORMAT="$(nbd_image_format "$BASE_IMG")"; then
    echo "Could not determine the format of $BASE_IMG" >&2
    exit 1
fi

if [[ "$IMAGE_FORMAT" == "raw" ]]; then
    # A raw image is the disk content already: check it in place.
    exec bash "$SCRIPT_DIR/prepare_base.sh" --check "$BASE_IMG" "$ROOT_PASSWORD"
fi

if ! nbd_require_tools qemu-nbd nbdfuse; then
    echo "required to verify a $IMAGE_FORMAT base image without copying it" >&2
    exit 1
fi

TMP_DIR="$(mktemp -d)"
MNT_DIR="$TMP_DIR/mnt"
SOCKET="$TMP_DIR/nbd.sock"
QEMU_NBD_PID=""
NBDFUSE_PID=""

# Teardown via the shared library (graceful daemon shutdown,
# parent-aware FUSE unmount for nbdfuse 1.x).
cleanup() {
    if [[ -n "$NBDFUSE_PID" ]]; then
        nbd_unmount_file "$MNT_DIR/disk.raw"
        nbd_stop_daemon "$NBDFUSE_PID"
    fi
    nbd_stop_daemon "$QEMU_NBD_PID"
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

mkdir -p "$MNT_DIR"
DISK_FILE="$MNT_DIR/disk.raw"

if ! nbd_start "$BASE_IMG" "$IMAGE_FORMAT" "$SOCKET" "$DISK_FILE" "$TMP_DIR" readonly; then
    exit 1
fi
QEMU_NBD_PID="$NBD_QEMU_NBD_PID"
NBDFUSE_PID="$NBD_NBDFUSE_PID"

# The verification reads the root partition through the exposed raw
# file; prepare_base.sh --check itself scripts/partition.sh-based and
# read-only, so nothing writes to the image here. The failures it
# prints name the temporary disk file, so report the real image name.
if bash "$SCRIPT_DIR/prepare_base.sh" --check "$DISK_FILE" "$ROOT_PASSWORD"; then
    echo "OK: $BASE_IMG is a prepared base image (offline changes present, root password matches)"
    exit 0
fi
echo "NOT prepared: $BASE_IMG (see the FAIL lines above)" >&2
exit 1
