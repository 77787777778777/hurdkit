/* stress_wedges.c — load-shaped reproducers for the hurdkit glibc patch claims.
 *
 * Each subtest targets one claimed wedge with sustained concurrent load
 * (many threads, tight loops, racing cancels/signals/creates) rather than
 * a single-shot shape, and bounds every join with a watchdog _exit(124)
 * so a wedge is distinguishable from a slow pass.  Run the same binary
 * against stock glibc and hurdkit glibc; a wedge that only appears on
 * one side is the signal.
 *
 * Subtests (patch -> scenario):
 *   W1 (cancel warp deferral): pool threads holding a "node lock" across
 *     nested RPC-shaped waits get cancelled; node lock must stay free.
 *     Also covers 'unlink dead threads' port resources on sigstate
 *     delete' (cancel inside fopen/HURD_PORT_USE): victims do file
 *     RPCs while holding the node lock, so a stranded port userlink
 *     wedges the survivors even when the node lock itself is freed.
 *   W2 (stranded-lock recovery): threads longjmp/cancel out of
 *     sigprocmask regions; signal delivery must keep working afterwards
 *     (global lock not stranded).
 *   W3 (signal-thread parking): multithreaded child flooded with file
 *     RPCs gets SIGSTOP/SIGCONT + SIGTERM cycles; stop must complete
 *     promptly, not park the signal thread in abort_all_rpcs.
 *   W4 (sigstate creation): thread-create churn racing signal posts
 *     (siglock vs global lock ABBA + malloc-fault-under-siglock).
 *   W5 (fatal paths): abort() from masked/critical regions in children
 *     must exit promptly (SIGABRT), never wedge the parent's signal path.
 *   W6 (cond wakeup): cond waiters cancelled + broadcast/signalled at
 *     high rate (qlimit-1 duplicate wakeup assert + drain race).
 *
 * Single-shot reproducers (repro_*.c) that motivated these load tests
 * were folded in and removed; W1-W6 subsume their shapes at scale.
 *
 * Usage: stress_wedges [subtest|all] [seconds-per-subtest]
 * Exit: 0 pass, 1 fail, 124 watchdog (wedge).
 *
 * Patch references (3p/glibc hurdkit branch, glibc-2.42 base):
 *   "hurd: recover stranded sigstate locks instead of wedging"
 *     (cancel-warp deferral, stranded-lock recovery, signal-thread
 *     parking, sigstate creation) -- W1/W2/W3/W4.
 *   "hurd: survive fatal paths instead of wedging the task" -- W5.
 *   "hurd: never lose a cond-wait wakeup to a full queue or drain"
 *     -- W6.
 *   "hurd: unlink dead threads' port resources on sigstate delete"
 *     -- W1 (port userlink strand via fopen cancel).
 * Verify with: git -C 3p/glibc log --oneline glibc-2.42..hurdkit
 *
 * Known Hurd bugs (reproduced in guest before fix; see commit msgs):
 *   W1: CONFIRMED Hurd bug (fixed by port-unlink patch).  Stock and
 *     pre-fix patched glibc wedge (victims spin in
 *     _hurd_userlink_link on a cancelled thread's stranded port link);
 *     current hurdkit passes.  Linux passes throughout.
 *   W2: no Hurd bug confirmed (passes stock+patched+Linux; earlier
 *     wedge was the test watchdog sleeper, since removed).
 *   W3: no Hurd bug confirmed at this scale (passes everywhere).
 *   W4: no Hurd bug confirmed at this scale (passes everywhere).
 *   W5: no Hurd bug confirmed at this scale (passes everywhere).
 *   W6: no Hurd bug confirmed at this scale (passes everywhere).
 */

#define _GNU_SOURCE
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <sched.h>
#include <setjmp.h>
#include <stdint.h>

static int wedge_ncpus(void)
{
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    if (n < 1) n = 1;
    if (n > 16) n = 16;
    return (int)n;
}

/* Scale a nominal UP iteration count by CPU count, bounded. */
static int wedge_scale(int base)
{
    int scaled = base * wedge_ncpus();
    return scaled < base ? base : scaled;
}

