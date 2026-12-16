/* rpc_bench.c — Mach trap / RPC latency microbenchmarks for Phase 0
 * measurement (see stuff/sysret_plan.md Phase 0 and
 * stuff/syscall_analysis.md Issue 16).
 *
 * Measures three shapes with per-op CLOCK_MONOTONIC timing:
 *   null     — mach_thread_self() (+ deallocate) loop; pure entry/exit
 *   queued   — send-only mach_msg to a port with nobody receiving,
 *              then drain; the port qlimit is raised to the kernel
 *              max (16) so sends queue instead of blocking on the
 *              default qlimit of 5, and every op carries a short
 *              timeout so a kernel wedge surfaces as a failure,
 *              not a hang
 *   handoff  — client/server ping-pong: server blocks in receive,
 *              client does combined SEND|RCV with OPTION_NONE per
 *              round (the only shape that reaches the fast
 *              handoff path, mach_msg.c:396/:806); timeouts are
 *              enforced by the alarm watchdog instead of mach_msg
 *              timeouts, since MACH_SEND_TIMEOUT|MACH_RCV_TIMEOUT
 *              forces the slow send/recv path (ipc_analysis.md
 *              Issue 6) and halves the round-trip rate. A wedge
 *              surfaces via watchdog _exit(2), not a hang.
 *   blocking — same client/server pair, but the server delays
 *              between receive and reply so the client's request
 *              queues (the fast path aborts to slow_send at
 *              mach_msg.c:787 when no receiver is waiting) and
 *              the server's later receive finds a queued message
 *              without blocking. The client uses separate traps:
 *              MACH_SEND_MSG (send-only path, mach_msg.c:1498)
 *              whose ipc_mqueue_send thread_go wakeup
 *              (ipc_mqueue.c:369) starts the server, then
 *              MACH_RCV_MSG blocks in mach_msg_receive_continue.
 *              The server replies with a combined SEND|RCV trap
 *              (mach_msg.c:396): the fast path requires a
 *              receiver queued on the server's own port, which
 *              is empty at send time, so it aborts to slow_send
 *              and wakes the client via thread_go — never
 *              thread_handoff. (A separate server send instead
 *              finds the client queued in imq_threads once it
 *              blocks, and the slow-path handoff at
 *              mach_msg.c:841 fires on about a third of rounds,
 *              which is exactly the contamination this shape
 *              exists to avoid; measured: 647 handoffs in 2000
 *              rounds with separate sends.) Every client wakeup
 *              therefore pays thread_invoke's full
 *              switch_context (sched_prim.c:817) instead of
 *              stack_handoff; server-side wakeups may still
 *              handoff via the combined trap's receive side but
 *              are not timed. This is the delayed-server shape
 *              real Hurd traffic hits whenever a server does
 *              work between requests, and it prices
 *              thread_go/thread_setrun + switch_context
 *              (ipc_analysis.md Issue 13) against the handoff
 *              shape's stack_handoff. The server delay is a
 *              busy-wait (see RPC_BENCH_BLOCKING_DELAY_CYCLES),
 *              not a sleep: Hurd nanosleep quantizes to ~20 ms
 *              ticks (timer_stress.c), which would dwarf the
 *              wakeup cost being measured. Subtract the delay to
 *              compare wakeup cost (see stuff/blocking_results.md).
 *
 * Reports min/mean/median/p95/p99/max per shape (ns/op) so timer
 * interrupts, VM exits, and scheduling noise do not hide behind a
 * single average. Also snapshots kernel counters via
 * HOST_COUNTERS_INFO (kern/host.c, flavor 6) before/after each
 * shape on --enable-counters kernels.
 *
 * Watchdog: alarm(60) by default (RPC_BENCH_WATCHDOG_SEC env
 * override); on expiry prints a JSON failure line and _exit(2) so
 * the harness timeout never has to kill a wedged guest process
 * blind. Every mach_msg carries a 1s timeout (5s for blocking-
 * receiver sends/receives); a timeout return fails the shape
 * immediately. The handoff shape alone uses OPTION_NONE and
 * relies on the watchdog, per above.
 *
 * Usage: rpc_bench [null_iters] [queued_iters] [handoff_iters]
 *                  [blocking_iters]
 *        rpc_bench snapshot   (absolute counters, for workload deltas)
 * Defaults: 100000 null, 10000 queued, 10000 handoff, 2000 blocking.
 * Output: one JSON line per shape plus a counters line. Blocking
 * rounds split client time into send-leg and receive-leg latencies
 * (rpc_bench_blocking_send / _recv) plus the combined round trip
 * (rpc_bench_blocking), so the queue+wakeup leg can be compared
 * against the handoff round trip without guessing.
 */

