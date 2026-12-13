#define _GNU_SOURCE 1
#include "CPlatform.h"
#include <limits.h>
#include <spawn.h>
#include <string.h>
#if defined(__APPLE__)
#include <libproc.h>
#include <sys/sysctl.h>
#include <sys/proc.h>
#else
#include <dirent.h>
#include <stdio.h>
#include <time.h>
#include <linux/magic.h>
#include <sys/vfs.h>
#endif

int platform_duplex_spawn(pid_t *pid, const char *executable, char *const argv[],
                          char *const environment[], const char *directory,
                          int directory_descriptor, const int inherited_fds[],
                          size_t inherited_count, int descriptors[3]) {
  struct sigaction childAction;
  if (sigaction(SIGCHLD, NULL, &childAction) < 0) return errno;
  if (childAction.sa_handler == SIG_IGN || (childAction.sa_flags & SA_NOCLDWAIT)) return EINVAL;
  if (inherited_count > INT_MAX - 3 || inherited_count > SIZE_MAX / sizeof(int) ||
      (inherited_count && !inherited_fds)) return EINVAL;
  for (size_t i = 0; i < inherited_count; i++) {
    if (inherited_fds[i] < 0) return EINVAL;
    if (fcntl(inherited_fds[i], F_GETFD) < 0) return errno;
  }

  // Sources must sit above every destination, so dup2 cannot overwrite a later
  // source and always clears CLOEXEC on its destination in the child only.
  int first_temporary = 3 + (int)inherited_count;
  int *inherited_sources = inherited_count ? malloc(inherited_count * sizeof(int)) : NULL;
  if (inherited_count && !inherited_sources) return ENOMEM;
  size_t duplicated = 0;
  int pipes[6] = {-1,-1,-1,-1,-1,-1};
  int result = 0;
  for (; duplicated < inherited_count; duplicated++) {
    int source;
    do { source = fcntl(inherited_fds[duplicated], F_DUPFD_CLOEXEC, first_temporary); }
    while (source < 0 && errno == EINTR);
    if (source < 0) { result = errno; goto cleanup; }
    inherited_sources[duplicated] = source;
  }
  for (int i = 0; i < 6; i += 2) {
#if defined(__APPLE__)
    if (pipe(&pipes[i]) < 0) { result = errno; goto cleanup; }
    for (int j = i; j < i + 2; j++) {
      if (fcntl(pipes[j], F_SETFD, FD_CLOEXEC) < 0) { result = errno; goto cleanup; }
    }
#else
    if (pipe2(&pipes[i], O_CLOEXEC) < 0) { result = errno; goto cleanup; }
#endif
    for (int j = i; j < i + 2; j++) {
      if (pipes[j] < first_temporary) {
        int replacement = fcntl(pipes[j], F_DUPFD_CLOEXEC, first_temporary);
        if (replacement < 0) { result = errno; goto cleanup; }
        close(pipes[j]); pipes[j] = replacement;
      }
    }
  }
  posix_spawn_file_actions_t actions;
  posix_spawnattr_t attributes;
  result = posix_spawn_file_actions_init(&actions);
  if (result) goto cleanup;
  result = posix_spawnattr_init(&attributes);
  if (result) { posix_spawn_file_actions_destroy(&actions); goto cleanup; }
#define CHECK(call) do { result = (call); if (result) goto destroy; } while (0)
  short flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF;
#if defined(__APPLE__)
  flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
#endif
  sigset_t mask, defaults;
  sigemptyset(&mask); sigemptyset(&defaults);
  sigaddset(&defaults, SIGPIPE); sigaddset(&defaults, SIGTERM);
  sigaddset(&defaults, SIGINT); sigaddset(&defaults, SIGHUP);
  CHECK(posix_spawnattr_setflags(&attributes, flags));
  CHECK(posix_spawnattr_setpgroup(&attributes, 0));
  CHECK(posix_spawnattr_setsigmask(&attributes, &mask));
  CHECK(posix_spawnattr_setsigdefault(&attributes, &defaults));
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  if (directory_descriptor >= 0) {
    CHECK(posix_spawn_file_actions_addfchdir_np(&actions, directory_descriptor));
  } else {
    CHECK(posix_spawn_file_actions_addchdir_np(&actions, directory));
  }
#pragma clang diagnostic pop
  CHECK(posix_spawn_file_actions_adddup2(&actions, pipes[0], 0));
  CHECK(posix_spawn_file_actions_adddup2(&actions, pipes[3], 1));
  CHECK(posix_spawn_file_actions_adddup2(&actions, pipes[5], 2));
  for (size_t i = 0; i < inherited_count; i++) {
    CHECK(posix_spawn_file_actions_adddup2(&actions, inherited_sources[i], 3 + (int)i));
  }
#if !defined(__APPLE__)
  CHECK(posix_spawn_file_actions_addclosefrom_np(&actions, first_temporary));
#endif
  // Parent ends are nonblocking; child standard streams retain ordinary blocking I/O.
  for (int i = 0; i < 3; i++) {
    int fd = pipes[(int[]){1,2,4}[i]];
    if (fcntl(fd, F_SETFL, O_NONBLOCK) < 0) { result = errno; goto destroy; }
  }
#if defined(__APPLE__)
  // Native per-descriptor suppression also covers a child that exits before reading stdin.
  if (fcntl(pipes[1], F_SETNOSIGPIPE, 1) < 0) { result = errno; goto destroy; }
#endif
  result = posix_spawn(pid, executable, &actions, &attributes, argv, environment);
  if (!result) {
    descriptors[0] = pipes[1]; pipes[1] = -1;
    descriptors[1] = pipes[2]; pipes[2] = -1;
    descriptors[2] = pipes[4]; pipes[4] = -1;
  }
destroy:
  posix_spawnattr_destroy(&attributes);
  posix_spawn_file_actions_destroy(&actions);
#undef CHECK
cleanup:
  for (int i = 0; i < 6; i++) if (pipes[i] >= 0) close(pipes[i]);
  for (size_t i = 0; i < duplicated; i++) close(inherited_sources[i]);
  free(inherited_sources);
  return result;
}

