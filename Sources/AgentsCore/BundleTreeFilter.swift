import Foundation

/// Scoped to a single bundle. Git's porcelain paths are relative to the worktree.
package struct BundleTreeFilter {
  private var ignored: Set<String> = []
  package private(set) var cleanTree: String?

  package init() {}
  package init(at directory: URL, searchAncestors: Bool = true) throws {
    let source = directory.resolvingSymlinksInPath()
    var root = source
    while root.path != "/"
      && !FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path)
    {
      guard searchAncestors else { return }
      root.deleteLastPathComponent()
    }
    guard root.path != "/" else { return }
    let path = source.path == root.path ? "." : PathSafety.relativePath(source.path, to: root.path)
    let options = ["--literal-pathspecs", "--no-optional-locks", "-c", "core.fsmonitor=false"]
    let tree = try ProcessRunner.isolatedGit(
      options + ["rev-parse", "--verify", "HEAD:" + (path == "." ? "" : path)], in: root)
    let status = try ProcessRunner.isolatedGit(
      options + [
        "status", "--porcelain", "-z", "--untracked-files=all", "--ignored=matching",
        "--no-renames", "--", path,
      ],
      in: root)
    if status.exitCode != 0 && tree.exitCode != 0 { return }
    guard status.exitCode == 0, status.validUTF8 else {
      throw CoreError.invalidState("Cannot inspect Git bundle at " + path)
    }
    var clean = true
    let prefix = path == "." ? "" : path + "/"
    for row in status.stdout.split(separator: "\0") {
      let name = String(row.dropFirst(3))
      guard name.hasPrefix(prefix) else {
        clean = false
        continue
      }
      let relative = String(name.dropFirst(prefix.count)).trimmingCharacters(
        in: CharacterSet(charactersIn: "/"))
      if row.hasPrefix("!! ") {
        ignored.insert(relative)
      } else if !Self.metadata((relative as NSString).lastPathComponent) {
        clean = false
      }
    }
    if clean && tree.exitCode == 0 { cleanTree = tree.stdout.trimmingCharacters(in: .newlines) }
  }

  package static func metadata(_ name: String) -> Bool {
    name.hasPrefix("._")
      || [".git", ".ds_store", "thumbs.db", "desktop.ini"].contains(name.lowercased())
  }

  package func excludes(_ name: String, prefix: String) -> Bool {
    Self.metadata(name) || ignored.contains(prefix + name)
  }
}
