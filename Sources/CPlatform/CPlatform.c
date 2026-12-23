#define _GNU_SOURCE 1
#include "CPlatform.h"

#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <spawn.h>
#include <sys/resource.h>
#include <zlib.h>

#if defined(__APPLE__)
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/storage/IOMedia.h>
#include <IOKit/storage/IOStorageProtocolCharacteristics.h>
#include <copyfile.h>
#include <sys/clonefile.h>
#include <sys/mount.h>
#include <sys/sysctl.h>
#else
#include <sys/syscall.h>
#include <linux/stat.h>
#include <linux/fs.h>
#include <sys/ioctl.h>
#endif

bool platform_zip_member(const unsigned char *input, size_t inputSize, unsigned int method,
                         unsigned char *output, size_t outputSize, unsigned int expectedCRC) {
  if (inputSize > UINT_MAX || outputSize > UINT_MAX) return false;
  if (method == 0) {
    if (inputSize != outputSize) return false;
    if (outputSize) memcpy(output, input, outputSize);
  } else if (method == 8) {
    unsigned char empty;
    z_stream stream = {0};
    stream.next_in = (Bytef *)input;
    stream.avail_in = (uInt)inputSize;
    stream.next_out = outputSize ? output : &empty;
    stream.avail_out = outputSize ? (uInt)outputSize : 1;
    if (inflateInit2(&stream, -MAX_WBITS) != Z_OK) return false;
    int status = inflate(&stream, Z_FINISH);
    bool valid = status == Z_STREAM_END && stream.total_in == inputSize &&
                 stream.total_out == outputSize;
    inflateEnd(&stream);
    if (!valid) return false;
  } else {
    return false;
  }
  return crc32(0, output, (uInt)outputSize) == expectedCRC;
}

int platform_flock(int descriptor, int operation) {
  return flock(descriptor, operation);
}

void platform_raise_open_file_limit(void) {
  struct rlimit limit;
  if (getrlimit(RLIMIT_NOFILE, &limit) != 0 || limit.rlim_cur >= limit.rlim_max) return;
  rlim_t ceiling = limit.rlim_max;
#if defined(__APPLE__)
  int maximum;
  size_t size = sizeof(maximum);
  if (sysctlbyname("kern.maxfilesperproc", &maximum, &size, NULL, 0) != 0 ||
      size != sizeof(maximum) || maximum <= 0) return;
  if ((rlim_t)maximum < ceiling) ceiling = (rlim_t)maximum;
#endif
  if (ceiling == RLIM_INFINITY || ceiling <= limit.rlim_cur) return;
  limit.rlim_cur = ceiling;
  (void)setrlimit(RLIMIT_NOFILE, &limit);
}

int platform_access(int directory, const char *name, int mode) {
  return faccessat(directory, name, mode, AT_EACCESS);
}

const char *platform_entry_name(const struct dirent *entry) {
  return entry->d_name;
}

bool platform_system_alias(const char *name) {
#if defined(__APPLE__)
  return strcmp(name, "var") == 0 || strcmp(name, "tmp") == 0 || strcmp(name, "etc") == 0;
#else
  (void)name;
  return false;
#endif
}

int platform_exchange(int sourceDirectory, const char *name, int destinationDirectory, const char *destination) {
#if defined(__APPLE__)
  return renameatx_np(sourceDirectory, name, destinationDirectory, destination, RENAME_SWAP);
#else
  // Call the kernel primitive without relying on the libc Swift overlay.
  return (int)syscall(SYS_renameat2, sourceDirectory, name, destinationDirectory, destination, 2 /* RENAME_EXCHANGE */);
#endif
}

int platform_rename_exclusive(int sourceDirectory, const char *name, int destinationDirectory, const char *destination) {
#if defined(__APPLE__)
  return renameatx_np(sourceDirectory, name, destinationDirectory, destination, RENAME_EXCL);
#else
  return (int)syscall(SYS_renameat2, sourceDirectory, name, destinationDirectory, destination, 1 /* RENAME_NOREPLACE */);
#endif
}

