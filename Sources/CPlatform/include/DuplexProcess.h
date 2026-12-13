#ifndef CORE_DUPLEX_PROCESS_H
#define CORE_DUPLEX_PROCESS_H
#include <stdbool.h>
#include <sys/types.h>
#include <stddef.h>

// Owns a new process group. Inherited descriptors are borrowed and mapped to 3+i.
// Only standard streams and the explicitly inherited descriptors survive exec.
// Success transfers nonblocking parent stdin/stdout/stderr fds to the caller.
int platform_duplex_spawn(pid_t *pid, const char *executable, char *const argv[],
                          char *const environment[], const char *directory,
                          int directory_descriptor, const int inherited_fds[],
                          size_t inherited_count, int descriptors[3]);
// Observe without reaping, reserving the leader's identity for group cleanup.
int platform_duplex_observe(pid_t pid, bool *exited);
#if defined(__linux__)
struct timespec;
// Validate the open proc mount without enumerating processes. Only cleanup
// supplies a monotonic start time for the group scan budget.
int platform_duplex_check_proc_view(int proc, const struct timespec *start);
// Parses one mutable mountinfo line. ENOENT selects the next mount.
int platform_duplex_proc_mount_options(char *line, unsigned long long mountID);
#endif
// Requires the leader to remain owned and unreaped; failure leaves false.
int platform_duplex_group_quiescent(pid_t pid, bool *quiescent);
int platform_duplex_signal(pid_t pid, int signal);
ssize_t platform_duplex_write(int descriptor, const void *bytes, size_t count);
#endif
