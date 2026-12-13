import CPlatform
import Foundation

#if os(macOS)
  import CryptoKit
#endif

func accountFingerprint(at root: URL) throws -> String? {
  let files = try accountFiles(in: root, components: []).sorted {
    $0.utf8.lexicographicallyPrecedes($1.utf8)
  }
  var digest = CredentialDigest()
  var hasContent = false
  for relative in files {
    let parts = relative.split(separator: "/").map(String.init)
    guard
      let parent = CredentialPaths.openAccountDirectory(root, components: Array(parts.dropLast())),
      let name = parts.last
    else { throw CredentialError.unsafeFilesystemItem }
    defer { close(parent) }
    let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else {
      throw CredentialError.filesystem(operation: "open an account file", code: errno)
    }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }

    var info = stat()
    guard fstat(fd, &info) == 0 else {
      throw CredentialError.filesystem(operation: "inspect an account file", code: errno)
    }
    try CredentialPaths.validate(info, type: S_IFREG)
    hasContent = hasContent || info.st_size > 0

    // Length prefixes distinguish paths and contents without decoding credential bytes.
    var pathLength = UInt64(relative.utf8.count).bigEndian
    var fileLength = UInt64(info.st_size).bigEndian
    withUnsafeBytes(of: &pathLength) { digest.update(bufferPointer: $0) }
    digest.update(data: Data(relative.utf8))
    withUnsafeBytes(of: &fileLength) { digest.update(bufferPointer: $0) }
    var remaining = info.st_size
    do {
      while remaining > 0 {
        guard let chunk = try file.read(upToCount: Int(min(remaining, 65_536))), !chunk.isEmpty
        else { throw CredentialError.unsafeFilesystemItem }
        digest.update(data: chunk)
        remaining -= off_t(chunk.count)
      }
      guard try file.read(upToCount: 1)?.isEmpty != false else {
        throw CredentialError.unsafeFilesystemItem
      }
    } catch {
      throw CredentialError.filesystem(operation: "read a stable account file", code: 0)
    }
  }
  guard hasContent else { return nil }
  return "sha256:" + digest.finalize().map { String(format: "%02x", $0) }.joined()
}

private func accountFiles(in root: URL, components: [String]) throws -> [String] {
  guard components.count <= 64,
    let fd = CredentialPaths.openAccountDirectory(root, components: components)
  else { throw CredentialError.unsafeFilesystemItem }
  guard let directory = fdopendir(fd) else {
    close(fd)
    throw CredentialError.unsafeFilesystemItem
  }
  defer { closedir(directory) }
  var files: [String] = []
  while true {
    errno = 0
    guard let entry = readdir(directory) else {
      guard errno == 0 else { throw CredentialError.unsafeFilesystemItem }
      return files
    }
    guard let name = String(validatingCString: platform_entry_name(entry)) else {
      throw CredentialError.unsafeFilesystemItem
    }
    if name == "." || name == ".." { continue }
    var info = stat()
    guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
      throw CredentialError.unsafeFilesystemItem
    }
    let path = components + [name]
    if info.st_mode & S_IFMT == S_IFDIR {
      try CredentialPaths.validate(info, type: S_IFDIR)
      files += try accountFiles(in: root, components: path)
    } else {
      try CredentialPaths.validate(info, type: S_IFREG)
      files.append(path.joined(separator: "/"))
    }
  }
}

package struct CredentialDigest {
  #if os(macOS)
    private var state = SHA256()

    mutating func update(bufferPointer: UnsafeRawBufferPointer) {
      state.update(bufferPointer: bufferPointer)
    }

    mutating func finalize() -> [UInt8] { Array(state.finalize()) }
  #else
    private var state = platform_sha256()
    init() { platform_sha256_init(&state) }

    mutating func update(bufferPointer: UnsafeRawBufferPointer) {
      platform_sha256_update(&state, bufferPointer.baseAddress, bufferPointer.count)
    }

    mutating func finalize() -> [UInt8] {
      var bytes = [UInt8](repeating: 0, count: 32)
      platform_sha256_final(&state, &bytes)
      return bytes
    }
  #endif

  mutating func update(data: Data) { data.withUnsafeBytes { update(bufferPointer: $0) } }

  package static func hash(data: Data) -> [UInt8] {
    var digest = Self()
    digest.update(data: data)
    return digest.finalize()
  }
}