#include <mach/mach_types.h>
#include <mach/host_info.h>
#include <mach/message.h>
#include <hurd.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

/* HOST_COUNTERS_INFO snapshot (mirrors struct host_counters_info in
 * mach/host_info.h; duplicated here because the guest toolchain
 * headers predate the flavor). */
#define RPC_BENCH_HOST_COUNTERS_INFO 6

#define RPC_BENCH_TIMEOUT_MS 1000
#define RPC_BENCH_HANDOFF_TIMEOUT_MS 5000
#define RPC_BENCH_WATCHDOG_SEC 60

/* Server think time for the blocking shape, as a busy-wait loop
 * count. Must exceed one handoff round trip (~2 us measured, ~6000
 * cycles at a nominal 3 GHz) by a wide margin so the client
 * request is always queued before the server receives, and stay
 * small enough that thousands of rounds fit the watchdog
 * (2000 rounds * ~20000 cycles = ~13 ms). A busy-wait is used
 * instead of nanosleep because Hurd timer granularity is ~10-20 ms
 * (HZ=100; see timer_stress.c), which would swamp the ~us wakeup
 * cost being measured. The loop also yields periodically so the
 * client thread gets scheduled to queue its next request. */
#define RPC_BENCH_BLOCKING_DELAY_CYCLES 20000ULL
#define RPC_BENCH_BLOCKING_YIELD_EVERY 2000ULL
#define RPC_BENCH_BLOCKING_TIMEOUT_MS 5000

struct rpc_bench_counters {
    int invoke_hits;
    int invoke_misses;
    int invoke_csw;
    int handoff_hits;
    int handoff_misses;
    int msg_block_fast;
    int msg_block_slow;
    int msg_block_exc;
    int mqueue_send_block;
    int mqueue_receive_block_user;
    int exception_raise_block;
    int ast_taken_block;
    int swtch_block;
    int thread_switch_block;
    int thread_switch_handoff;
    int vm_fault_block_user;
    int vm_page_wait_block_user;
    /* Appended at the end (kernel HOST_COUNTERS_INFO grew from
     * 17 to 19 slots); read_counters() zero-fills the tail when
     * an older kernel returns the short count. */
    int pv_eoi_hits;
    int pv_eoi_misses;
    /* Slot 20: invoke TH_EV_STATE wakeups that found a waiter. */
    int invoke_state_wakeups;
    /* Slots 21-22: mach_port_deallocate inline fast-path hits and
     * generic-path fallbacks. */
    int port_dealloc_fast;
    int port_dealloc_slow;
    /* Slots 23-24: mach_task_self / mach_thread_self inline
     * copyout hits and generic-path fallbacks. */
    int self_copyout_fast;
    int self_copyout_slow;
    /* Slots 25-26: mach_port_allocate / mach_reply_port inline
     * allocation hits and generic-path fallbacks. */
    int port_alloc_fast;
    int port_alloc_slow;
    /* Slots 27-30: mach_port_type / mach_port_get_refs read-lock
     * fast-path hits and generic-path fallbacks. */
    int port_type_fast;
    int port_type_slow;
    int port_get_refs_fast;
    int port_get_refs_slow;
};

static void
watchdog_handler(int sig)
{
    (void)sig;
    const char msg[] =
        "{\"phase\":\"rpc_bench_watchdog\",\"passed\":false,"
        "\"error\":\"watchdog timeout\"}\n";
    (void)!write(STDOUT_FILENO, msg, sizeof(msg) - 1);
    _exit(2);
}

static int
lat_cmp_u64(const void *a, const void *b)
{
    unsigned long long x = *(const unsigned long long *)a;
    unsigned long long y = *(const unsigned long long *)b;
    return (x > y) - (x < y);
}

static unsigned long long
lat_percentile(unsigned long long *sorted, int n, double p)
{
    if (n <= 0)
        return 0;
    int idx = (int)(p * (n - 1) + 0.5);
    if (idx < 0)
        idx = 0;
    if (idx >= n)
        idx = n - 1;
    return sorted[idx];
}

static void
print_latency(const char *phase, unsigned long long *lat_ns, int n,
              double elapsed_sec, int passed)
{
    if (n > 1)
        qsort(lat_ns, n, sizeof(lat_ns[0]), lat_cmp_u64);
    unsigned long long sum = 0;
    for (int i = 0; i < n; i++)
        sum += lat_ns[i];
    double mean = n > 0 ? (double)sum / n : 0;
    double rate = elapsed_sec > 0 ? n / elapsed_sec : 0;
    printf("{\"phase\":\"%s\",\"passed\":%s,\"elapsed_ms\":%.3f,"
           "\"rate\":%.2f,\"unit\":\"ops/sec\",\"iters\":%d,"
           "\"ns_min\":%llu,\"ns_mean\":%.1f,\"ns_median\":%llu,"
           "\"ns_p95\":%llu,\"ns_p99\":%llu,\"ns_max\":%llu}\n",
           phase, passed ? "true" : "false", elapsed_sec * 1e3, rate, n,
           n > 0 ? lat_ns[0] : 0ULL, mean,
           lat_percentile(lat_ns, n, 0.50), lat_percentile(lat_ns, n, 0.95),
           lat_percentile(lat_ns, n, 0.99), n > 0 ? lat_ns[n - 1] : 0ULL);
    fflush(stdout);
}

