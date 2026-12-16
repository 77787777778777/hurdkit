#!/usr/bin/env bash
# Real-workload counter baseline on the counters kernel:
# boot -> snapshot(A) -> workload -> snapshot(B); delta = B-A.
# Workload: login shell commands + /hurd listing + a small tar
# create/extract in /tmp (ext2fs + pflocal + proc + exec RPCs).
# Results: img/tmp/results/baseline-<timestamp>.log (+ .jsonl deltas computed host-side via jq if present).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BASELINE_IMG="${BASELINE_IMG:-${REPO_ROOT}/img/hurd.kernel.counters.qcow2}"
SSH_HOST="${SSH_HOST:-127.0.0.1}"
SSH_PORT="${SSH_PORT:-2222}"
REUSE="${REUSE:-0}"
TMP_DIR="${REPO_ROOT}/img/tmp"
mkdir -p "$TMP_DIR"
RESULTS_DIR="${TMP_DIR}/results"
mkdir -p "$RESULTS_DIR"
RESULTS_FILE="${RESULTS_DIR}/baseline-$(date +%Y%m%d-%H%M%S).log"
{
    echo "baseline run: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    echo "  image: $BASELINE_IMG"
    echo "  host: $SSH_HOST:$SSH_PORT"
} | tee "$RESULTS_FILE"
VT_NAME="run-baseline"
VT_TMP_DIR="$TMP_DIR"
VT_QEMU_LOG="${TMP_DIR}/run-baseline-qemu.log"
VT_PIDFILE="${TMP_DIR}/run-baseline-qemu.pid"
VT_SSH_HOST="$SSH_HOST"
VT_SSH_PORT="$SSH_PORT"
VT_SSH_KEY="${REPO_ROOT}/img/keys/root_p384"
VT_BASE_IMG="$BASELINE_IMG"
VT_RERUN_HINT="rerun against the running guest with: REUSE=1 $0"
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
    vt_boot -smp 1
fi
SSH_PORT="$VT_SSH_PORT"
scp -P "$SSH_PORT" -i "$VT_SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o LogLevel=ERROR -o ConnectTimeout=10 "$BUILD_DIR/rpc_bench" root@"$SSH_HOST:/tmp/rpc_bench" || FAILED=1
SSH_OPTS=(-i "$VT_SSH_KEY" -p "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o LogLevel=ERROR -o ConnectTimeout=10)
guest() {
    timeout "${BASELINE_STEP_TIMEOUT:-120}" ssh "${SSH_OPTS[@]}" root@"$SSH_HOST" "$1" 2>&1
}
snap() {
    local label="$1"
    echo "--- snapshot $label ---" | tee -a "$RESULTS_FILE"
    guest "/tmp/rpc_bench snapshot" | tee -a "$RESULTS_FILE"
}
snap A-boot
echo "baseline: workload (ls, ps, tar x2 in /tmp)..." | tee -a "$RESULTS_FILE"
guest "ls /hurd >/dev/null; ls / >/dev/null; ps aux >/dev/null 2>&1 || true; sync" | tee -a "$RESULTS_FILE" || true
# Small deterministic tar workload (bounded, /tmp only).
guest "rm -rf /tmp/basework && mkdir -p /tmp/basework/a/b/c && head -c 65536 /dev/zero > /tmp/basework/a/b/f1 && head -c 4096 /dev/zero > /tmp/basework/a/b/c/f2 && tar -cf /tmp/basework.tar -C /tmp/basework a && rm -rf /tmp/basework/a && tar -xf /tmp/basework.tar -C /tmp/basework && ls -R /tmp/basework >/dev/null && sync" 2>&1 | tee -a "$RESULTS_FILE" || echo "workload tar step failed rc=$?" | tee -a "$RESULTS_FILE"
snap B-after-workload
echo "baseline: delta B-A (python)..." | tee -a "$RESULTS_FILE"
python3 - "$RESULTS_FILE" <<'PY' | tee -a "$RESULTS_FILE"
import json,sys
path=sys.argv[1]
snaps={}
for line in open(path):
    line=line.strip()
    if line.startswith('{"phase":"rpc_bench_snapshot_counters"'):
        try: snaps[len(snaps)]=json.loads(line)
        except Exception: pass
vals=list(snaps.values())
if len(vals)>=2 and vals[0].get("available") and vals[-1].get("available"):
    a,b=vals[0],vals[-1]
    keys=[k for k in b if k not in ("phase","available")]
    delta={k:b[k]-a.get(k,0) for k in keys}
    print(json.dumps({"phase":"baseline_delta_B_minus_A",**delta}))
    tot=delta.get("msg_block_fast",0)+delta.get("msg_block_slow",0)+delta.get("msg_block_exc",0)
    print(f"(msg_block total={tot} fast={delta.get('msg_block_fast')} slow={delta.get('msg_block_slow')} exc={delta.get('msg_block_exc')})")
    print(f"(handoff hits={delta.get('handoff_hits')} misses={delta.get('handoff_misses')} invoke_csw={delta.get('invoke_csw')} invoke_hits={delta.get('invoke_hits')})")
else:
    print("baseline_delta unavailable (need two available snapshots)")
PY
timeout 30 ssh "${SSH_OPTS[@]}" root@"$SSH_HOST" "poweroff" 2>&1 || true
vt_wait_poweroff || true
echo "results: $RESULTS_FILE" | tee -a "$RESULTS_FILE"
