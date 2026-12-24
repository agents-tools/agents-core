#ifndef CORE_CPLATFORM_H
#define CORE_CPLATFORM_H

#include "DuplexProcess.h"
#include "RegisteredProcess.h"
#include "SHA256.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdlib.h>
#include <stdint.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/xattr.h>
#include <sys/wait.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <sys/acl.h>
#endif

// Decodes a bounded ZIP member and verifies its CRC. Supports stored and raw-deflate members.
bool platform_zip_member(const unsigned char *input, size_t inputSize, unsigned int method,
                         unsigned char *output, size_t outputSize, unsigned int expectedCRC);
int platform_flock(int descriptor, int operation);
struct timespec platform_stat_mtime(const struct stat *info);
// Borrowed directory fds. Includes equality. Returns a POSIX error on failure.
int platform_directory_contains(int ancestor, int directory, bool *contains);
// Borrowed directory fds. False also covers unavailable mount identity.
bool platform_directories_share_mount(int parent, int child);
// Probe one existing lease entry. ENOENT means absent. On success with busy
// false, length is the marker size read under the shared lock. A NULL buffer
// requests only contention status. The lock is released before returning.
int platform_probe_lease(int directory, const char *name, bool *busy,
                         void *marker, size_t capacity, size_t *length);
void platform_raise_open_file_limit(void);
int platform_access(int directory, const char *name, int mode);
const char *platform_entry_name(const struct dirent *entry);
bool platform_system_alias(const char *name);
int platform_exchange(int sourceDirectory, const char *name, int destinationDirectory, const char *destination);
int platform_rename_exclusive(int sourceDirectory, const char *name, int destinationDirectory, const char *destination);
bool platform_same_generation(const struct stat *first, const struct stat *second);
int platform_fsync(int descriptor);
int platform_full_sync(int descriptor);
#if defined(__APPLE__)
struct platform_volume_identity {
  dev_t device;
  int32_t fsid[2];
};
bool platform_apfs_volume(int descriptor, struct platform_volume_identity *identity);
bool platform_apfs_single_store(int descriptor);
#endif
int platform_directory_birthtime(int descriptor, int64_t *seconds, int64_t *nanoseconds);
// Returns 0 on success, 1 for a clean byte-copy fallback, or -1 with errno.
int platform_clone_regular_file(int src_fd, int dst_dir_fd, const char *dst_name);
int platform_copy_data(int source, int destination);
int platform_copy_metadata(int source, int destination, mode_t mode);
#if !defined(__APPLE__)
int platform_copy_link_metadata(int sourceDirectory, const char *source,
                                int destinationDirectory, const char *destination);
#endif

// ACL bytes are descriptor-derived, ordered, and platform-specific: Darwin's
// external ACL representation or Linux's POSIX ACL xattr format. No names or
// directory-service lookups participate in capture or evaluation.
enum {
  PLATFORM_ACCESS_OWNER_DENIED = 1,
  PLATFORM_ACCESS_EXTERNAL_READ = 2,
  PLATFORM_ACCESS_EXTERNAL_WRITE = 4,
  PLATFORM_ACCESS_EXTERNAL_SEARCH = 8,
  PLATFORM_ACCESS_EXTERNAL_CONTROL = 16
};
struct platform_file_access {
  struct stat info;
  void *acl;
  size_t acl_size;
  void *default_acl;
  size_t default_acl_size;
  unsigned int assessment;
};
// Failure never changes the object. Success owns allocations released by dispose.
int platform_read_file_access(int descriptor, struct platform_file_access *result);
void platform_dispose_file_access(struct platform_file_access *value);

// Returns a POSIX error number, as posix_spawn does. The caller owns all fds.
// In the child only stdin, stdout, stderr and the specified lock survive exec.
int platform_spawn(pid_t *pid, const char *executable, char *const argv[],
                   char *const environment[], const char *directory, int lock,
                   int input, int output, int error);

#endif