int platform_child_observe(pid_t pid, bool nonblocking, struct platform_child_status *status) {
  if (pid <= 0) return EINVAL;
  siginfo_t info;
  memset(&info, 0, sizeof(info));
  int result;
  do { result = waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT | (nonblocking ? WNOHANG : 0)); }
  while (result < 0 && errno == EINTR);
  if (result < 0) return errno;
  *status = (struct platform_child_status){
    .pid = info.si_pid, .code = info.si_code, .status = info.si_status,
    .exited = info.si_pid == pid && info.si_code == CLD_EXITED,
    .signaled = info.si_pid == pid && (info.si_code == CLD_KILLED || info.si_code == CLD_DUMPED)
  };
  return 0;
}

int platform_duplex_observe(pid_t pid, bool *exited) {
  struct platform_child_status status;
  int result = platform_child_observe(pid, true, &status);
  if (result) return result;
  *exited = status.pid == pid;
  return 0;
}

ssize_t platform_duplex_write(int descriptor, const void *bytes, size_t count) {
#if defined(__APPLE__)
  ssize_t written;
  do { written = write(descriptor, bytes, count); } while (written < 0 && errno == EINTR);
  return written;
#else
  sigset_t blocked, previous, pending;
  sigemptyset(&blocked); sigaddset(&blocked, SIGPIPE);
  int result = pthread_sigmask(SIG_BLOCK, &blocked, &previous);
  if (result) { errno = result; return -1; }
  sigpending(&pending);
  bool wasPending = sigismember(&pending, SIGPIPE) == 1;
  ssize_t written;
  do { written = write(descriptor, bytes, count); } while (written < 0 && errno == EINTR);
  int error = errno;
  if (written < 0 && error == EPIPE && !wasPending) {
    const struct timespec immediate = {0, 0};
    while (sigtimedwait(&blocked, NULL, &immediate) < 0 && errno == EINTR) {}
  }
  pthread_sigmask(SIG_SETMASK, &previous, NULL);
  errno = error;
  return written;
#endif
}

#if !defined(__APPLE__)
static int duplex_proc_scan_budget(const struct timespec *start) {
  if (!start) return 0;
  struct timespec now;
  if (clock_gettime(CLOCK_MONOTONIC, &now) < 0) return errno;
  time_t seconds = now.tv_sec - start->tv_sec;
  if (seconds > 1 || seconds * 1000000000LL + now.tv_nsec - start->tv_nsec >= 100000000LL)
    return EAGAIN;
  return 0;
}

// Require a complete bounded kernel record; a short read is not an EOF proof.
static int duplex_proc_read_record(int fd, char *record, size_t capacity,
                                   const struct timespec *start) {
  size_t used = 0;
  for (;;) {
    int result = duplex_proc_scan_budget(start);
    if (result) return result;
    ssize_t count = read(fd, record + used, capacity - 1 - used);
    if (count < 0) return errno;
    if (count == 0) {
      if (used == 0) return EINVAL;
      record[used] = 0;
      return 0;
    }
    used += (size_t)count;
    if (used == capacity - 1) return EOVERFLOW;
  }
}

