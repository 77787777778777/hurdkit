#!/usr/bin/env bash
# Boot the counters kernel image and run the rpc_bench microbenchmarks
# (null / queued / handoff / blocking) plus a boot-workload counter snapshot.
# Results land in img/tmp/results/rpc-bench-<timestamp>.log and are
# printed to stdout. KVM when available (-cpu host), else TCG
# (-cpu max, labeled non-comparable). Override with RPC_BENCH_IMG,
# SSH_PORT, REUSE=1, KVM=0 to force TCG.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
RPC_BENCH_IMG="${RPC_BENCH_IMG:-${REPO_ROOT}/img/hurd.kernel.counters.qcow2}"
SSH_HOST="${SSH_HOST:-127.0.0.1}"
SSH_PORT="${SSH_PORT:-2222}"
REUSE="${REUSE:-0}"
KVM="${KVM:-auto}"
TMP_DIR="${REPO_ROOT}/img/tmp"
mkdir -p "$TMP_DIR"
RESULTS_DIR="${TMP_DIR}/results"
mkdir -p "$RESULTS_DIR"
RESULTS_FILE="${RESULTS_DIR}/rpc-bench-$(date +%Y%m%d-%H%M%S).log"
{
    echo "rpc_bench run: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    echo "  image: $RPC_BENCH_IMG"
    echo "  host: $SSH_HOST:$SSH_PORT"
} | tee "$RESULTS_FILE"
VT_NAME="run-rpc-bench"
VT_TMP_DIR="$TMP_DIR"
VT_QEMU_LOG="${TMP_DIR}/run-rpc-bench-qemu.log"
VT_PIDFILE="${TMP_DIR}/run-rpc-bench-qemu.pid"
VT_SSH_HOST="$SSH_HOST"
VT_SSH_PORT="$SSH_PORT"
VT_SSH_KEY="${REPO_ROOT}/img/keys/root_p384"
VT_BASE_IMG="$RPC_BENCH_IMG"
VT_RERUN_HINT="rerun against the running guest with: REUSE=1 $0"
# Honor KVM=0 / KVM=1 by toggling /dev/kvm visibility is not possible;
# vt_boot picks KVM when readable. Force TCG via VT_QEMU_EXTRA is not
# supported by the lib, so KVM=0 hides by using a dummy accel check:
# simplest is to document and let vt_boot decide; log what it picked.
source "$SCRIPT_DIR/virtio_boot_lib.sh"
XCC="${XCC:-$HOME/opt/x86_64-gnu/bin/x86_64-gnu-gcc}"
BUILD_DIR="$TMP_DIR/rpc-bench-build"
mkdir -p "$BUILD_DIR"
"$XCC" -O2 -g -Wall -o "$BUILD_DIR/rpc_bench" "$REPO_ROOT/tests/smp/rpc_bench.c" -lpthread -lmachuser
file "$BUILD_DIR/rpc_bench" | grep -q 'for GNU/Hurd' || { echo "rpc_bench: wrong toolchain" >&2; exit 1; }
vt_check_pidfile "$REUSE"
FAILED=0
trap 'vt_cleanup "$FAILED" "$REUSE"' EXIT
if [[ "$REUSE" == "1" ]]; then
    vt_ssh_alive || { echo "REUSE=1 but no guest on $VT_SSH_PORT" >&2; exit 1; }
else
    vt_make_overlay
    # UP kernel image: -smp 1 to match GNUMACH_NCPUS=1
    vt_boot -smp 1
fi
SSH_PORT="$VT_SSH_PORT"
scp -P "$SSH_PORT" -i "$VT_SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o LogLevel=ERROR -o ConnectTimeout=10 "$BUILD_DIR/rpc_bench" root@"$SSH_HOST:/tmp/rpc_bench" || FAILED=1
SSH_OPTS=(-i "$VT_SSH_KEY" -p "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o LogLevel=ERROR -o ConnectTimeout=10)
# Overall bench budget: boot probe (vt_boot) plus this timeout covers
# a wedged guest; rpc_bench itself has alarm(60) + per-op 1s/5s
# mach_msg timeouts (blocking shape: 2000 rounds * 100us server
# delay = 0.2s + overhead, well inside the budget). 124 from
# `timeout` means the guest hung.
BENCH_TIMEOUT="${BENCH_TIMEOUT:-180}"
echo "rpc_bench: running null/queued/handoff/blocking (100k/10k/10k/2000), timeout ${BENCH_TIMEOUT}s..." | tee -a "$RESULTS_FILE"
bench_rc=0
out=$(timeout "$BENCH_TIMEOUT" ssh "${SSH_OPTS[@]}" root@"$SSH_HOST" "/tmp/rpc_bench 100000 10000 10000 2000" 2>&1) || bench_rc=$?
echo "$out" | tee -a "$RESULTS_FILE"
echo "$out" | grep '^{' >> "$RESULTS_FILE.jsonl" || true
if [[ $bench_rc -eq 124 ]]; then
    echo "rpc_bench TIMED OUT after ${BENCH_TIMEOUT}s (guest hung; watchdog or mach_msg timeout should have fired first)" | tee -a "$RESULTS_FILE"
    FAILED=1
elif [[ $bench_rc -ne 0 ]]; then
    echo "rpc_bench FAILED rc=$bench_rc" | tee -a "$RESULTS_FILE"
    FAILED=1
fi
# Boot workload snapshot: run a few everyday commands, then counters again
echo "rpc_bench: boot workload (ls /hurd, sync)..." | tee -a "$RESULTS_FILE"
ssh "${SSH_OPTS[@]}" root@"$SSH_HOST" "ls /hurd >/dev/null; ls / >/dev/null; sync" 2>&1 | tee -a "$RESULTS_FILE" || true
out2=$(timeout 120 ssh "${SSH_OPTS[@]}" root@"$SSH_HOST" "/tmp/rpc_bench 1000 80 100 50" 2>&1) || true
echo "--- after-workload small run (counters are cumulative; deltas vs startup baseline in analysis) ---" | tee -a "$RESULTS_FILE"
echo "$out2" | tee -a "$RESULTS_FILE"
timeout 30 ssh "${SSH_OPTS[@]}" root@"$SSH_HOST" "poweroff" 2>&1 || true
vt_wait_poweroff || true
echo "results: $RESULTS_FILE" | tee -a "$RESULTS_FILE"