static unsigned long long
now_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (unsigned long long)ts.tv_sec * 1000000000ULL + ts.tv_nsec;
}

static int
read_counters(struct rpc_bench_counters *out)
{
    integer_t info[64];
    natural_t count = 64;
    kern_return_t kr = host_info(mach_host_self(), RPC_BENCH_HOST_COUNTERS_INFO,
                                 info, &count);
    if (kr != KERN_SUCCESS || count < 17)
        return -1;
    memset(out, 0, sizeof(*out));
    memcpy(out, info, count * sizeof(integer_t) < sizeof(*out)
                          ? count * sizeof(integer_t)
                          : sizeof(*out));
    return 0;
}

static void
print_counter_delta(const char *label,
                      const struct rpc_bench_counters *before,
                      const struct rpc_bench_counters *after)
{
    if (!before || !after) {
        printf("{\"phase\":\"%s_counters\",\"available\":false}\n", label);
        return;
    }
    printf("{\"phase\":\"%s_counters\",\"available\":true,"
           "\"invoke_hits\":%d,\"invoke_misses\":%d,\"invoke_csw\":%d,"
           "\"handoff_hits\":%d,\"handoff_misses\":%d,"
           "\"msg_block_fast\":%d,\"msg_block_slow\":%d,\"msg_block_exc\":%d,"
           "\"mqueue_send_block\":%d,\"mqueue_receive_block_user\":%d,"
           "\"exception_raise_block\":%d,\"ast_taken_block\":%d,"
           "\"swtch_block\":%d,\"thread_switch_block\":%d,"
           "\"thread_switch_handoff\":%d,\"vm_fault_block_user\":%d,"
           "\"vm_page_wait_block_user\":%d,"
           "\"pv_eoi_hits\":%d,\"pv_eoi_misses\":%d,"
           "\"invoke_state_wakeups\":%d,"
           "\"port_dealloc_fast\":%d,\"port_dealloc_slow\":%d,"
           "\"self_copyout_fast\":%d,\"self_copyout_slow\":%d,"
           "\"port_alloc_fast\":%d,\"port_alloc_slow\":%d,"
           "\"port_type_fast\":%d,\"port_type_slow\":%d,"
           "\"port_get_refs_fast\":%d,\"port_get_refs_slow\":%d}\n",
           label,
           after->invoke_hits - before->invoke_hits,
           after->invoke_misses - before->invoke_misses,
           after->invoke_csw - before->invoke_csw,
           after->handoff_hits - before->handoff_hits,
           after->handoff_misses - before->handoff_misses,
           after->msg_block_fast - before->msg_block_fast,
           after->msg_block_slow - before->msg_block_slow,
           after->msg_block_exc - before->msg_block_exc,
           after->mqueue_send_block - before->mqueue_send_block,
           after->mqueue_receive_block_user - before->mqueue_receive_block_user,
           after->exception_raise_block - before->exception_raise_block,
           after->ast_taken_block - before->ast_taken_block,
           after->swtch_block - before->swtch_block,
           after->thread_switch_block - before->thread_switch_block,
           after->thread_switch_handoff - before->thread_switch_handoff,
           after->vm_fault_block_user - before->vm_fault_block_user,
           after->vm_page_wait_block_user - before->vm_page_wait_block_user,
           after->pv_eoi_hits - before->pv_eoi_hits,
           after->pv_eoi_misses - before->pv_eoi_misses,
           after->invoke_state_wakeups - before->invoke_state_wakeups,
           after->port_dealloc_fast - before->port_dealloc_fast,
           after->port_dealloc_slow - before->port_dealloc_slow,
           after->self_copyout_fast - before->self_copyout_fast,
           after->self_copyout_slow - before->self_copyout_slow,
           after->port_alloc_fast - before->port_alloc_fast,
           after->port_alloc_slow - before->port_alloc_slow,
           after->port_type_fast - before->port_type_fast,
           after->port_type_slow - before->port_type_slow,
           after->port_get_refs_fast - before->port_get_refs_fast,
           after->port_get_refs_slow - before->port_get_refs_slow);
    fflush(stdout);
}