bool platform_same_generation(const struct stat *first, const struct stat *second) {
#if defined(__APPLE__)
#define MTIME st_mtimespec
#define CTIME st_ctimespec
#else
#define MTIME st_mtim
#define CTIME st_ctim
#endif
  return first->st_dev == second->st_dev && first->st_ino == second->st_ino &&
    first->st_mode == second->st_mode && first->st_size == second->st_size &&
    first->MTIME.tv_sec == second->MTIME.tv_sec && first->MTIME.tv_nsec == second->MTIME.tv_nsec &&
    first->CTIME.tv_sec == second->CTIME.tv_sec && first->CTIME.tv_nsec == second->CTIME.tv_nsec;
#undef MTIME
#undef CTIME
}

int platform_directory_birthtime(int descriptor, int64_t *seconds, int64_t *nanoseconds) {
#if defined(__APPLE__)
  struct stat info;
  if (fstat(descriptor, &info) != 0) return -1;
  *seconds = info.st_birthtimespec.tv_sec;
  *nanoseconds = info.st_birthtimespec.tv_nsec;
#else
  struct statx info;
  if (syscall(SYS_statx, descriptor, "", AT_EMPTY_PATH, STATX_BTIME, &info) != 0) return -1;
  if (!(info.stx_mask & STATX_BTIME)) { errno = ENOTSUP; return -1; }
  *seconds = info.stx_btime.tv_sec;
  *nanoseconds = info.stx_btime.tv_nsec;
#endif
  return 0;
}

int platform_fsync(int descriptor) {
  int result;
  do { result = fsync(descriptor); } while (result < 0 && errno == EINTR);
  return result;
}

int platform_full_sync(int descriptor) {
#if defined(__APPLE__)
  int result;
  do { result = fcntl(descriptor, F_FULLFSYNC); } while (result < 0 && errno == EINTR);
  return result;
#else
  return platform_fsync(descriptor);
#endif
}

#if defined(__APPLE__)
static bool local_apfs(int descriptor, struct statfs *mount) {
  return fstatfs(descriptor, mount) == 0 && (mount->f_flags & MNT_LOCAL) &&
    strcmp(mount->f_fstypename, "apfs") == 0;
}

bool platform_apfs_volume(int descriptor, struct platform_volume_identity *identity) {
  struct statfs mount;
  struct stat entry;
  if (!local_apfs(descriptor, &mount) || fstat(descriptor, &entry) != 0) return false;
  identity->device = entry.st_dev;
  memcpy(identity->fsid, mount.f_fsid.val, sizeof(identity->fsid));
  return true;
}

static io_registry_entry_t unique_entry(io_iterator_t iterator) {
  io_registry_entry_t entry = IOIteratorNext(iterator);
  io_registry_entry_t other = IOIteratorNext(iterator);
  if (other || !IOIteratorIsValid(iterator)) {
    if (other) IOObjectRelease(other);
    if (entry) IOObjectRelease(entry);
    entry = IO_OBJECT_NULL;
  }
  IOObjectRelease(iterator);
  return entry;
}

static bool take_provider(io_registry_entry_t *entry, const char *type) {
  io_iterator_t providers;
  io_registry_entry_t parent = IO_OBJECT_NULL;
  if (IORegistryEntryGetParentIterator(*entry, kIOServicePlane, &providers) == KERN_SUCCESS) {
    parent = unique_entry(providers);
  }
  IOObjectRelease(*entry);
  *entry = parent;
  return parent && IOObjectConformsTo(parent, type);
}

