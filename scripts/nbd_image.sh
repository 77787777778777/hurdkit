#!/usr/bin/env bash
# Shared qemu-nbd + nbdfuse lifecycle for the image scripts
# (mount_image.sh, fsck_qcow2.sh, unmount_image.sh, hurd_vm.sh).
# Sourced, never executed directly.
#
# A qcow2/raw disk image is served offline by starting two daemons:
# qemu-nbd serves the image contents on a Unix socket (taking an
# exclusive lock, so the image must not be in use elsewhere), and
# nbdfuse exposes that server as a plain file with the raw disk
# content.  Tools such as e2fsck/debugfs/fuse2fs then open the
# partition inside that file by byte offset (see partition.sh) and
# their writes travel back through the chain into the image.
#
# The helpers here own startup polling, daemon shutdown grace, and
# FUSE teardown so the lifecycle cannot drift between callers.  They
# deliberately communicate results through globals (NBD_*_PID) rather
# than stdout: callers must not invoke them in command substitution,
# which would run them in a subshell and lose both the globals and
# daemon parenthood.

# nbd_image_format <image>
# Print the image format ("qcow2", "raw", ...) as `qemu-img info`
# reports it; the file name gives no reliable hint because images may
# carry backing chains.  Parsed from the plain output instead of JSON
# so callers do not need jq.  Fails (status 1, nothing printed) when
# the format cannot be determined.
nbd_image_format() {
    local image="$1" format
    format="$(qemu-img info "$image" 2>/dev/null | sed -n 's/^file format: \(.*\)$/\1/p')"
    [[ -n "$format" ]] || return 1
    printf '%s\n' "$format"
}

# nbd_require_tools <tool...>
# Fail with a caller-neutral message when any tool is missing.
nbd_require_tools() {
    local tool
    for tool in "$@"; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            echo "$tool is required" >&2
            return 1
        fi
    done
}

# nbd_wait_for <description> <test-command...>
# Poll the test every 0.2s for up to 10s (50 tries, the historical
# startup budget).  Returns 0 as soon as the test succeeds.
nbd_wait_for() {
    local description="$1"
    shift
    local _nbd_i
    for _nbd_i in $(seq 1 50); do
        if "$@"; then
            return 0
        fi
        sleep 0.2
    done
    echo "timed out waiting for $description" >&2
    return 1
}

# nbd_start <image> <format> <socket> <raw-file> <log-dir> [readonly]
# Start qemu-nbd (-k exclusive lock) and nbdfuse for one image,
# waiting for each to become ready.  Daemon logs go to
# <log-dir>/qemu-nbd.log and <log-dir>/nbdfuse.log and are dumped to
# stderr on failure.  Sets the globals NBD_QEMU_NBD_PID and
# NBD_NBDFUSE_PID.  On failure the daemons it already started are
# stopped again before returning, so a failed start never leaks a
# daemon holding the image lock; the globals are cleared.
nbd_start() {
    local image="$1" format="$2" socket="$3" raw_file="$4" log_dir="$5" readonly="${6:-}"
    NBD_QEMU_NBD_PID=""
    NBD_NBDFUSE_PID=""
    local -a nbd_opts=()
    if [[ "$readonly" == "readonly" ]]; then
        # --read-only: no write lock on the image and writes refused
        # at the NBD layer, so a shared base image can be verified
        # while another checkout boots from it.
        nbd_opts=(-r)
    fi

    qemu-nbd -k "$socket" "${nbd_opts[@]}" -f "$format" "$image" > "$log_dir/qemu-nbd.log" 2>&1 &
    NBD_QEMU_NBD_PID=$!
    if ! nbd_wait_for "qemu-nbd socket $socket" test -S "$socket"; then
        echo "qemu-nbd did not create its socket:" >&2
        cat "$log_dir/qemu-nbd.log" >&2
        nbd_stop_daemon "$NBD_QEMU_NBD_PID"
        NBD_QEMU_NBD_PID=""
        return 1
    fi

    nbdfuse "$raw_file" --unix "$socket" > "$log_dir/nbdfuse.log" 2>&1 &
    NBD_NBDFUSE_PID=$!
    if ! nbd_wait_for "nbdfuse file $raw_file" test -f "$raw_file"; then
        echo "nbdfuse did not create its file:" >&2
        cat "$log_dir/nbdfuse.log" >&2
        nbd_stop_daemon "$NBD_NBDFUSE_PID"
        nbd_stop_daemon "$NBD_QEMU_NBD_PID"
        NBD_QEMU_NBD_PID=""
        NBD_NBDFUSE_PID=""
        return 1
    fi
}

# nbd_stop_daemon <pid>
# Stop a helper daemon without letting cleanup hang forever and
# without discarding its last writes: SIGTERM first with a grace
# period (unconditional SIGKILL discards qemu-nbd's cache; it
# flushes on graceful shutdown), then SIGKILL when ignored
# (qemu-nbd can sit in a shutdown path as long as a client
# connection is still open), then reap.
nbd_stop_daemon() {
    local pid="$1"
    [[ -n "$pid" ]] || return 0
    kill "$pid" 2>/dev/null || true
    local _nbd_i
    for _nbd_i in $(seq 1 30); do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.1
    done
    kill -9 "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
}

# nbd_unmount_file <file>
# Unmount the nbdfuse view of one virtual file.  nbdfuse mounts a
# file, so the mount point is the file rather than its directory,
# but nbdfuse 1.x registers the mount at the parent directory, so
# try the parent first, then the file, lazy as the final fallback.
nbd_unmount_file() {
    local file="$1" parent
    parent="$(dirname "$file")"
    fusermount3 -u "$parent" 2>/dev/null \
        || fusermount3 -u "$file" 2>/dev/null \
        || fusermount -u "$parent" 2>/dev/null \
        || fusermount -u "$file" 2>/dev/null \
        || fusermount3 -uz "$parent" 2>/dev/null \
        || fusermount3 -uz "$file" 2>/dev/null \
        || fusermount -uz "$parent" 2>/dev/null \
        || fusermount -uz "$file" 2>/dev/null \
        || true
}
