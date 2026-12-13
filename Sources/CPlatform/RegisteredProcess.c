#define _GNU_SOURCE 1
#include "CPlatform.h"
#include <time.h>
#if defined(__APPLE__)
#include <spawn.h>
#endif

// Keep control pipes clear of closed standard streams. In particular a dup2
// for captured stdout must never overwrite the exec failure channel.
static int control_pipe(int ends[2]) {
#if defined(__APPLE__)
  if (pipe(ends) < 0) return errno;
#else
  if (pipe2(ends, O_CLOEXEC) < 0) return errno;
#endif
  for (int i = 0; i < 2; i++) {
    if (ends[i] <= STDERR_FILENO) {
      int moved = fcntl(ends[i], F_DUPFD_CLOEXEC, 3);
      if (moved < 0) return errno;
      close(ends[i]);
      ends[i] = moved;
    }
#if defined(__APPLE__)
    if (fcntl(ends[i], F_SETFD, FD_CLOEXEC) < 0) return errno;
#endif
  }
#if defined(__APPLE__)
  if (fcntl(ends[1], F_SETNOSIGPIPE, 1) < 0) return errno;
#endif
  return 0;
}

static void launch_failed(int report, int error) {
  while (write(report, &error, sizeof(error)) < 0 && errno == EINTR) {}
  _exit(126);
}

int platform_registered_start(struct platform_registered_process *process,
                              const char *executable, char *const argv[],
                              char *const environment[], const char *directory,
                              const int streams[3], bool new_group) {
  if (!executable || !argv || !argv[0] || !environment || !directory) return EINVAL;
  struct sigaction action;
  if (sigaction(SIGCHLD, NULL, &action) < 0) return errno;
  if (action.sa_handler == SIG_IGN || (action.sa_flags & SA_NOCLDWAIT)) return EINVAL;
  for (int i = 0; streams && i < 3; i++) {
    if (streams[i] <= STDERR_FILENO) return EINVAL;
    if (fcntl(streams[i], F_GETFD) < 0) return errno;
  }

  int result = 0;
  int gate[2] = {-1, -1}, report[2] = {-1, -1};
#if defined(__APPLE__)
  // SETEXEC overlays the gated child, preserving its registered PID. Build
  // all allocating spawn state in the parent, before fork.
  posix_spawnattr_t attributes;
  posix_spawn_file_actions_t actions;
  result = posix_spawnattr_init(&attributes);
  if (result) return result;
  result = posix_spawn_file_actions_init(&actions);
  if (result) { posix_spawnattr_destroy(&attributes); return result; }
  result = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETEXEC | POSIX_SPAWN_CLOEXEC_DEFAULT);
  for (int i = 0; !result && i < 3; i++) {
    if (streams || fcntl(i, F_GETFD) >= 0)
      result = posix_spawn_file_actions_addinherit_np(&actions, i);
  }
  if (result) goto done;
#endif
  // No concurrent registered fork may borrow a report writer and prevent EOF.
  static pthread_mutex_t fork_lock = PTHREAD_MUTEX_INITIALIZER;
  result = pthread_mutex_lock(&fork_lock);
  if (result) goto done;
  result = control_pipe(gate);
  if (!result) result = control_pipe(report);
  pid_t pid = -1;
  if (!result) {
    pid = fork();
    if (pid < 0) result = errno;
  }
  if (pid == 0) {
    close(gate[1]);
    close(report[0]);
    unsigned char ready;
    ssize_t n;
    do { n = read(gate[0], &ready, 1); } while (n < 0 && errno == EINTR);
    close(gate[0]);
    if (n != 1 || ready != 1) _exit(126);

    int error_fd = report[1];
    if (chdir(directory) < 0) launch_failed(error_fd, errno);
    for (int i = 0; streams && i < 3; i++) {
      if (dup2(streams[i], i) < 0) launch_failed(error_fd, errno);
    }
    struct sigaction reset = {.sa_handler = SIG_DFL};
    sigemptyset(&reset.sa_mask);
    const int signals[] = {SIGINT, SIGTERM, SIGHUP, SIGPIPE};
    for (size_t i = 0; i < sizeof(signals) / sizeof(signals[0]); i++) {
      if (sigaction(signals[i], &reset, NULL) < 0) launch_failed(error_fd, errno);
    }
    if (sigprocmask(SIG_SETMASK, &reset.sa_mask, NULL) < 0) launch_failed(error_fd, errno);
#if defined(__APPLE__)
    result = posix_spawn(NULL, executable, &actions, &attributes, argv, environment);
    launch_failed(error_fd, result);
#else
    // Reserve fd 3 for the errno record until exec. glibc closefrom also
    // handles kernels predating close_range.
    if (error_fd != 3) {
      if (dup3(error_fd, 3, O_CLOEXEC) < 0) launch_failed(error_fd, errno);
      error_fd = 3;
    }
    closefrom(4);
    execve(executable, argv, environment);
    launch_failed(error_fd, errno);
#endif
  }
  if (gate[0] >= 0) close(gate[0]);
  if (report[1] >= 0) close(report[1]);
  pthread_mutex_unlock(&fork_lock);
  if (!result && new_group && setpgid(pid, pid) < 0) result = errno;
  if (!result) result = platform_process_identity_read(pid, &process->identity);
  if (!result && process->identity.zombie) result = ESRCH;