bool platform_apfs_single_store(int descriptor) {
  struct statfs mount;
  if (!local_apfs(descriptor, &mount) || strncmp(mount.f_mntfromname, "/dev/disk", 9) != 0) {
    return false;
  }
  CFMutableDictionaryRef matching = IOBSDNameMatching(kIOMainPortDefault, 0, mount.f_mntfromname + 5);
  if (!matching) return false;
  io_iterator_t matches;
  if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &matches) != KERN_SUCCESS) {
    return false;
  }
  io_registry_entry_t entry = unique_entry(matches);
  if (!entry) return false;
  bool single = false;
  if (IOObjectConformsTo(entry, "AppleAPFSSnapshot") && !take_provider(&entry, "AppleAPFSVolume")) {
    goto done;
  }
  if (!IOObjectConformsTo(entry, "AppleAPFSVolume") ||
      !take_provider(&entry, "AppleAPFSContainer") ||
      !take_provider(&entry, "AppleAPFSMedia") ||
      !take_provider(&entry, "AppleAPFSContainerScheme")) goto done;

  // A composited scheme can import multiple physical stores through one logical provider.
  CFTypeRef composited = IORegistryEntryCreateCFProperty(
    entry, CFSTR("APFSComposited"), kCFAllocatorDefault, 0);
  bool ordinary = composited == kCFBooleanFalse;
  if (composited) CFRelease(composited);
  if (!ordinary || !take_provider(&entry, kIOMediaClass)) goto done;
  CFTypeRef content = IORegistryEntryCreateCFProperty(
    entry, CFSTR(kIOMediaContentKey), kCFAllocatorDefault, 0);
  bool store = content && CFEqual(content, CFSTR("7C3457EF-0000-11AA-AA11-00306543ECAC"));
  if (content) CFRelease(content);
  if (!store ||
      !take_provider(&entry, "IOGUIDPartitionScheme") ||
      !take_provider(&entry, kIOMediaClass)) goto done;
  CFTypeRef whole = IORegistryEntryCreateCFProperty(
    entry, CFSTR(kIOMediaWholeKey), kCFAllocatorDefault, 0);
  bool whole_media = whole == kCFBooleanTrue;
  if (whole) CFRelease(whole);
  if (!whole_media ||
      !take_provider(&entry, "IOBlockStorageDriver") ||
      !take_provider(&entry, "IOBlockStorageDevice")) goto done;

  // An image, virtual media or externally aggregated disk need not have one hardware cache.
  CFTypeRef protocol = IORegistryEntryCreateCFProperty(
    entry, CFSTR(kIOPropertyProtocolCharacteristicsKey), kCFAllocatorDefault, 0);
  if (protocol && CFGetTypeID(protocol) == CFDictionaryGetTypeID()) {
    CFTypeRef location = CFDictionaryGetValue(protocol, CFSTR(kIOPropertyPhysicalInterconnectLocationKey));
    single = location && CFEqual(location, CFSTR(kIOPropertyInternalKey));
  }
  if (protocol) CFRelease(protocol);
done:
  if (entry) IOObjectRelease(entry);
  return single;
}
#endif