// mountinfo escapes whitespace in paths; its post-separator options are tokens.
int platform_duplex_proc_mount_options(char *line, unsigned long long mountID) {
  char *end;
  errno = 0;
  unsigned long long identifier = strtoull(line, &end, 10);
  if (errno || end == line || *end != ' ') return EINVAL;
  if (identifier != mountID) return ENOENT;
  char *separator = strstr(end, " - ");
  char type[32], source[256], options[4096], extra;
  if (!separator || sscanf(separator + 3, "%31s %255s %4095s %c", type, source, options, &extra) != 3)
    return EINVAL;
  if (strcmp(type, "proc") != 0) return ENOTSUP;
  char *saved = NULL;
  for (char *option = strtok_r(options, ",", &saved); option; option = strtok_r(NULL, ",", &saved)) {
    if (strncmp(option, "hidepid", 7) == 0 && strcmp(option, "hidepid=0") != 0) return ENOTSUP;
  }
  return 0;
}

static int duplex_proc_check_namespace(int proc) {
  struct statfs filesystem;
  if (fstatfs(proc, &filesystem) < 0) return errno;
  if (filesystem.f_type != PROC_SUPER_MAGIC) return ENOTSUP;

  // An ancestor's procfs reports multiple NStgid entries even when the
  // caller happens to have the same numeric PID in both namespaces.
  int fd = openat(proc, "self/status", O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
  if (fd < 0) return errno;
  FILE *status = fdopen(fd, "r");
  if (!status) { int error = errno; close(fd); return error; }
  // The preceding Groups line can span many buffers on systems with large
  // supplementary group lists. Bound the total status read to 1 MiB.
  int result = EOVERFLOW;
  char line[1024];
  for (size_t i = 0; i < 1024; i++) {
    if (!fgets(line, sizeof(line), status)) {
      result = ferror(status) ? EIO : ENOTSUP;
      break;
    }
    if (strncmp(line, "NStgid:", 7) != 0) continue;
    long pid;
    char extra;
    result = strchr(line, '\n') && sscanf(line + 7, "%ld %c", &pid, &extra) == 1 && pid == getpid()
             ? 0 : ENOTSUP;
    break;
  }
  fclose(status);
  return result;
}

int platform_duplex_check_proc_view(int proc, const struct timespec *start) {
  int error = duplex_proc_check_namespace(proc);
  if (error) return error;
  // fdinfo identifies this open proc root, including bind mounts/overmounts.
  char path[64], descriptorInfo[1024];
  int length = snprintf(path, sizeof(path), "self/fdinfo/%d", proc);
  if (length < 0 || (size_t)length >= sizeof(path)) return EOVERFLOW;
  int fd = openat(proc, path, O_RDONLY | O_CLOEXEC);
  if (fd < 0) return errno;
  error = duplex_proc_read_record(fd, descriptorInfo, sizeof(descriptorInfo), start);
  close(fd);
  if (error) return error;
  unsigned long long mountID = 0;
  char *saved = NULL;
  for (char *line = strtok_r(descriptorInfo, "\n", &saved); line; line = strtok_r(NULL, "\n", &saved)) {
    if (strncmp(line, "mnt_id:", 7) == 0) {
      char extra;
      if (sscanf(line, "mnt_id: %llu %c", &mountID, &extra) != 1) return EINVAL;
      break;
    }
  }
  if (mountID == 0) return ENOTSUP;
  fd = openat(proc, "self/mountinfo", O_RDONLY | O_CLOEXEC);
  if (fd < 0) return errno;
  char line[8192], chunk[4096];
  size_t used = 0, total = 0;
  int result = ENOTSUP;
  for (;;) {
    result = duplex_proc_scan_budget(start);
    if (result) break;
    ssize_t count = read(fd, chunk, sizeof(chunk));
    if (count < 0) { result = errno; break; }
    if (count == 0) { result = ENOTSUP; break; }
    if ((size_t)count > 1024 * 1024 - total) { result = EOVERFLOW; break; }
    total += (size_t)count;
    for (ssize_t i = 0; i < count; i++) {
      if (chunk[i] == '\n') {
        line[used] = 0;
        result = platform_duplex_proc_mount_options(line, mountID);
        if (result != ENOENT) goto complete;
        used = 0;
      } else {
        if (used == sizeof(line) - 1) { result = EOVERFLOW; goto complete; }
        line[used++] = chunk[i];
      }
    }
  }
complete:
  close(fd);
  return result;
}

static int duplex_proc_state(char *stat, pid_t pid, pid_t parent, char *state, long *group,
                             long *threads, uint64_t *start_ticks) {
  char *end;
  errno = 0;
  long observed = strtol(stat, &end, 10);
  if (errno || end == stat || strncmp(end, " (", 2) != 0) return EINVAL;
  if (observed != pid) return ENOTSUP;
  // comm may contain spaces and ')'; the final ')' ends that field.
  char *fields = strrchr(stat, ')');
  if (!fields) return EINVAL;
  char *saved = NULL;
  char *field = strtok_r(fields + 1, " \n", &saved);
  for (int index = 0; index <= (start_ticks ? 19 : 17); index++, field = strtok_r(NULL, " \n", &saved)) {
    if (!field) return EINVAL;
    if (index == 0) {
      if (strlen(field) != 1) return EINVAL;
      *state = field[0];
    } else if ((index == 1 && parent) || index == 2 || index == 17) {
      errno = 0;
      long number = strtol(field, &end, 10);
      if (errno || end == field || *end != 0 || (index == 17 ? number <= 0 : number < 0)) return EINVAL;
      if (index == 1 && number != parent) return ENOTSUP;
      if (index == 2) *group = number;
      if (index == 17) *threads = number;
    } else if (index == 19) {
      // Token zero is field 3 (state), so field 22 is token 19.
      errno = 0;
      unsigned long long ticks = strtoull(field, &end, 10);
      if (errno || *field < '0' || *field > '9' || *end) return EINVAL;
      *start_ticks = ticks;
    }
  }
  return 0;
}

static int duplex_proc_identity_at(int proc, pid_t pid, pid_t parent, bool new_group,
                                   struct platform_process_identity *identity) {
  int result = new_group ? platform_duplex_check_proc_view(proc, NULL)
                         : duplex_proc_check_namespace(proc);
  if (result) return result;
  struct platform_process_identity value = {.pid = pid};
  char path[64], record[4096];
  snprintf(path, sizeof(path), "%d/stat", pid);
  int fd = openat(proc, path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
  if (fd < 0) {
    int error = errno;
    if (error != ENOENT) return error;
    // A hidden process or an unavailable procfs is not proof of death.
    return kill(pid, 0) < 0 ? errno : EACCES;
  }
  result = duplex_proc_read_record(fd, record, sizeof(record), NULL);
  close(fd);
  if (result) return result;
  char state;
  long group, threads;
  result = duplex_proc_state(record, pid, parent, &state, &group, &threads, &value.start_ticks);
  if (result) return result;
  if (new_group && group != pid) return ENOTSUP;
  value.zombie = state == 'Z' && threads == 1;
  fd = openat(proc, "sys/kernel/random/boot_id", O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
  if (fd < 0) return errno;
  result = duplex_proc_read_record(fd, record, sizeof(record), NULL);
  close(fd);
  if (result) return result;
  if (strlen(record) != 37 || record[36] != '\n') return EINVAL;
  for (int i = 0; i < 36; i++) {
    bool dash = i == 8 || i == 13 || i == 18 || i == 23;
    if (dash ? record[i] != '-' : !strchr("0123456789abcdef", record[i])) return EINVAL;
  }
  memcpy(value.boot_id, record, 36);
  *identity = value;
  return 0;
}

static int duplex_proc_identity_read(pid_t pid, pid_t parent, bool new_group,
                                     struct platform_process_identity *identity) {
  int proc = open("/proc", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
  if (proc < 0) return errno;
  int result = duplex_proc_identity_at(proc, pid, parent, new_group, identity);
  close(proc);
  return result;
}

int platform_registered_child_identity(pid_t pid, bool new_group,
                                       struct platform_process_identity *identity) {
  if (pid <= 0) return EINVAL;
  return duplex_proc_identity_read(pid, getpid(), new_group, identity);
}
#endif

int platform_process_identity_read(pid_t pid, struct platform_process_identity *identity) {
  if (pid <= 0) return EINVAL;
#if defined(__APPLE__)
  struct platform_process_identity value = {.pid = pid};
  struct proc_bsdinfo info;
  // A nonzero argument includes unreaped zombies in the lookup.
  errno = 0;
  int size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 1, &info, sizeof(info));
  if (size != sizeof(info)) return errno ? errno : EIO;
  value.start_seconds = info.pbi_start_tvsec;
  value.start_microseconds = info.pbi_start_tvusec;
  value.zombie = info.pbi_status == SZOMB;
  *identity = value;
  return 0;
#else
  // A surviving provider can be reparented after its launcher dies.
  return duplex_proc_identity_read(pid, 0, false, identity);
#endif
}

int platform_duplex_group_quiescent(pid_t pid, bool *quiescent) {
  *quiescent = false;
#if defined(__APPLE__)
  // Zombie-only groups need no signal. Inspect only this reserved group;
  // an all-zombie group cannot fork.
  int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PGRP, pid};
  size_t size = 0;
  if (sysctl(mib, 4, NULL, &size, NULL, 0) < 0) return errno;
  if (size > 1024 * 1024) return EOVERFLOW; // Bounded cleanup inspection bytes.
  if (size == 0) { *quiescent = true; return 0; }
  struct kinfo_proc *members = malloc(size);
  if (!members) return ENOMEM;
  int result = sysctl(mib, 4, members, &size, NULL, 0);
  int error = errno;
  bool live = false;
  if (result == 0) {
    for (size_t i = 0; i < size / sizeof(*members); i++) {
      if (members[i].kp_proc.p_stat != SZOMB) { live = true; break; }
    }
  }
  free(members);
  if (result < 0) return error;
  *quiescent = !live;
  return 0;
#else
  // /proc is a runtime prerequisite. Bound both scan work and elapsed inspection;
  // an unreadable or incomplete snapshot cannot establish group quiescence.
  DIR *processes = opendir("/proc");
  if (!processes) return errno;
  struct timespec start;
  if (clock_gettime(CLOCK_MONOTONIC, &start) < 0) {
    int error = errno; closedir(processes); return error;
  }
  int result = platform_duplex_check_proc_view(dirfd(processes), &start);
  if (result) { closedir(processes); return result; }
  bool leaderSeen = false;
  size_t entries = 0;
  unsigned int pass = 1;
  for (;;) {
    if (++entries > 65536) { result = EOVERFLOW; break; }
    result = duplex_proc_scan_budget(&start);
    if (result) break;
    errno = 0;
    struct dirent *entry = readdir(processes);
    if (!entry) {
      result = errno;
      if (!result && !leaderSeen) result = ESRCH;
      if (!result) result = duplex_proc_scan_budget(&start);
      if (!result) *quiescent = true;
      break;
    }
    if (!entry->d_name[0] || strspn(entry->d_name, "0123456789") != strlen(entry->d_name)) continue;
    errno = 0;
    long entryPID = strtol(entry->d_name, NULL, 10);
    if (errno) { result = errno; break; }
    bool isLeader = entryPID == pid;
    char path[sizeof(entry->d_name) + 6];
    int length = snprintf(path, sizeof(path), "%s/stat", entry->d_name);
    if (length < 0 || (size_t)length >= sizeof(path)) { result = EOVERFLOW; break; }
    int fd = openat(dirfd(processes), path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    char stat[4096];
    if (fd < 0) {
      result = errno;
    } else {
      result = duplex_proc_read_record(fd, stat, sizeof(stat), &start);
      close(fd);
    }
    char state;
    long group, threads;
    if (!result) result = duplex_proc_state(stat, (pid_t)entryPID, 0, &state, &group, &threads, NULL);
    // A task being reaped can yield an empty stat or a dead record with
    // pgrp -1 and zero threads. It could have forked, so restart the entire
    // pass. Never ignore an unreadable leader or a persistently invalid record.
    if (!isLeader && (result == ENOENT || result == ESRCH || result == EINVAL) && pass < 8) {
      pass++;
      rewinddir(processes);
      leaderSeen = false;
      entries = 0;
      continue;
    }
    if (result) break;
    if (group != pid) continue;
    if (isLeader) leaderSeen = true;
    // A zombie main thread can still have live workers after pthread_exit.
    // num_threads includes the leader: exactly one zombie task proves no worker.
    if (state != 'Z' || threads != 1) break;
  }
  closedir(processes);
  return result;
#endif
}

int platform_duplex_signal(pid_t pid, int signal) {
#if defined(__APPLE__)
  bool quiescent = false;
  int result = platform_duplex_group_quiescent(pid, &quiescent);
  if (result || quiescent) return result;
#endif
  if (kill(-pid, signal) == 0 || errno == ESRCH) return 0;
  return errno;
}