#if defined(__linux__)
  // The gated leader cannot have descendants. Check cleanup visibility now,
  // leaving process enumeration and its time budget to termination.
  if (!result && new_group) {
    int proc = open("/proc", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (proc < 0) result = errno;
    else {
      result = platform_duplex_check_proc_view(proc, NULL);
      close(proc);
    }
  }
#endif
  if (result) {
    if (gate[1] >= 0) close(gate[1]);
    if (report[0] >= 0) close(report[0]);
    if (pid > 0) {
      kill(pid, SIGKILL);
      while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
    }
  } else {
    process->gate = gate[1];
    process->report = report[0];
  }
done:
#if defined(__APPLE__)
  posix_spawn_file_actions_destroy(&actions);
  posix_spawnattr_destroy(&attributes);
#endif
  return result;
}

int platform_registered_finish(struct platform_registered_process *process, bool release) {
  if (process->gate < 0 || process->report < 0) return EINVAL;
  // An explicit cancellation byte also wakes the child if another gated fork
  // still holds a duplicate writer. Launcher death instead delivers EOF.
  unsigned char ready = release ? 1 : 0;
  ssize_t n = platform_duplex_write(process->gate, &ready, 1);
  int result = n == 1 ? 0 : (n < 0 ? errno : EIO);
  close(process->gate);
  process->gate = -1;
  if (release && !result) {
    int error;
    do { n = read(process->report, &error, sizeof(error)); } while (n < 0 && errno == EINTR);
    if (n < 0) result = errno;
    else if (n != 0) result = n == sizeof(error) ? error : EIO;
  }
  close(process->report);
  process->report = -1;
  return result;
}

static int64_t monotonic_ms(void) {
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

int platform_terminate_group(pid_t pid, unsigned int grace_ms, unsigned int reap_ms) {
  return platform_terminate_group_with_probe(pid, grace_ms, reap_ms, platform_duplex_group_quiescent);
}

int platform_terminate_group_with_probe(pid_t pid, unsigned int grace_ms, unsigned int reap_ms,
                                        int (*probe)(pid_t, bool *)) {
  if (pid <= 1 || !probe) return EINVAL;
  bool exited;
  int result = platform_duplex_observe(pid, &exited);
  if (result) return result;
  bool killed = grace_ms == 0;
  result = platform_duplex_signal(pid, killed ? SIGKILL : SIGTERM);
  if (result) return result;
  int64_t deadline = monotonic_ms() + (killed ? reap_ms : grace_ms);
  for (;;) {
    // Keep the leader reserved until the last group signal. A failed
    // inspection is neither evidence of a live member nor proof of exit.
    result = platform_duplex_observe(pid, &exited);
    if (result) return result;
    bool quiet = false;
    int inspection = exited ? probe(pid, &quiet) : 0;
    bool denied = inspection == ENOTSUP || inspection == EACCES || inspection == EPERM;
    bool expired = monotonic_ms() >= deadline;
    if (!killed && (denied || (expired && !quiet))) {
      result = platform_duplex_signal(pid, SIGKILL);
      if (result) return result;
      killed = true;
      deadline = monotonic_ms() + reap_ms;
      if (!denied) continue;
    }
    if (exited && (quiet || denied || (inspection && expired))) {
      pid_t waited;
      do { waited = waitpid(pid, NULL, WNOHANG); } while (waited < 0 && errno == EINTR);
      if (waited == pid) return inspection;
      if (waited < 0) return errno;
    }
    if (killed && expired) return ETIMEDOUT;
    poll(NULL, 0, 5);
  }
}
