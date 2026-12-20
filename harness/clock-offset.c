/* clock-offset.c --- print CLOCK_REALTIME minus CLOCK_MONOTONIC in seconds.
   record.sh stores it so that screencopy timestamps, which use the
   monotonic clock, line up with the float-time of the Emacs drivers.  */
#include <stdio.h>
#include <time.h>

int
main (void)
{
  struct timespec mono, real;
  if (clock_gettime (CLOCK_MONOTONIC, &mono) || clock_gettime (CLOCK_REALTIME, &real))
    return 1;
  printf ("%.9f\n", (double) (real.tv_sec - mono.tv_sec)
          + (real.tv_nsec - mono.tv_nsec) / 1e9);
  return 0;
}
