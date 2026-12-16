/* Runner for an ahead-of-time compiled kernel: prints "result median_ms slow_calls". */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
typedef int64_t I;
I fib(I), collatz(I), gcdsum(I), mandel(I), grow(I);
extern long long zpy_slow_count;
#ifdef BOXED
I box(I), unbox(I);
#define IN(v) box(v)
#define OUT(v) unbox(v)
#elif defined(TAGGED)
#define IN(v) ((v) * 2)
#define OUT(v) ((v) >> 1)
#else
#define IN(v) (v)
#define OUT(v) (v)
#endif
static int cmp(const void *a, const void *b) { double d = *(double *)a - *(double *)b; return (d > 0) - (d < 0); }
int main(int c, char **v) {
  struct { const char *n; I (*f)(I); } t[] = {{"fib", fib}, {"collatz", collatz}, {"gcdsum", gcdsum}, {"mandel", mandel}, {"grow", grow}};
  I arg = atoll(v[2]), r = 0;
  int reps = c > 3 ? atoi(v[3]) : 7;
  double ms[64];
  for (int i = 0; i < 5; i++) if (!strcmp(t[i].n, v[1])) {
    for (int k = 0; k < reps; k++) {
      uint64_t s = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
      r = t[i].f(IN(arg));
      ms[k] = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - s) / 1e6;
    }
  }
  qsort(ms, reps, sizeof *ms, cmp);
  printf("%lld %.4f %lld\n", (long long)OUT(r), ms[reps / 2], zpy_slow_count);
}
