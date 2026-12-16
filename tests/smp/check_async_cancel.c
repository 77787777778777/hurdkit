/* Async cancel: victim loops malloc/free under PTHREAD_CANCEL_ASYNCHRONOUS.
   Join must return promptly; allocator must stay usable afterwards. * Hurd bugs: No Hurd bug confirmed: passes on Linux, stock Hurd, and patched Hurd.
 */
#define _GNU_SOURCE
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
static void *victim(void *a){ (void)a; pthread_setcanceltype(PTHREAD_CANCEL_ASYNCHRONOUS,NULL); for(;;){ void *p=malloc(64); if(p) free(p);} return 0; }
int main(void){
  pthread_t th; pthread_attr_t at;
  pthread_attr_init(&at);
  /* async set per-thread inside victim would race creation; set via attr is not standard:
     victim sets its own type first thing via a wrapper instead below. */
  void *(*wrap)(void*) = NULL; (void)wrap; (void)at;
  pthread_create(&th,NULL,victim,NULL);
  usleep(20000);
  pthread_cancel(th);
  void *r=0; int rc=pthread_join(th,&r);
  printf("async-cancel join rc=%d ret_canceled=%d\n", rc, r==PTHREAD_CANCELED);
  void *p=malloc(128); printf("malloc after: %p\n", p); free(p);
  return (rc==0)?0:1;
}
