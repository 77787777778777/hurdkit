#!/usr/bin/env bash
# Smoke test for the hurdkit release image.
#
# Boots the released qcow2 through a throwaway CoW overlay (the release
# image itself is never modified), SSHs into the guest as root/hurdkit
# over the forwarded virtio-net port, mounts a virtio-9p host share
# (HOSTSHARE_PATH), generates an ssh keypair on the share (private key
# lands on the host), authorizes the public key for root, then syncs
# and poweroffs. The VM is then rebooted and login is confirmed using
# the private key from the hostshare. QEMU clean exit is the pass
# criterion for both phases.
#
# Usage: HOSTSHARE_PATH=<dir> [RELEASE_QCOW=<path>] scripts/release_smoke.sh
#
# HOSTSHARE_PATH defaults to $TMP_DIR/keys/. The generated ssh keypair
# lands there. RELEASE_QCOW defaults to img/hurdkit-release.qcow2
# relative to the repository root.
#
# Set KEEP_TMPDIR to preserve the scratch directory (for post-mortem
# inspection of QEMU logs and ssh output).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# --- argument parsing -----------------------------------------------------

RELEASE_QCOW="${RELEASE_QCOW:-$REPO_ROOT/img/hurdkit-release.qcow2}"
RELEASE_QCOW="$(readlink -f "$RELEASE_QCOW")"
if [[ ! -f "$RELEASE_QCOW" ]]; then
    echo "release_smoke: not a file: $RELEASE_QCOW" >&2
    exit 2
fi

# --- tools ----------------------------------------------------------------

for tool in qemu-system-x86_64 qemu-img ssh sshpass readlink grep; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "release_smoke: required tool missing: $tool" >&2
        exit 1
    fi
done

QEMU_ACCEL=()
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
    QEMU_ACCEL=(-enable-kvm -cpu host)
else
    QEMU_ACCEL=(-cpu max)
fi

MEM_MB="${SMOKE_MEM_MB:-2048}"
SSH_PORT="${SMOKE_SSH_PORT:-2222}"
SSH_BASE_OPTS=(
    -o StrictHostKeyChecking=no
    -o UserKnownHostsFile=/dev/null
    -o ConnectTimeout=5
    -o ServerAliveInterval=2
    -o ServerAliveCountMax=3
    -o ConnectionAttempts=1
    -o BatchMode=no
    -n
    -p "$SSH_PORT"
    root@localhost
)

# --- scratch directory ----------------------------------------------------

TMP_DIR="$(mktemp -d -t release-smoke.XXXXXX)"
cleanup() {
    if [[ -n "${QEMU_PID:-}" ]] && kill -0 "$QEMU_PID" 2>/dev/null; then
        kill "$QEMU_PID" 2>/dev/null || true
        wait "$QEMU_PID" 2>/dev/null || true
    fi
    if [[ -z "${KEEP_TMPDIR:-}" ]]; then
        rm -rf "$TMP_DIR"
    else
        log "KEEP_TMPDIR set; scratch directory preserved at $TMP_DIR"
    fi
}
trap cleanup EXIT

OVERLAY="$TMP_DIR/smoke.qcow2"

# --- virtio-9p host share -------------------------------------------------

HOSTSHARE_PATH="${HOSTSHARE_PATH:-$TMP_DIR/keys}"
HOSTSHARE_PATH="$(readlink -f "$HOSTSHARE_PATH")"
if [[ ! -d "$HOSTSHARE_PATH" ]]; then
    mkdir -p "$HOSTSHARE_PATH"
fi

SSH_KEY="$HOSTSHARE_PATH/id_ecdsa"
SSH_PUB="$HOSTSHARE_PATH/id_ecdsa.pub"

# --- helpers --------------------------------------------------------------

log() {
    printf '%s release_smoke: %s\n' "$(date '+%H:%M:%S')" "$*"
}
log "scratch directory: $TMP_DIR"

# ssh_password <command>: run a command over password auth, retrying while
# QEMU is alive. Returns 0 when the ssh connection succeeds.
ssh_password() {
    local cmd="$1" attempt
    for attempt in $(seq 1 60); do
        if ! kill -0 "$QEMU_PID" 2>/dev/null; then
            return 1
        fi
        if timeout 30 sshpass -f "$TMP_DIR/password" ssh "${SSH_BASE_OPTS[@]}" \
            -o PreferredAuthentications=password \
            -o PasswordAuthentication=yes \
            "$cmd" >/dev/null 2>&1; then
            return 0
        fi
        sleep 2
    done
    return 1
}