/* ---- null trap: pure entry/exit ---- */
static int
bench_null(int iters)
{
    unsigned long long *lat = calloc(iters, sizeof(*lat));
    if (!lat)
        return 1;
    struct rpc_bench_counters before, after;
    int have_before = read_counters(&before) == 0;
    unsigned long long t0 = now_ns();
    int bad = 0, done = 0;
    for (int i = 0; i < iters; i++) {
        unsigned long long s = now_ns();
        mach_port_t self = mach_thread_self();
        mach_port_deallocate(mach_task_self(), self);
        lat[done++] = now_ns() - s;
        if (self == MACH_PORT_NULL) {
            bad++;
            break;
        }
    }
    double elapsed = (double)(now_ns() - t0) / 1e9;
    print_latency("rpc_bench_null", lat, done, elapsed, bad == 0);
    free(lat);
    if (have_before && read_counters(&after) == 0)
        print_counter_delta("rpc_bench_null", &before, &after);
    else
        print_counter_delta("rpc_bench_null", NULL, NULL);
    return bad == 0 ? 0 : 1;
}

/* ---- queued: send to nobody (qlimit-bound batches), then drain ---- */
typedef struct {
    mach_msg_header_t header;
    int seq;
    int pad[60];
} bench_msg_t;

static int
bench_queued(int iters)
{
    mach_port_t port;
    kern_return_t kr = mach_port_allocate(mach_task_self(),
                                           MACH_PORT_RIGHT_RECEIVE, &port);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "queued: allocate failed %d\n", kr);
        return 1;
    }
    kr = mach_port_insert_right(mach_task_self(), port, port,
                                 MACH_MSG_TYPE_MAKE_SEND);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "queued: insert_right failed: %d\n", kr);
        return 1;
    }
    /* Default qlimit is 5 (MACH_PORT_QLIMIT_DEFAULT); raise to the
     * kernel maximum so batches queue instead of blocking forever
     * (timeout=0 meant block-forever on the 6th send). */
    mach_port_msgcount_t qlimit = 16;
    (void)mach_port_set_qlimit(mach_task_self(), port, qlimit);

    int per_batch = 8;
    if (per_batch > (int)qlimit)
        per_batch = qlimit;
    int ops = (iters + per_batch - 1) / per_batch * per_batch * 2;
    unsigned long long *lat = calloc(ops > 0 ? ops : 1, sizeof(*lat));
    if (!lat)
        return 1;

    struct rpc_bench_counters before, after;
    int have_before = read_counters(&before) == 0;

    unsigned long long t0 = now_ns();
    int bad = 0, done = 0;
    for (int sent = 0; sent < iters && !bad; sent += per_batch) {
        int batch = iters - sent < per_batch ? iters - sent : per_batch;
        for (int i = 0; i < batch; i++) {
            bench_msg_t msg;
            memset(&msg, 0, sizeof(msg));
            msg.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
            msg.header.msgh_size = (mach_msg_size_t)sizeof(msg);
            msg.header.msgh_remote_port = port;
            msg.header.msgh_local_port = MACH_PORT_NULL;
            msg.header.msgh_id = 2000;
            msg.seq = sent + i;
            unsigned long long s = now_ns();
            kr = mach_msg(&msg.header,
                          MACH_SEND_MSG | MACH_SEND_TIMEOUT,
                          (mach_msg_size_t)sizeof(msg), 0, MACH_PORT_NULL,
                          RPC_BENCH_TIMEOUT_MS, MACH_PORT_NULL);
            lat[done++] = now_ns() - s;
            if (kr != KERN_SUCCESS) {
                fprintf(stderr, "queued: send %d failed %d\n", sent + i, kr);
                bad++;
                break;
            }
        }
        for (int i = 0; i < batch && !bad; i++) {
            bench_msg_t msg;
            memset(&msg, 0, sizeof(msg));
            msg.header.msgh_local_port = port;
            msg.header.msgh_size = (mach_msg_size_t)sizeof(msg);
            unsigned long long s = now_ns();
            kr = mach_msg(&msg.header,
                          MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0,
                          (mach_msg_size_t)sizeof(msg), port,
                          RPC_BENCH_TIMEOUT_MS, MACH_PORT_NULL);
            lat[done++] = now_ns() - s;
            if (kr != KERN_SUCCESS) {
                fprintf(stderr, "queued: drain %d failed %d\n", sent + i, kr);
                bad++;
                break;
            }
        }
    }
    double elapsed = (double)(now_ns() - t0) / 1e9;
    print_latency("rpc_bench_queued", lat, done, elapsed, bad == 0);
    free(lat);
    if (have_before && read_counters(&after) == 0)
        print_counter_delta("rpc_bench_queued", &before, &after);
    else
        print_counter_delta("rpc_bench_queued", NULL, NULL);

    mach_port_deallocate(mach_task_self(), port);
    return bad ? 1 : 0;
}

