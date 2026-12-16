/* Fork while holding a mutex + inside sigmask region; child verifies
   inherited lock/mask state, parent verifies no wedge. Linux: child
   inherits locked mutex (documented) - test checks child does not hang
   on fresh locks and mask is sane. Hurd adds sigstate depth reset check:
   child must be able to raise/handle signals immediately. * Hurd bugs: No Hurd bug confirmed: passes on Linux, stock Hurd, and patched Hurd.
 */
#define _GNU_SOURCE
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
static pthread_mutex_t m = PTHREAD_MUTEX_INITIALIZER;
static volatile sig_atomic_t got;
static void h(int s){ (void)s; got++; }
int main(void){
  struct sigaction sa; memset(&sa,0,sizeof(sa)); sa.sa_handler=h; sigemptyset(&sa.sa_mask); sigaction(SIGUSR1,&sa,NULL);
  int round;
  for(round=0;round<30;round++){
    sigset_t set; sigemptyset(&set); sigaddset(&set,SIGUSR1);
    pthread_sigmask(SIG_BLOCK,&set,NULL);
    pthread_mutex_lock(&m);
    pid_t pid=fork();
    if(pid==0){
      /* child: fresh mutex must work; signal must deliver after unblock */
      static pthread_mutex_t fresh = PTHREAD_MUTEX_INITIALIZER;
      if(pthread_mutex_lock(&fresh)!=0) _exit(2);
      pthread_mutex_unlock(&fresh);
      sigset_t cur; pthread_sigmask(SIG_BLOCK,NULL,&cur);
      if(sigismember(&cur,SIGUSR1)!=1) _exit(3);
      pthread_sigmask(SIG_UNBLOCK,&set,NULL);
      raise(SIGUSR1);
      usleep(5000);
      _exit(got?42:4);
    }
    if(pid<0){ perror("fork"); return 1; }
    pthread_mutex_unlock(&m);
    pthread_sigmask(SIG_UNBLOCK,&set,NULL);
    int st; if(waitpid(pid,&st,0)<0) return 1;
    if(!WIFEXITED(st) || WEXITSTATUS(st)!=42){ printf("fork-crit round %d bad status 0x%x\n",round,st); return 2; }
  }
  printf("fork-crit PASS\n"); return 0;
}