# ssh_key <command>: run a command over pubkey auth, retrying while QEMU
# is alive. Returns 0 when the ssh connection succeeds.
ssh_key() {
    local cmd="$1" attempt
    for attempt in $(seq 1 60); do
        if ! kill -0 "$QEMU_PID" 2>/dev/null; then
            return 1
        fi
        if timeout 30 ssh -i "$SSH_KEY" "${SSH_BASE_OPTS[@]}" \
            -o PreferredAuthentications=publickey \
            -o PubkeyAuthentication=yes \
            "$cmd" >/dev/null 2>&1; then
            return 0
        fi
        sleep 2
    done
    return 1
}

# wait_poweroff: wait for QEMU to exit after guest poweroff. Returns 0
# on clean exit, 1 on timeout.
wait_poweroff() {
    local _
    for _ in $(seq 1 60); do
        if ! kill -0 "$QEMU_PID" 2>/dev/null; then
            wait "$QEMU_PID" 2>/dev/null || true
            return 0
        fi
        sleep 2
    done
    return 1
}

# launch_qemu <logfile>: start QEMU in the background, set QEMU_PID.
launch_qemu() {
    local log="$1"
    rm -f "$TMP_DIR/qemu.pid"
    log "launching QEMU (mem=${MEM_MB}M, ssh port=$SSH_PORT)"
    qemu-system-x86_64 \
        "${QEMU_ACCEL[@]}" \
        -smp 1 \
        -m "${MEM_MB}M" \
        -drive "file=$OVERLAY,if=none,id=hd0,format=qcow2,cache=writeback" \
        -device "virtio-blk-pci,drive=hd0,disable-legacy=off,addr=0x5" \
        -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22" \
        -device "virtio-net-pci,netdev=net0,disable-legacy=off,addr=0x6" \
        -fsdev "local,id=hostshare,path=$HOSTSHARE_PATH,security_model=none" \
        -device "virtio-9p-pci,fsdev=hostshare,mount_tag=hostshare,disable-legacy=off,addr=0x9" \
        -nographic \
        -pidfile "$TMP_DIR/qemu.pid" \
        > "$log" 2>&1 &
    QEMU_PID=$!
    # Give QEMU a moment to bind the socket and write the pidfile.
    sleep 1
    if ! kill -0 "$QEMU_PID" 2>/dev/null; then
        log "QEMU failed to start; log follows"
        cat "$log" >&2
        exit 1
    fi
}

# --- create CoW overlay over the release qcow2 ----------------------------

log "creating CoW overlay over $RELEASE_QCOW ..."
qemu-img create -f qcow2 -b "$RELEASE_QCOW" -F qcow2 "$OVERLAY" >/dev/null

# --- ssh password file (fed to sshpass, no TTY needed) -------------------

echo "hurdkit" > "$TMP_DIR/password"

# --- phase 1: generate keypair, authorize pubkey, poweroff ----------------

log "phase 1: generate ssh keypair on hostshare ..."
launch_qemu "$TMP_DIR/qemu-phase1.log"

if ! ssh_password 'true'; then
    log "phase 1: password ssh login failed; qemu log follows"
    cat "$TMP_DIR/qemu-phase1.log" >&2
    exit 1
fi
log "phase 1: password login confirmed"

# Authorize the generated key, then turn off root password login the
# way a user would: edit the sshd drop-in that enabled password login
# so only public-key root logins are accepted.
timeout 120 sshpass -f "$TMP_DIR/password" ssh "${SSH_BASE_OPTS[@]}" \
    -o PreferredAuthentications=password \
    -o PasswordAuthentication=yes \
    'settrans -c /dev/virtio-9p0 /hurd/virtio-9p --mount-tag=hostshare &&
    settrans -c /mnt /hurd/9pfs /dev/virtio-9p0 &&
    ssh-keygen -t ecdsa -b 384 -f /mnt/id_ecdsa -N "" &&
    cat /mnt/id_ecdsa.pub >> /root/.ssh/authorized_keys &&
    sed -i "s/^PermitRootLogin .*/PermitRootLogin prohibit-password/" /etc/ssh/sshd_config.d/10-local.conf &&
    sed -i "s/^PasswordAuthentication .*/PasswordAuthentication no/" /etc/ssh/sshd_config.d/10-local.conf &&
    grep -q "^PermitRootLogin prohibit-password" /etc/ssh/sshd_config.d/10-local.conf &&
    grep -q "^PasswordAuthentication no" /etc/ssh/sshd_config.d/10-local.conf &&
    (syncfs -s; poweroff)' >"$TMP_DIR/phase1.out" 2>"$TMP_DIR/phase1.err" || true

