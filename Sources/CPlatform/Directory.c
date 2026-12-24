#define _GNU_SOURCE 1
#include "CPlatform.h"
#include <string.h>

#if defined(__APPLE__)
#include <sys/mount.h>
#else
#include <stdio.h>

static bool directory_mount_id(int fd, unsigned long long *id) {
  char path[64], line[128];
  snprintf(path, sizeof(path), "/proc/self/fdinfo/%d", fd);
  FILE *info = fopen(path, "re");
  if (!info) return false;
  bool found = false;
  while (fgets(line, sizeof(line), info)) {
    char extra;
    if (strncmp(line, "mnt_id:", 7) == 0) {
      found = sscanf(line + 7, "%llu %c", id, &extra) == 1;
      break;
    }
  }
  fclose(info);
  return found;
}
#endif

bool platform_directories_share_mount(int parent, int child) {
#if defined(__APPLE__)
  struct statfs first, second;
  return fstatfs(parent, &first) == 0 && fstatfs(child, &second) == 0 &&
         first.f_fsid.val[0] == second.f_fsid.val[0] &&
         first.f_fsid.val[1] == second.f_fsid.val[1] &&
         strcmp(first.f_mntonname, second.f_mntonname) == 0;
#else
  // ".." can walk out of a bind mount while st_dev remains the same.
  unsigned long long first, second;
  return directory_mount_id(parent, &first) && directory_mount_id(child, &second) &&
         first == second;
#endif
}

struct timespec platform_stat_mtime(const struct stat *info) {
#if defined(__APPLE__)
  return info->st_mtimespec;
#else
  return info->st_mtim;
#endif
}

static bool same_directory(const struct stat *a, const struct stat *b) {
  return a->st_dev == b->st_dev && a->st_ino == b->st_ino;
}

int platform_directory_contains(int ancestor, int directory, bool *contains) {
  struct stat target, current;
  if (fstat(ancestor, &target) < 0 || fstat(directory, &current) < 0) return errno;
  if (!S_ISDIR(target.st_mode) || !S_ISDIR(current.st_mode)) return ENOTDIR;
  *contains = false;
#if defined(__APPLE__)
  // ".." through a firmlink can skip the APFS Data root. Walk the physical
  // spelling from / and require its final inode to match the borrowed fd.
  char path[PATH_MAX];
  if (fcntl(directory, F_GETPATH_NOFIRMLINK, path) < 0) return errno;
  if (path[0] != '/') return EINVAL;
  const int flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_DIRECTORY;
  int fd = open("/", flags);
  if (fd < 0) return errno;
  int result = 0;
  bool found = false;
  char *saved = NULL;
  char *name = strtok_r(path, "/", &saved);
  for (;;) {
    struct stat item;
    if (fstat(fd, &item) < 0) { result = errno; break; }
    if (same_directory(&target, &item)) found = true;
    if (!name) {
      if (!same_directory(&current, &item)) result = ESTALE;
      else *contains = found;
      break;
    }
    int next = openat(fd, name, flags);
    if (next < 0) { result = errno; break; }
    close(fd);
    fd = next;
    name = strtok_r(NULL, "/", &saved);
  }
#else
  int fd = fcntl(directory, F_DUPFD_CLOEXEC, 3);
  if (fd < 0) return errno;
  int result = 0;
  for (;;) {
    if (same_directory(&target, &current)) { *contains = true; break; }
    int parent = openat(fd, "..", O_PATH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (parent < 0) { result = errno; break; }
    close(fd);
    fd = parent;
    struct stat previous = current;
    if (fstat(fd, &current) < 0) { result = errno; break; }
    if (same_directory(&current, &previous)) break;
  }
#endif
  close(fd);
  return result;
}

int platform_probe_lease(int directory, const char *name, bool *busy,
                         void *marker, size_t capacity, size_t *length) {
  if (strchr(name, '/') || (marker && !length)) return EINVAL;
  *busy = false;
  if (length) *length = 0;
  int fd = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
  if (fd < 0) return errno;
  int result = 0;
  struct stat info;
  if (fstat(fd, &info) < 0) { result = errno; goto done; }
  if (!S_ISREG(info.st_mode) || info.st_nlink > 1 || info.st_uid != geteuid() ||
      (info.st_mode & 07777) != 0600) { result = EACCES; goto done; }
  if (info.st_nlink == 0) { result = ENOENT; goto done; }
  while (platform_flock(fd, LOCK_SH | LOCK_NB) < 0) {
    if (errno == EINTR) continue;
    if (errno == EWOULDBLOCK) *busy = true;
    else result = errno;
    goto done;
  }
  if (marker) {
    if (fstat(fd, &info) < 0) result = errno;
    else if (info.st_nlink == 0) result = ENOENT;
    else if ((uintmax_t)info.st_size > capacity) result = EOVERFLOW;
    else {
      ssize_t n;
      do { n = pread(fd, marker, (size_t)info.st_size, 0); } while (n < 0 && errno == EINTR);
      if (n != info.st_size) result = n < 0 ? errno : EIO;
      else *length = (size_t)n;
    }
  }
  if (platform_flock(fd, LOCK_UN) < 0 && !result) result = errno;
done:
  close(fd);
  return result;
}