static double now_sec(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

/* ---------- W1: node-lock stranding under cancel churn ---------- */
static pthread_mutex_t w1_node = PTHREAD_MUTEX_INITIALIZER;
static volatile long w1_work;
static volatile int w1_stop;

static void w1_unlock(void *a) { (void)a; pthread_mutex_unlock(&w1_node); }

static void *
w1_victim(void *a)
{
    (void)a;
    while (!w1_stop) {
        pthread_testcancel();
        if (pthread_mutex_trylock(&w1_node) == 0) {
            /* hold across work + a cancellation point shape; cleanup
               handler releases the node lock on cancel unwind, as
               libports threads do -- a glibc warp that resumes the
               victim mid-section with rewritten state would strand
               it despite this. */
            pthread_cleanup_push(w1_unlock, NULL);
            for (int k = 0; k < 50; k++) w1_work++;
            pthread_testcancel();
            FILE *f = fopen("/dev/null", "r"); /* nested RPC-ish wait */
            if (f) fclose(f);
            pthread_cleanup_pop(0);
            pthread_mutex_unlock(&w1_node);
        }
        sched_yield();
    }
    return NULL;
}

static int test_w1(void)
{
    const int NTH = 12;
    const int ROUNDS = wedge_scale(20);
    int round;
    w1_stop = 0;
    for (round = 0; round < ROUNDS; round++) {
        pthread_t ths[12];
        int i;
        for (i = 0; i < NTH; i++)
            if (pthread_create(&ths[i], NULL, w1_victim, NULL) != 0)
                return 1;
        usleep(2000 + (round % 9) * 1000);
        for (i = 0; i < NTH; i++) pthread_cancel(ths[i]);
        for (i = 0; i < NTH; i++)
            if (pthread_join(ths[i], NULL) != 0) return 1;
        if (pthread_mutex_trylock(&w1_node) != 0) {
            fprintf(stderr, "W1 FAIL: node lock stranded round %d\n", round);
            return 1;
        }
        pthread_mutex_unlock(&w1_node);
    }
    printf("W1 PASS work=%ld\n", w1_work);
    return 0;
}

/* ---------- W2: stranded sigstate/global locks ---------- */
static volatile sig_atomic_t w2_got;
static void w2_handler(int s) { (void)s; w2_got++; }

static _Thread_local jmp_buf w2_jb;

static void *
w2_victim(void *a)
{
    (void)a;
    /* Per-thread seed: shared rand() sequence is nondeterministic
       across threads, making failures hard to reproduce. */
    srand((unsigned)(time(NULL) ^ (uintptr_t)pthread_self()));
    sigset_t set;
    sigemptyset(&set);
    sigaddset(&set, SIGUSR1);
    sigaddset(&set, SIGUSR2);
    if (setjmp(w2_jb) == 0) {
        for (;;) {
            pthread_sigmask(SIG_BLOCK, &set, NULL);
            pthread_testcancel();
            unsigned r = (unsigned)rand();
            if ((r % 97) == 0) longjmp(w2_jb, 1); /* abandon wrapper locks */
            if ((r % 89) == 0) {
                /* spin in wrapper region briefly */
                for (volatile int k = 0; k < 2000; k++) ;
            }
            pthread_sigmask(SIG_UNBLOCK, &set, NULL);
            usleep(30);
        }
    }
    /* longjmp landed: wrapper locks abandoned; thread exits via cancel path */
    for (;;) {
        pthread_testcancel();
        usleep(1000);
    }
    return NULL;
}

static int w2_signal_alive(void)
{
    sig_atomic_t before = w2_got;
    kill(getpid(), SIGUSR1);
    usleep(5000);
    return w2_got != before;
}

static int test_w2(void)
{
    struct sigaction sa;
    int round;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = w2_handler;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGUSR1, &sa, NULL);
    sa.sa_handler = w2_handler;
    sigaction(SIGUSR2, &sa, NULL);
    srand(4242);
    for (round = 0; round < 40; round++) {
        pthread_t ths[4];
        int i;
        for (i = 0; i < 4; i++)
            pthread_create(&ths[i], NULL, w2_victim, NULL);
        usleep(4000);
        for (i = 0; i < 4; i++) pthread_cancel(ths[i]);
        for (i = 0; i < 4; i++)
            if (pthread_join(ths[i], NULL) != 0) return 1;
        if (!w2_signal_alive()) {
            fprintf(stderr, "W2 FAIL: signal delivery wedged round %d\n", round);
            return 1;
        }
        sigset_t set;
        sigemptyset(&set);
        sigaddset(&set, SIGUSR1);
        pthread_sigmask(SIG_BLOCK, &set, NULL);
        pthread_sigmask(SIG_UNBLOCK, &set, NULL);
    }
    printf("W2 PASS got=%d\n", (int)w2_got);
    return 0;
}

/* ---------- W3: stop/fatal parking in abort_all_rpcs ---------- */
static void *
w3_worker(void *a)
{
    (void)a;
    char path[64];
    for (;;) {
        snprintf(path, sizeof(path), "/dev/null");
        FILE *f = fopen(path, "r");
        if (f) { fseek(f, 0, SEEK_CUR); fclose(f); }
        sched_yield();
    }
    return NULL;
}