int platform_clone_regular_file(int src_fd, int dst_dir_fd, const char *dst_name) {
#if defined(__APPLE__)
  if (fclonefileat(src_fd, dst_dir_fd, dst_name, 0) == 0) return 0;
  int error = errno;
#else
  int dst_fd = openat(dst_dir_fd, dst_name,
                      O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
  if (dst_fd < 0) return -1;
  int result = ioctl(dst_fd, FICLONE, src_fd);
  int error = errno;
  int close_error = close(dst_fd) < 0 ? errno : 0;
  if (result == 0 && !close_error) return 0;
  if (unlinkat(dst_dir_fd, dst_name, 0) < 0) return -1;
  if (close_error) {
    errno = close_error;
    return -1;
  }
  // Some filesystems reject FICLONE on otherwise valid regular descriptors.
  if (error == EBADF || error == EPERM) {
    struct stat source;
    if (fstat(src_fd, &source) == 0 && S_ISREG(source.st_mode)) return 1;
  }
#endif
  if (error == EXDEV || error == ENOTSUP || error == EOPNOTSUPP ||
      error == ENOSYS || error == EINVAL) return 1;
  errno = error;
  return -1;
}

int platform_copy_data(int source, int destination) {
#if defined(__APPLE__)
  return fcopyfile(source, destination, NULL, COPYFILE_DATA);
#else
  char buffer[65536];
  for (;;) {
    ssize_t count;
    do { count = read(source, buffer, sizeof(buffer)); } while (count < 0 && errno == EINTR);
    if (count < 0) return -1;
    if (count == 0) return 0;
    ssize_t offset = 0;
    while (offset < count) {
      ssize_t written = write(destination, buffer + offset, (size_t)(count - offset));
      if (written < 0 && errno == EINTR) continue;
      if (written <= 0) {
        if (written == 0) errno = EIO;
        return -1;
      }
      offset += written;
    }
  }
#endif
}

#if !defined(__APPLE__)
// POSIX ACLs are Linux system.posix_acl_* xattrs. Copy them along with all other
// attributes, without requiring libacl or an external executable.
static int copy_xattrs(int source, int destination, const char *sourceLink,
                       const char *destinationLink) {
  ssize_t size = sourceLink ? llistxattr(sourceLink, NULL, 0) : flistxattr(source, NULL, 0);
  if (size < 0) return errno == ENOTSUP ? 0 : -1;
  char *names = malloc(size ? (size_t)size : 1);
  if (!names) { errno = ENOMEM; return -1; }
  ssize_t count = sourceLink ? llistxattr(sourceLink, names, (size_t)size)
                             : flistxattr(source, names, (size_t)size);
  if (count < 0 || count > size) {
    if (count > size) errno = ERANGE;
    free(names);
    return -1;
  }
  // A new entry may inherit a default ACL from its parent. Remove destination
  // attributes absent from the source before restoring the source's metadata.
  ssize_t targetSize = destinationLink ? llistxattr(destinationLink, NULL, 0)
                                       : flistxattr(destination, NULL, 0);
  if (targetSize < 0) { free(names); return -1; }
  char *targetNames = malloc(targetSize ? (size_t)targetSize : 1);
  if (!targetNames) { free(names); errno = ENOMEM; return -1; }
  ssize_t targetCount = destinationLink ? llistxattr(destinationLink, targetNames, (size_t)targetSize)
                                        : flistxattr(destination, targetNames, (size_t)targetSize);
  if (targetCount < 0 || targetCount > targetSize) {
    if (targetCount > targetSize) errno = ERANGE;
    free(targetNames);
    free(names);
    return -1;
  }
  int result = 0;
  for (ssize_t offset = 0; offset < targetCount;) {
    const char *name = targetNames + offset;
    offset += (ssize_t)strlen(name) + 1;
    bool found = false;
    for (ssize_t i = 0; i < count; i += (ssize_t)strlen(names + i) + 1) {
      if (strcmp(name, names + i) == 0) { found = true; break; }
    }
    if (!found) {
      result = destinationLink ? lremovexattr(destinationLink, name)
                                : fremovexattr(destination, name);
      if (result < 0) break;
    }
  }
  free(targetNames);
  if (result < 0) { free(names); return -1; }
  // Setting an access ACL may make the destination read-only. Install it only
  // after every other xattr, while the staging file still has owner write access.
  for (int pass = 0; pass < 2 && result == 0; ++pass) {
    for (ssize_t offset = 0; offset < count;) {
      const char *name = names + offset;
      offset += (ssize_t)strlen(name) + 1;
      bool accessACL = strcmp(name, "system.posix_acl_access") == 0;
      if (accessACL != (pass == 1)) continue;
      ssize_t length = sourceLink ? lgetxattr(sourceLink, name, NULL, 0)
                                  : fgetxattr(source, name, NULL, 0);
      if (length < 0) { result = -1; break; }
      void *value = malloc(length ? (size_t)length : 1);
      if (!value) { errno = ENOMEM; result = -1; break; }
      ssize_t readCount = sourceLink ? lgetxattr(sourceLink, name, value, (size_t)length)
                                     : fgetxattr(source, name, value, (size_t)length);
      if (readCount < 0 || readCount > length) {
        if (readCount > length) errno = ERANGE;
        free(value);
        result = -1;
        break;
      }
      result = destinationLink ? lsetxattr(destinationLink, name, value, (size_t)readCount, 0)
                                : fsetxattr(destination, name, value, (size_t)readCount, 0);
      free(value);
      if (result < 0) break;
    }
  }
  int error = errno;
  free(names);
  errno = error;
  return result;
}
#endif

int platform_copy_metadata(int source, int destination, mode_t mode) {
#if defined(__APPLE__)
  if (fcopyfile(source, destination, NULL, COPYFILE_METADATA) < 0) return -1;
#else
  struct stat info;
  if (fstat(source, &info) < 0) return -1;
  // Inherited default ACLs can restrict even a freshly created staging entry.
  if (fchmod(destination, S_ISDIR(mode) ? 0700 : 0600) < 0) return -1;
  if (copy_xattrs(source, destination, NULL, NULL) < 0) return -1;
  const struct timespec times[2] = {info.st_atim, info.st_mtim};
  if (futimens(destination, times) < 0) return -1;
#endif
  return fchmod(destination, mode & 07777);
}

#if !defined(__APPLE__)
int platform_copy_link_metadata(int sourceDirectory, const char *source,
                                int destinationDirectory, const char *destination) {
  // /proc/self/fd keeps both parent paths anchored to the pinned descriptors;
  // l*xattr and AT_SYMLINK_NOFOLLOW operate on the links, never their targets.
  char origin[64 + NAME_MAX], target[64 + NAME_MAX];
  int n = snprintf(origin, sizeof(origin), "/proc/self/fd/%d/%s", sourceDirectory, source);
  int m = snprintf(target, sizeof(target), "/proc/self/fd/%d/%s", destinationDirectory, destination);
  if (n < 0 || m < 0 || (size_t)n >= sizeof(origin) || (size_t)m >= sizeof(target)) {
    errno = ENAMETOOLONG;
    return -1;
  }
  struct stat info;
  if (fstatat(sourceDirectory, source, &info, AT_SYMLINK_NOFOLLOW) < 0) return -1;
  if (!S_ISLNK(info.st_mode)) { errno = EINVAL; return -1; }
  if (copy_xattrs(-1, -1, origin, target) < 0) return -1;
  const struct timespec times[2] = {info.st_atim, info.st_mtim};
  return utimensat(destinationDirectory, destination, times, AT_SYMLINK_NOFOLLOW);
}
#endif

void platform_dispose_file_access(struct platform_file_access *value) {
  free(value->acl);
  free(value->default_acl);
  memset(value, 0, sizeof(*value));
}

static unsigned int access_permissions(unsigned int permissions) {
  return ((permissions & 4) ? PLATFORM_ACCESS_EXTERNAL_READ : 0) |
    ((permissions & 2) ? PLATFORM_ACCESS_EXTERNAL_WRITE : 0) |
    ((permissions & 1) ? PLATFORM_ACCESS_EXTERNAL_SEARCH : 0);
}

#if defined(__APPLE__)
static int read_access_acl(int descriptor, struct platform_file_access *value) {
  acl_t acl = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED);
  // Darwin reports ENOENT for an absent extended ACL even on a valid open fd.
  // fstat brackets this read; unsupported/denied ACL queries still fail closed.
  if (!acl) return errno == ENOENT ? 0 : -1;
  int result = -1;
  ssize_t size = acl_size(acl);
  if (size < 0) goto done;
  // acl_copy_ext uses the portable external representation, including ordered
  // qualifiers, permissions and inheritance flags, without resolving UUIDs.
  value->acl = calloc(size ? (size_t)size : 1, 1);
  if (!value->acl) { errno = ENOMEM; goto done; }
  ssize_t count = acl_copy_ext(value->acl, acl, size);
  if (count < 0) goto done;
  value->acl_size = (size_t)count;
  acl_entry_t entry;
  int status = acl_get_entry(acl, ACL_FIRST_ENTRY, &entry);
  while (status == 0) {
    acl_tag_t tag;
    acl_flagset_t flags;
    acl_permset_mask_t permissions;
    if (acl_get_tag_type(entry, &tag) < 0 || acl_get_flagset_np(entry, &flags) < 0 ||
        acl_get_permset_mask_np(entry, &permissions) < 0) goto done;
    if (tag != ACL_EXTENDED_ALLOW && tag != ACL_EXTENDED_DENY) { errno = ENOTSUP; goto done; }
    const acl_permset_mask_t known = ACL_READ_DATA | ACL_WRITE_DATA | ACL_EXECUTE |
      ACL_DELETE | ACL_APPEND_DATA | ACL_DELETE_CHILD | ACL_READ_ATTRIBUTES |
      ACL_WRITE_ATTRIBUTES | ACL_READ_EXTATTRIBUTES | ACL_WRITE_EXTATTRIBUTES |
      ACL_READ_SECURITY | ACL_WRITE_SECURITY | ACL_CHANGE_OWNER | ACL_SYNCHRONIZE;
    if (permissions & ~known) { errno = ENOTSUP; goto done; }
    int inheritOnly = acl_get_flag_np(flags, ACL_ENTRY_ONLY_INHERIT);
    if (inheritOnly < 0) goto done;
    if (!inheritOnly) {
      const acl_permset_mask_t read = ACL_READ_DATA;
      const acl_permset_mask_t write = ACL_WRITE_DATA | ACL_APPEND_DATA;
      const acl_permset_mask_t control = ACL_DELETE | ACL_DELETE_CHILD |
        ACL_WRITE_SECURITY | ACL_CHANGE_OWNER | ACL_WRITE_ATTRIBUTES | ACL_WRITE_EXTATTRIBUTES;
      const acl_permset_mask_t required = read | write | control |
        (S_ISDIR(value->info.st_mode) ? ACL_SEARCH : 0);
      // Without identity-directory resolution a deny may apply to the owner.
      // Reject that unprovable layout; do not reorder ACEs or guess membership.
      if (tag == ACL_EXTENDED_DENY && (permissions & required)) {
        value->assessment |= PLATFORM_ACCESS_OWNER_DENIED;
      }
      if (tag == ACL_EXTENDED_ALLOW) {
        if (permissions & read) value->assessment |= PLATFORM_ACCESS_EXTERNAL_READ;
        if (permissions & write) value->assessment |= PLATFORM_ACCESS_EXTERNAL_WRITE;
        if (permissions & ACL_SEARCH) value->assessment |= PLATFORM_ACCESS_EXTERNAL_SEARCH;
        if (permissions & control) value->assessment |= PLATFORM_ACCESS_EXTERNAL_CONTROL;
      }
    }
    status = acl_get_entry(acl, ACL_NEXT_ENTRY, &entry);
  }
  // Darwin returns -1/EINVAL at the end of iteration, unlike the POSIX API.
  if (errno != EINVAL) goto done;
  result = 0;
done:;
  int error = errno;
  acl_free(acl);
  errno = error;
  return result;
}
#else
static int read_acl_xattr(int descriptor, const char *name, void **bytes, size_t *length) {
  ssize_t size = fgetxattr(descriptor, name, NULL, 0);
  if (size < 0) return errno == ENODATA ? 0 : -1;
  *bytes = malloc(size ? (size_t)size : 1);
  if (!*bytes) { errno = ENOMEM; return -1; }
  ssize_t count = fgetxattr(descriptor, name, *bytes, (size_t)size);
  if (count < 0) return -1;
  if (count != size) { errno = EAGAIN; return -1; }
  *length = (size_t)count;
  return 0;
}