/* ---- handoff ping-pong (rpc_stress pattern: separate traps) ---- */
static mach_port_t server_port, client_port;
static pthread_barrier_t bench_barrier;
static volatile int handoff_rounds;
static volatile int handoff_bad;

static void *
server_fn(void *arg)
{
    (void)arg;
    pthread_barrier_wait(&bench_barrier);
    for (int i = 0; i < handoff_rounds; i++) {
        bench_msg_t req;
        memset(&req, 0, sizeof(req));
        req.header.msgh_local_port = server_port;
        req.header.msgh_size = (mach_msg_size_t)sizeof(req);
        kern_return_t kr = mach_msg(&req.header, MACH_RCV_MSG, 0,
                                     (mach_msg_size_t)sizeof(req),
                                     server_port, 0, MACH_PORT_NULL);
        if (kr != KERN_SUCCESS) {
            fprintf(stderr, "handoff server recv %d failed %d\n", i, kr);
            handoff_bad = 1;
            return NULL;
        }
        bench_msg_t rep;
        memset(&rep, 0, sizeof(rep));
        rep.header.msgh_bits =
            MACH_MSGH_BITS(MACH_MSGH_BITS_REMOTE(req.header.msgh_bits), 0);
        rep.header.msgh_size = (mach_msg_size_t)sizeof(rep);
        rep.header.msgh_remote_port = req.header.msgh_remote_port;
        rep.header.msgh_local_port = MACH_PORT_NULL;
        rep.header.msgh_id = 2001;
        rep.seq = i;
        kr = mach_msg(&rep.header, MACH_SEND_MSG,
                      (mach_msg_size_t)sizeof(rep), 0, MACH_PORT_NULL, 0,
                      MACH_PORT_NULL);
        if (kr != KERN_SUCCESS) {
            fprintf(stderr, "handoff server send %d failed %d\n", i, kr);
            handoff_bad = 1;
            return NULL;
        }
    }
    return NULL;
}

static int
bench_handoff(int iters)
{
    kern_return_t kr;
    kr = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE,
                            &server_port);
    if (kr != KERN_SUCCESS)
        return 1;
    kr = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE,
                            &client_port);
    if (kr != KERN_SUCCESS)
        return 1;
    kr = mach_port_insert_right(mach_task_self(), server_port, server_port,
                                 MACH_MSG_TYPE_MAKE_SEND);
    if (kr != KERN_SUCCESS)
        return 1;
    kr = mach_port_insert_right(mach_task_self(), client_port, client_port,
                                 MACH_MSG_TYPE_MAKE_SEND);
    if (kr != KERN_SUCCESS)
        return 1;

    unsigned long long *lat = calloc(iters, sizeof(*lat));
    if (!lat)
        return 1;

    handoff_rounds = iters;
    handoff_bad = 0;
    pthread_barrier_init(&bench_barrier, NULL, 2);
    pthread_t server;
    if (pthread_create(&server, NULL, server_fn, NULL) != 0) {
        free(lat);
        return 1;
    }

    struct rpc_bench_counters before, after;
    int have_before = read_counters(&before) == 0;

    unsigned long long t0 = now_ns();
    int bad = 0, done = 0;
    pthread_barrier_wait(&bench_barrier);
    for (int i = 0; i < iters; i++) {
        unsigned long long s = now_ns();
        bench_msg_t req;
        memset(&req, 0, sizeof(req));
        req.header.msgh_bits =
            MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND);
        req.header.msgh_size = (mach_msg_size_t)sizeof(req);
        req.header.msgh_remote_port = server_port;
        req.header.msgh_local_port = client_port;
        req.header.msgh_id = 2000;
        req.seq = i;
        kr = mach_msg(&req.header, MACH_SEND_MSG | MACH_RCV_MSG,
                      (mach_msg_size_t)sizeof(req),
                      (mach_msg_size_t)sizeof(req), client_port, 0,
                      MACH_PORT_NULL);
        if (kr != KERN_SUCCESS) {
            fprintf(stderr, "handoff client rpc %d failed %d\n", i, kr);
            bad++;
            lat[done++] = now_ns() - s;
            /* Unblock the server so join cannot hang. */
            bench_msg_t drain;
            memset(&drain, 0, sizeof(drain));
            drain.header.msgh_bits =
                MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
            drain.header.msgh_size = (mach_msg_size_t)sizeof(drain);
            drain.header.msgh_remote_port = server_port;
            drain.header.msgh_id = 2000;
            (void)mach_msg(&drain.header,
                           MACH_SEND_MSG | MACH_SEND_TIMEOUT,
                           (mach_msg_size_t)sizeof(drain), 0, MACH_PORT_NULL,
                           RPC_BENCH_TIMEOUT_MS, MACH_PORT_NULL);
            /* Server is blocked in receive with no timeout now;
             * the alarm watchdog bounds the join below. */
            break;
        }
        /* Combined SEND|RCV already deposited the reply in req. */
        lat[done++] = now_ns() - s;
        if (req.header.msgh_id != 2001 || req.seq != i) {
            fprintf(stderr, "handoff client %d bad reply id=%u seq=%d\n", i,
                    req.header.msgh_id, req.seq);
            bad++;
            break;
        }
    }
    double elapsed = (double)(now_ns() - t0) / 1e9;
    pthread_join(server, NULL);
    pthread_barrier_destroy(&bench_barrier);

    print_latency("rpc_bench_handoff", lat, done, elapsed,
                  bad == 0 && !handoff_bad);
    free(lat);
    if (have_before && read_counters(&after) == 0)
        print_counter_delta("rpc_bench_handoff", &before, &after);
    else
        print_counter_delta("rpc_bench_handoff", NULL, NULL);

    mach_port_deallocate(mach_task_self(), server_port);
    mach_port_deallocate(mach_task_self(), client_port);
    return (bad || handoff_bad) ? 1 : 0;
}