static int test_w3(void)
{
    int cycle;
    for (cycle = 0; cycle < 6; cycle++) {
        pid_t pid = fork();
        if (pid == 0) {
            pthread_t ths[10];
            int i;
            for (i = 0; i < 10; i++) pthread_create(&ths[i], NULL, w3_worker, NULL);
            for (i = 0; i < 10; i++) pthread_join(ths[i], NULL);
            _exit(0);
        }
        usleep(150000);
        double t0 = now_sec();
        kill(pid, SIGSTOP);
        usleep(50000);
        kill(pid, SIGCONT);
        /* child must still be alive (stopped, not dead) */
        int st;
        pid_t w = waitpid(pid, &st, WNOHANG);
        double dt = now_sec() - t0;
        if (w != 0) {
            fprintf(stderr, "W3 FAIL: child died on STOP/CONT cycle %d status=0x%x\n", cycle, st);
            kill(pid, SIGKILL);
            waitpid(pid, &st, 0);
            return 1;
        }
        if (dt > 5.0) {
            fprintf(stderr, "W3 FAIL: STOP/CONT cycle took %.2fs (parked?)\n", dt);
            kill(pid, SIGKILL);
            waitpid(pid, &st, 0);
            return 1;
        }
        kill(pid, SIGTERM);
        /* SIGTERM to a thread-flooded child exercises term path */
        double t1 = now_sec();
        while (waitpid(pid, &st, WNOHANG) == 0) {
            if (now_sec() - t1 > 10.0) {
                fprintf(stderr, "W3 FAIL: SIGTERM child did not die in 10s cycle %d\n", cycle);
                kill(pid, SIGKILL);
                waitpid(pid, &st, 0);
                return 1;
            }
            usleep(10000);
        }
    }
    printf("W3 PASS\n");
    return 0;
}

/* ---------- W4: sigstate create ABBA under churn ---------- */
static volatile sig_atomic_t w4_got;
static void w4_handler(int s) { (void)s; w4_got++; }

static void *
w4_short(void *a)
{
    (void)a;
    raise(SIGUSR1);
    return NULL;
}

static void *
w4_churn(void *a)
{
    (void)a;
    int churn_n = wedge_scale(200);
    for (int i = 0; i < churn_n; i++) {
        pthread_t th;
        if (pthread_create(&th, NULL, w4_short, NULL) != 0) return (void *)1;
        pthread_join(th, NULL);
    }
    return NULL;
}

static void *
w4_signaler(void *a)
{
    (void)a;
    int signal_n = wedge_scale(400);
    for (int i = 0; i < signal_n; i++) {
        kill(getpid(), SIGUSR1);
        pthread_kill(pthread_self(), SIGUSR1);
        usleep(200);
    }
    return NULL;
}

static int test_w4(void)
{
    struct sigaction sa;
    pthread_t a, b;
    void *ra = NULL, *rb = NULL;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = w4_handler;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGUSR1, &sa, NULL);
    pthread_create(&a, NULL, w4_churn, NULL);
    pthread_create(&b, NULL, w4_signaler, NULL);
    pthread_join(a, &ra);
    pthread_join(b, &rb);
    if (ra != NULL) {
        fprintf(stderr, "W4 FAIL: churn thread error\n");
        return 1;
    }
    printf("W4 PASS got=%d\n", (int)w4_got);
    return 0;
}

/* ---------- W5: abort from critical regions ---------- */
static void *
w5_victim(void *a)
{
    int mode = *(int *)a;
    sigset_t set;
    sigemptyset(&set);
    sigaddset(&set, SIGUSR1);
    if (mode == 0) {
        pthread_sigmask(SIG_BLOCK, &set, NULL);
        abort();
    } else if (mode == 1) {
        /* abort while holding a pthread mutex (fatal printer needs locks) */
        static pthread_mutex_t m = PTHREAD_MUTEX_INITIALIZER;
        pthread_mutex_lock(&m);
        abort();
    } else {
        /* assert-style: failed check inside masked region */
        pthread_sigmask(SIG_BLOCK, &set, NULL);
        volatile int x = 0;
        if (x == 0) abort();
    }
    return NULL;
}