static unsigned int acl_u16(const unsigned char *p) {
  return (unsigned int)p[0] | ((unsigned int)p[1] << 8);
}

static uint32_t acl_u32(const unsigned char *p) {
  return (uint32_t)acl_u16(p) | ((uint32_t)acl_u16(p + 2) << 16);
}

// The kernel validates installed ACLs. Validate the representation as well so an
// unrecognized format never becomes an empty/permissive guessed assessment.
static int posix_acl_permissions(const void *bytes, size_t size, uid_t owner,
                                  unsigned int *ownerPermissions, unsigned int *external) {
  const unsigned char *p = bytes;
  if (size < 4 || (size - 4) % 8 != 0 || acl_u32(p) != 2) { errno = ENOTSUP; return -1; }
  unsigned int seen = 0, group = 0, named = 0, other = 0, mask = 7;
  bool hasNamed = false;
  for (size_t offset = 4; offset < size; offset += 8) {
    unsigned int tag = acl_u16(p + offset), permissions = acl_u16(p + offset + 2);
    uint32_t identifier = acl_u32(p + offset + 4);
    if (permissions > 7) { errno = ENOTSUP; return -1; }
    if (tag == 2 || tag == 8) {
      if (identifier == UINT32_MAX) { errno = ENOTSUP; return -1; }
      hasNamed = true;
      // The owning user's class always wins over a named entry for that uid.
      if (tag == 8 || identifier != owner) named |= permissions;
      continue;
    }
    if (identifier != UINT32_MAX || (seen & tag)) { errno = ENOTSUP; return -1; }
    seen |= tag;
    switch (tag) {
      case 1: *ownerPermissions = permissions; break;
      case 4: group = permissions; break;
      case 16: mask = permissions; break;
      case 32: other = permissions; break;
      default: errno = ENOTSUP; return -1;
    }
  }
  if ((seen & 37) != 37 || (hasNamed && !(seen & 16))) { errno = ENOTSUP; return -1; }
  *external = ((group | named) & mask) | other;
  return 0;
}