/* ---- blocking receiver: delayed server, queued request ---- */
/* The client uses separate send/receive traps and the server
 * replies with a combined trap (see the shape comment at the top
 * of this file) so every wakeup goes through ipc_mqueue_send's
 * thread_go (ipc_mqueue.c:369) instead of thread_handoff. The
 * server busy-waits after each receive so the next client request
 * is queued (never a waiting receiver) before it receives again. */
static volatile int blocking_rounds;
static volatile int blocking_bad;

static void
busy_delay(void)
{
    /* Volatile sink keeps the loop from being optimized away; the
     * periodic sched_yield (a null-ish trap on UP) lets the client
     * run and queue its request while the server "thinks", which
     * is what guarantees no receiver is waiting. */
    volatile unsigned long long sink = 0;
    for (unsigned long long i = 0; i < RPC_BENCH_BLOCKING_DELAY_CYCLES; i++) {
        sink += i;
        if ((i % RPC_BENCH_BLOCKING_YIELD_EVERY) == 0)
            (void)sched_yield();
    }
    (void)sink;
}

static void *
blocking_server_fn(void *arg)
{
    (void)arg;
    pthread_barrier_wait(&bench_barrier);
    /* pending carries a request already received by the previous
     * combined reply trap (see below); have_pending says so. */
    bench_msg_t pending;
    memset(&pending, 0, sizeof(pending));
    int have_pending = 0;
    for (int i = 0; i < blocking_rounds; i++) {
        bench_msg_t req;
        if (have_pending) {
            memcpy(&req, &pending, sizeof(req));
            have_pending = 0;
        } else {
            memset(&req, 0, sizeof(req));
            req.header.msgh_local_port = server_port;
            req.header.msgh_size = (mach_msg_size_t)sizeof(req);
            kern_return_t kr = mach_msg(
                &req.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0,
                (mach_msg_size_t)sizeof(req), server_port,
                RPC_BENCH_BLOCKING_TIMEOUT_MS, MACH_PORT_NULL);
            if (kr != KERN_SUCCESS || req.header.msgh_id != 2000 ||
                req.seq != i) {
                fprintf(stderr,
                        "blocking server recv %d failed %d id=%u seq=%d\n",
                        i, kr, req.header.msgh_id, req.seq);
                blocking_bad = 1;
                return NULL;
            }
        }
        if (req.header.msgh_id != 2000 || req.seq != i) {
            fprintf(stderr, "blocking server bad req %d id=%u seq=%d\n", i,
                    req.header.msgh_id, req.seq);
            blocking_bad = 1;
            return NULL;
        }
        /* Think time: guarantees the client blocks before the
         * next request arrives, so no round can take the
         * thread_handoff path. */
        busy_delay();
        /* Reply via a combined SEND|RCV trap so the client wakeup
         * goes through thread_go, not thread_handoff: the fast
         * path requires a receiver queued on our receive side
         * (server_port); at the moment we send, nobody is queued
         * there (the client is blocked receiving the reply, at
         * mach_msg_receive_continue), so it aborts to slow_send
         * and ipc_mqueue_send wakes the client with thread_go.
         * A separate server send would instead find the client
         * queued in imq_threads after its receive blocks, and
         * the slow-path handoff (mach_msg.c:841) would fire on
         * roughly a third of rounds. The combined trap's receive
         * side then blocks on server_port for the next request;
         * stash it as pending (except on the last round, where
         * there is no next request and the trap would block
         * forever, so use a plain send for the final reply). */
        bench_msg_t rep;
        memset(&rep, 0, sizeof(rep));
        rep.header.msgh_size = (mach_msg_size_t)sizeof(rep);
        rep.header.msgh_remote_port = req.header.msgh_remote_port;
        rep.header.msgh_id = 2001;
        rep.seq = i;
        kern_return_t kr;
        if (i + 1 < blocking_rounds) {
            /* Remote bits come from the received request header
             * (the send-once reply right the kernel copied out),
             * exactly as rpc_stress.c's server does; fabricating
             * MOVE_SEND_ONCE here fails with
             * MACH_SEND_INVALID_DEST because we hold no send-once
             * right under that name. */ 
            rep.header.msgh_bits = MACH_MSGH_BITS(
                MACH_MSGH_BITS_REMOTE(req.header.msgh_bits),
                MACH_MSG_TYPE_MAKE_SEND_ONCE);
            rep.header.msgh_local_port = server_port;
            kr = mach_msg(&rep.header, MACH_SEND_MSG | MACH_RCV_MSG,
                          (mach_msg_size_t)sizeof(rep),
                          (mach_msg_size_t)sizeof(rep), server_port, 0,
                          MACH_PORT_NULL);
            if (kr != KERN_SUCCESS) {
                fprintf(stderr, "blocking server reply %d failed %d\n", i,
                        kr);
                blocking_bad = 1;
                return NULL;
            }
            if (rep.header.msgh_id != 2000 || rep.seq != i + 1) {
                fprintf(stderr,
                        "blocking server reply %d bad next id=%u seq=%d\n",
                        i, rep.header.msgh_id, rep.seq);
                blocking_bad = 1;
                return NULL;
            }
            memcpy(&pending, &rep, sizeof(pending));
            have_pending = 1;
        } else {
            rep.header.msgh_bits = MACH_MSGH_BITS(
                MACH_MSGH_BITS_REMOTE(req.header.msgh_bits), 0);
            rep.header.msgh_local_port = MACH_PORT_NULL;
            kr = mach_msg(&rep.header,
                          MACH_SEND_MSG | MACH_SEND_TIMEOUT,
                          (mach_msg_size_t)sizeof(rep), 0, MACH_PORT_NULL,
                          RPC_BENCH_BLOCKING_TIMEOUT_MS, MACH_PORT_NULL);
            if (kr != KERN_SUCCESS) {
                fprintf(stderr, "blocking server send %d failed %d\n", i,
                        kr);
                blocking_bad = 1;
                return NULL;
            }
        }
    }
    return NULL;
}