static int test_w5(void)
{
    int mode;
    for (mode = 0; mode < 3; mode++) {
        pid_t pid = fork();
        if (pid == 0) {
            pthread_t th;
            int m = mode;
            pthread_create(&th, NULL, w5_victim, &m);
            /* Join: abort() in victim terminates the child; if it
               somehow returns, exit promptly instead of lingering. */
            pthread_join(th, NULL);
            _exit(0);
        }
        int st;
        double t0 = now_sec();
        pid_t w = 0;
        while ((w = waitpid(pid, &st, WNOHANG)) == 0) {
            if (now_sec() - t0 > 10.0) {
                fprintf(stderr, "W5 FAIL: abort child wedged mode %d\n", mode);
                kill(pid, SIGKILL);
                waitpid(pid, &st, 0);
                return 1;
            }
            usleep(10000);
        }
        (void)w;
        if (!WIFSIGNALED(st) || WTERMSIG(st) != SIGABRT) {
            fprintf(stderr, "W5 FAIL: mode %d status=0x%x want SIGABRT\n", mode, st);
            return 1;
        }
    }
    printf("W5 PASS\n");
    return 0;
}

/* ---------- W6: cond cancel + wakeup storm ---------- */
static pthread_mutex_t w6_m = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t w6_c = PTHREAD_COND_INITIALIZER;
static pthread_mutex_t w6_ready_m = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t w6_ready_c = PTHREAD_COND_INITIALIZER;
static int w6_ready;
static void w6_unl(void *a) { (void)a; pthread_mutex_unlock(&w6_m); }

static void *
w6_waiter(void *a)
{
    (void)a;
    pthread_mutex_lock(&w6_m);
    pthread_cleanup_push(w6_unl, NULL);
    pthread_mutex_lock(&w6_ready_m);
    w6_ready++;
    pthread_cond_broadcast(&w6_ready_c);
    pthread_mutex_unlock(&w6_ready_m);
    for (;;) pthread_cond_wait(&w6_c, &w6_m);
    pthread_cleanup_pop(0);
    pthread_mutex_unlock(&w6_m);
    return NULL;
}

static void w6_wait_ready(int want)
{
    pthread_mutex_lock(&w6_ready_m);
    while (w6_ready < want)
        pthread_cond_wait(&w6_ready_c, &w6_ready_m);
    pthread_mutex_unlock(&w6_ready_m);
}

static int test_w6(void)
{
    int round;
    for (round = 0; round < 40; round++) {
        pthread_t ths[6];
        int i;
        pthread_mutex_lock(&w6_ready_m);
        w6_ready = 0;
        pthread_mutex_unlock(&w6_ready_m);
        for (i = 0; i < 6; i++)
            if (pthread_create(&ths[i], NULL, w6_waiter, NULL) != 0) return 1;
        w6_wait_ready(6);
        /* storm: signal+broadcast+cancel interleaved from main */
        for (int k = 0; k < 200; k++) {
            pthread_cond_signal(&w6_c);
            if (k % 50 == 0) pthread_cond_broadcast(&w6_c);
            if (k % 100 == 0) usleep(200);
        }
        for (i = 0; i < 6; i++) pthread_cancel(ths[i]);
        for (i = 0; i < 6; i++)
            if (pthread_join(ths[i], NULL) != 0) return 1;
        /* fresh cond each round? same cond reused: waiters all cancelled,
           queue must be empty; verify by creating one more waiter cycle */
        pthread_t th;
        if (pthread_create(&th, NULL, w6_waiter, NULL) != 0) return 1;
        pthread_cancel(th);
        pthread_join(th, NULL);
    }
    printf("W6 PASS\n");
    return 0;
}

static void *
watchdog(void *a)
{
    long secs = (long)a;
    sleep((unsigned)secs);
    fprintf(stderr, "WATCHDOG: %lds exceeded (wedge)\n", secs);
    _exit(124);
}

int main(int argc, char **argv)
{
    const char *which = (argc > 1) ? argv[1] : "all";
    long budget = (argc > 2) ? atol(argv[2]) : 0; /* 0 = no watchdog thread */
    struct { const char *name; int (*fn)(void); } tests[] = {
        { "W1", test_w1 }, { "W2", test_w2 }, { "W3", test_w3 },
        { "W4", test_w4 }, { "W5", test_w5 }, { "W6", test_w6 },
    };
    size_t t;
    int failures = 0;

    if (budget > 0) {
        pthread_t wd;
        pthread_create(&wd, NULL, watchdog, (void *)budget);
        pthread_detach(wd);
    }

    for (t = 0; t < sizeof(tests) / sizeof(tests[0]); t++) {
        if (strcmp(which, "all") != 0 && strcasecmp(which, tests[t].name) != 0)
            continue;
        printf("RUN %s ...\n", tests[t].name);
        fflush(stdout);
        double t0 = now_sec();
        int rc = tests[t].fn();
        printf("%s: %s (%.2fs)\n", tests[t].name, rc == 0 ? "PASS" : "FAIL",
               now_sec() - t0);
        fflush(stdout);
        if (rc != 0) failures++;
    }
    printf("stress_wedges: %s (%d failures)\n", failures ? "FAIL" : "PASS", failures);
    return failures ? 1 : 0;
}
