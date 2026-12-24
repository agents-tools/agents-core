#ifndef REGISTERED_PROCESS_H
#define REGISTERED_PROCESS_H

#include <stdbool.h>
#include <stdint.h>
#include <sys/types.h>

// These operations return POSIX error numbers. Only missing processes report
// ESRCH. Inaccessible or incomplete identity evidence must not retire a lease.
struct platform_process_identity {
  pid_t pid;
  bool zombie;
#if defined(__APPLE__)
  uint64_t start_seconds;
  uint64_t start_microseconds;
#else
  uint64_t start_ticks;
  char boot_id[37];
#endif
};
int platform_process_identity_read(pid_t pid, struct platform_process_identity *identity);
#if defined(__linux__)
// Read the gated child's identity only if procfs agrees on the PID namespace,
// parent and (when requested) new process group. Failure leaves identity untouched.
int platform_registered_child_identity(pid_t pid, bool new_group,
                                       struct platform_process_identity *identity);
#endif

struct platform_registered_process {
  struct platform_process_identity identity;
  int gate;
  int report;
};

// On success the caller owns the unreaped child and both control descriptors.
// Persist identity under the locked launch marker, then finish exactly once. NULL
// streams inherit open standard streams. Otherwise supply three borrowed fds
// above stderr. No other descriptors survive exec.
int platform_registered_start(struct platform_registered_process *process,
                              const char *executable, char *const argv[],
                              char *const environment[], const char *directory,
                              const int streams[3], bool new_group);
// Closing the gate without release cancels launch. Release returns the child's
// setup/exec errno, or zero on report EOF. The caller still owns reaping.
int platform_registered_finish(struct platform_registered_process *process, bool release);

struct platform_child_status {
  pid_t pid;
  int code;
  int status;
  bool exited;
  bool signaled;
};
// A nonblocking call with no exit to report succeeds with pid zero.
int platform_child_observe(pid_t pid, bool nonblocking, struct platform_child_status *status);
// Requires exclusive wait ownership of a child started with new_group. Keeps
// the leader unreaped through the final group signal. ETIMEDOUT retains wait
// ownership. ECHILD without a reap means wait ownership is unavailable.
// The required output is true only when this call reaped the leader, including
// when the group inspection returns an error.
int platform_terminate_group(pid_t pid, unsigned int grace_ms, unsigned int reap_ms, bool *reaped);

// The probe returns an errno or sets quiet on success, as for platform_duplex_group_quiescent.
int platform_terminate_group_with_probe(pid_t pid, unsigned int grace_ms, unsigned int reap_ms,
                                        int (*probe)(pid_t, bool *), bool *reaped);

#endif