static int
bench_blocking(int iters)
{
    kern_return_t kr;
    kr = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE,
                            &server_port);
    if (kr != KERN_SUCCESS)
        return 1;
    kr = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE,
                            &client_port);
    if (kr != KERN_SUCCESS)
        return 1;
    kr = mach_port_insert_right(mach_task_self(), server_port, server_port,
                                MACH_MSG_TYPE_MAKE_SEND);
    if (kr != KERN_SUCCESS)
        return 1;
    kr = mach_port_insert_right(mach_task_self(), client_port, client_port,
                                MACH_MSG_TYPE_MAKE_SEND);
    if (kr != KERN_SUCCESS)
        return 1;

    unsigned long long *lat_send = calloc(iters, sizeof(*lat_send));
    unsigned long long *lat_recv = calloc(iters, sizeof(*lat_recv));
    unsigned long long *lat_round = calloc(iters, sizeof(*lat_round));
    if (!lat_send || !lat_recv || !lat_round) {
        free(lat_send);
        free(lat_recv);
        free(lat_round);
        return 1;
    }

    blocking_rounds = iters;
    blocking_bad = 0;
    pthread_barrier_init(&bench_barrier, NULL, 2);
    pthread_t server;
    if (pthread_create(&server, NULL, blocking_server_fn, NULL) != 0) {
        free(lat_send);
        free(lat_recv);
        free(lat_round);
        return 1;
    }

    struct rpc_bench_counters before, after;
    int have_before = read_counters(&before) == 0;

    unsigned long long t0 = now_ns();
    int bad = 0, done_send = 0, done_recv = 0, done_round = 0;
    pthread_barrier_wait(&bench_barrier);
    /* Warmup round absorbs thread/port setup so the timed rounds
     * measure only the queued+wakeup path. */
    for (int i = 0; i < iters; i++) {
        unsigned long long round_s = now_ns();
        bench_msg_t req;
        memset(&req, 0, sizeof(req));
        req.header.msgh_bits =
            MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND);
        req.header.msgh_size = (mach_msg_size_t)sizeof(req);
        req.header.msgh_remote_port = server_port;
        req.header.msgh_local_port = client_port;
        req.header.msgh_id = 2000;
        req.seq = i;
        unsigned long long s = now_ns();
        kr = mach_msg(&req.header,
                      MACH_SEND_MSG | MACH_SEND_TIMEOUT,
                      (mach_msg_size_t)sizeof(req), 0, MACH_PORT_NULL,
                      RPC_BENCH_BLOCKING_TIMEOUT_MS, MACH_PORT_NULL);
        unsigned long long send_ns = now_ns() - s;
        if (kr != KERN_SUCCESS) {
            fprintf(stderr, "blocking client send %d failed %d\n", i, kr);
            bad++;
            /* The server is still waiting (or will wait) for this
             * round; the watchdog bounds the join below. */
            break;
        }
        if (i > 0)
            lat_send[done_send++] = send_ns;

        bench_msg_t rep;
        memset(&rep, 0, sizeof(rep));
        rep.header.msgh_local_port = client_port;
        rep.header.msgh_size = (mach_msg_size_t)sizeof(rep);
        s = now_ns();
        kr = mach_msg(&rep.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0,
                      (mach_msg_size_t)sizeof(rep), client_port,
                      RPC_BENCH_BLOCKING_TIMEOUT_MS, MACH_PORT_NULL);
        unsigned long long recv_ns = now_ns() - s;
        if (kr != KERN_SUCCESS || rep.header.msgh_id != 2001 ||
            rep.seq != i) {
            fprintf(stderr, "blocking client recv %d failed %d id=%u seq=%d\n",
                    i, kr, rep.header.msgh_id, rep.seq);
            bad++;
            if (i > 0) {
                lat_recv[done_recv++] = recv_ns;
                lat_round[done_round++] = now_ns() - round_s;
            }
            break;
        }
        if (i > 0) {
            lat_recv[done_recv++] = recv_ns;
            lat_round[done_round++] = now_ns() - round_s;
        }
    }
    double elapsed = (double)(now_ns() - t0) / 1e9;
    pthread_join(server, NULL);
    pthread_barrier_destroy(&bench_barrier);

    int passed = !bad && !blocking_bad;
    print_latency("rpc_bench_blocking_send", lat_send, done_send, elapsed,
                  passed);
    print_latency("rpc_bench_blocking_recv", lat_recv, done_recv, elapsed,
                  passed);
    print_latency("rpc_bench_blocking", lat_round, done_round, elapsed,
                  passed);
    free(lat_send);
    free(lat_recv);
    free(lat_round);
    if (have_before && read_counters(&after) == 0)
        print_counter_delta("rpc_bench_blocking", &before, &after);
    else
        print_counter_delta("rpc_bench_blocking", NULL, NULL);

    mach_port_deallocate(mach_task_self(), server_port);
    mach_port_deallocate(mach_task_self(), client_port);
    return passed ? 0 : 1;
}