if ! wait_poweroff; then
    log "phase 1: guest did not power off in time"
    cat "$TMP_DIR/phase1.out" >&2
    cat "$TMP_DIR/phase1.err" >&2
    cat "$TMP_DIR/qemu-phase1.log" >&2
    exit 1
fi
log "phase 1: guest powered off cleanly"

# --- verify the keypair materialized on the host --------------------------

if [[ ! -f "$SSH_KEY" ]]; then
    log "phase 1: private key not found on hostshare at $SSH_KEY"
    exit 1
fi
if [[ ! -f "$SSH_PUB" ]]; then
    log "phase 1: public key not found on hostshare at $SSH_PUB"
    exit 1
fi
log "phase 1: keypair verified on hostshare ($SSH_KEY, $SSH_PUB)"

# --- phase 2: reboot and confirm key-based login --------------------------

log "phase 2: confirm key-based login ..."
launch_qemu "$TMP_DIR/qemu-phase2.log"

if ! ssh_key 'true'; then
    log "phase 2: key-based ssh login failed; qemu log follows"
    cat "$TMP_DIR/qemu-phase2.log" >&2
    exit 1
fi
log "phase 2: key-based login confirmed"

# Confirm root password login is now disabled. Limit to one password
# prompt and require an authentication denial, so a dropped connection
# cannot be mistaken for a rejected password.
if timeout 30 sshpass -f "$TMP_DIR/password" ssh "${SSH_BASE_OPTS[@]}" \
    -o PreferredAuthentications=password \
    -o PasswordAuthentication=yes \
    -o NumberOfPasswordPrompts=1 \
    true >"$TMP_DIR/password.out" 2>"$TMP_DIR/password.err"; then
    log "phase 2: root password login unexpectedly succeeded"
    exit 1
fi
if ! grep -q 'Permission denied' "$TMP_DIR/password.err"; then
    log "phase 2: root password login failed without an authentication denial"
    cat "$TMP_DIR/password.out" >&2
    cat "$TMP_DIR/password.err" >&2
    cat "$TMP_DIR/qemu-phase2.log" >&2
    exit 1
fi
log "phase 2: root password login correctly rejected"

timeout 60 ssh -i "$SSH_KEY" "${SSH_BASE_OPTS[@]}" \
    -o PreferredAuthentications=publickey \
    -o PubkeyAuthentication=yes \
    'ps -euf && echo OK' >"$TMP_DIR/phase2.out" 2>"$TMP_DIR/phase2.err" || true

if ! grep -q 'OK' "$TMP_DIR/phase2.out"; then
    log "phase 2: ssh command did not confirm OK"
    cat "$TMP_DIR/phase2.out" >&2
    cat "$TMP_DIR/phase2.err" >&2
    cat "$TMP_DIR/qemu-phase2.log" >&2
    exit 1
fi
# proxy-defpager only stays alive when the default pager is set, which
# on this image requires swapon to accept the swap signature page and
# autostart mach-defpager. Its absence means swap activation regressed.
if ! grep -qF '/hurd/proxy-defpager' "$TMP_DIR/phase2.out"; then
    log "phase 2: /hurd/proxy-defpager is not running"
    cat "$TMP_DIR/phase2.out" >&2
    cat "$TMP_DIR/phase2.err" >&2
    cat "$TMP_DIR/qemu-phase2.log" >&2
    exit 1
fi
log "phase 2: remote command confirmed OK"

# Power off on a separate connection so shutdown cannot tear down the
# connection carrying the OK output before it is flushed.
timeout 30 ssh -i "$SSH_KEY" "${SSH_BASE_OPTS[@]}" \
    -o PreferredAuthentications=publickey \
    -o PubkeyAuthentication=yes \
    '(syncfs -s; poweroff)' >"$TMP_DIR/phase2-poweroff.out" 2>"$TMP_DIR/phase2-poweroff.err" || true

if ! wait_poweroff; then
    log "phase 2: guest did not power off in time"
    cat "$TMP_DIR/phase2-poweroff.out" >&2
    cat "$TMP_DIR/phase2-poweroff.err" >&2
    cat "$TMP_DIR/qemu-phase2.log" >&2
    exit 1
fi
log "phase 2: guest powered off cleanly"

log "smoke test passed"
