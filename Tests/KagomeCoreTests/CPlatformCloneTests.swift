import CPlatform
import Foundation
import Testing

@testable import KagomeCore

@Suite(.functionalFileSystem) struct CPlatformCloneTests {
  @Test func cloneIsIndependentAndNeverOverwritesAnExistingDestination() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let directory = try DirectoryHandle(at: root)
    let bytes = Data("source".utf8)
    try directory.write("file", data: bytes)
    let input = openat(directory.descriptor, "file", O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    try #require(input >= 0)
    defer { close(input) }
    let result = platform_clone_regular_file(input, directory.descriptor, "out")
    if result == 1 {
      #expect(try directory.info("out") == nil)
      try directory.copy("out", from: directory, named: "file", readOnlyFiles: true)
    } else {
      #expect(result == 0)
    }
    #expect(try directory.read("out") == bytes)
    let conflict = platform_clone_regular_file(input, directory.descriptor, "out")
    let code = errno
    #expect(conflict == -1 && code == EEXIST)
    try Data("changed".utf8).write(to: root.appendingPathComponent("file"))
    #expect(try directory.read("out") == bytes)
  }
}