static int read_access_acl(int descriptor, struct platform_file_access *value) {
  if (read_acl_xattr(descriptor, "system.posix_acl_access", &value->acl, &value->acl_size) < 0) return -1;
  unsigned int owner = (value->info.st_mode >> 6) & 7;
  unsigned int external = (value->info.st_mode & 7) | ((value->info.st_mode >> 3) & 7);
  if (value->acl && posix_acl_permissions(value->acl, value->acl_size, value->info.st_uid,
                                         &owner, &external) < 0) return -1;
  value->assessment = access_permissions(external);
  unsigned int required = S_ISDIR(value->info.st_mode) ? 7 : 6;
  if ((owner & required) != required) value->assessment |= PLATFORM_ACCESS_OWNER_DENIED;
  if (S_ISDIR(value->info.st_mode)) {
    if (read_acl_xattr(descriptor, "system.posix_acl_default", &value->default_acl,
                       &value->default_acl_size) < 0) return -1;
    if (value->default_acl) {
      unsigned int ignoredOwner, ignoredExternal;
      if (posix_acl_permissions(value->default_acl, value->default_acl_size, value->info.st_uid,
                                &ignoredOwner, &ignoredExternal) < 0) return -1;
    }
  }
  return 0;
}
#endif

int platform_read_file_access(int descriptor, struct platform_file_access *result) {
  memset(result, 0, sizeof(*result));
  if (fstat(descriptor, &result->info) < 0) return -1;
  if (!S_ISREG(result->info.st_mode) && !S_ISDIR(result->info.st_mode)) {
    errno = EINVAL;
    return -1;
  }
  unsigned int owner = (result->info.st_mode >> 6) & 7;
  unsigned int required = S_ISDIR(result->info.st_mode) ? 7 : 6;
  result->assessment = access_permissions((result->info.st_mode & 7) | ((result->info.st_mode >> 3) & 7));
  if ((owner & required) != required) result->assessment |= PLATFORM_ACCESS_OWNER_DENIED;
  if (read_access_acl(descriptor, result) < 0) goto failed;
  struct stat after;
  if (fstat(descriptor, &after) < 0) goto failed;
  if (!platform_same_generation(&result->info, &after) ||
      result->info.st_uid != after.st_uid || result->info.st_gid != after.st_gid ||
      result->info.st_nlink != after.st_nlink) { errno = EAGAIN; goto failed; }
  return 0;
failed:;
  int error = errno;
  platform_dispose_file_access(result);
  errno = error;
  return -1;
}