int
main(int argc, char **argv)
{
    /* Snapshot mode: print absolute counters once, for
     * before/after workload deltas around external activity. */
    if (argc > 1 && strcmp(argv[1], "snapshot") == 0) {
        struct rpc_bench_counters cur;
        if (read_counters(&cur) != 0) {
            printf("{\"phase\":\"rpc_bench_snapshot\",\"available\":false}\n");
            return 1;
        }
        struct rpc_bench_counters zero;
        memset(&zero, 0, sizeof(zero));
        print_counter_delta("rpc_bench_snapshot", &zero, &cur);
        return 0;
    }

    int null_iters = argc > 1 ? atoi(argv[1]) : 100000;
    int queued_iters = argc > 2 ? atoi(argv[2]) : 10000;
    int handoff_iters = argc > 3 ? atoi(argv[3]) : 10000;
    int blocking_iters = argc > 4 ? atoi(argv[4]) : 2000;
    if (null_iters <= 0 || queued_iters <= 0 || handoff_iters <= 0 ||
        blocking_iters <= 0) {
        fprintf(stderr, "usage: %s [null] [queued] [handoff] [blocking]\n",
                argv[0]);
        return 1;
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = watchdog_handler;
    sigaction(SIGALRM, &sa, NULL);
    const char *wd = getenv("RPC_BENCH_WATCHDOG_SEC");
    alarm(wd ? atoi(wd) : RPC_BENCH_WATCHDOG_SEC);

    int rc = 0;
    rc |= bench_null(null_iters);
    rc |= bench_queued(queued_iters);
    rc |= bench_handoff(handoff_iters);
    rc |= bench_blocking(blocking_iters);
    alarm(0);
    return rc;
}
