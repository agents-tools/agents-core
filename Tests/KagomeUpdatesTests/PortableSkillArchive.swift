import Foundation
import KagomeCore

@testable import KagomeUpdates

enum PortableSkillArchive {
  static let skillBytes = Data(
    "---\nname: demo\ndescription: fixture\n---\n\nold\n".utf8)

  static func bytes(_ package: BundlePackage) throws -> Data {
    let skill = skillBytes
    let binary = Data([0, 38, 128, 255])
    let skillID = BundleArchive.digest(skill)
    let binaryID = BundleArchive.digest(binary)
    let item = BundleItem(
      kind: .skills, name: "demo",
      sources: [.init(kind: .local, identity: nil, revision: "live", version: nil)],
      entries: [
        .init(path: ".", kind: .directory, executable: false),
        .init(path: "payload", kind: .directory, executable: false),
        .init(
          path: "payload/SKILL.md", kind: .file, object: skillID, executable: false,
          byteCount: skill.count),
        .init(
          path: "payload/blob.bin", kind: .file, object: binaryID, executable: false,
          byteCount: binary.count),
        .init(path: "payload/blob-link", kind: .symlink, link: "blob.bin", executable: false),
      ],
      discovery: "payload", configuration: nil, mcpRegistry: nil)
    return try ResolvedLedgerCodec.bytes(
      BundleArchive(
        package: package, components: [item], objects: [skillID: skill, binaryID: binary]))
  }
}