int platform_spawn(pid_t *pid, const char *executable, char *const argv[],
                   char *const environment[], const char *directory, int lock,
                   int input, int output, int error) {
  posix_spawn_file_actions_t actions;
  posix_spawnattr_t attributes;
  int result = posix_spawn_file_actions_init(&actions);
  if (result != 0) return result;
  result = posix_spawnattr_init(&attributes);
  if (result != 0) { posix_spawn_file_actions_destroy(&actions); return result; }
#define CHECK(call) do { result = (call); if (result != 0) goto done; } while (0)
#if defined(__APPLE__)
  CHECK(posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT));
  if (input == STDIN_FILENO) CHECK(posix_spawn_file_actions_addinherit_np(&actions, STDIN_FILENO));
#else
  if (input == STDIN_FILENO) CHECK(posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDIN_FILENO));
#endif
  if (input > STDIN_FILENO) {
    CHECK(posix_spawn_file_actions_adddup2(&actions, input, STDIN_FILENO));
  } else if (input < 0) {
    CHECK(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0));
  }
  // The _np spelling is required on macOS 15 and glibc 2.34.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  if (directory) CHECK(posix_spawn_file_actions_addchdir_np(&actions, directory));
#pragma clang diagnostic pop
  CHECK(posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO));
  CHECK(posix_spawn_file_actions_adddup2(&actions, error, STDERR_FILENO));
#if defined(__APPLE__)
  CHECK(posix_spawn_file_actions_addinherit_np(&actions, lock));
#else
  // All sources have been duplicated above fd 2 by the caller. Install the lock
  // last at fd 3, then close everything higher without enumerating a racy fd list.
  CHECK(posix_spawn_file_actions_adddup2(&actions, lock, 3));
  CHECK(posix_spawn_file_actions_addclosefrom_np(&actions, 4));
#endif
  result = posix_spawn(pid, executable, &actions, &attributes, argv, environment);
done:
  posix_spawnattr_destroy(&attributes);
  posix_spawn_file_actions_destroy(&actions);
#undef CHECK
  return result;
}
