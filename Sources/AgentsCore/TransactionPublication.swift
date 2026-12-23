import Foundation

/// Construction, sealing and publication of a commit's operations.
extension TransactionSession {
  func createContainers() throws {
    for index in journal.containers.indices {
      let parent = parents[journal.containers[index].entry]
      let needsPrivate = journal.entries.contains { $0.container == index && $0.security.isPrivate }
      let created =
        try needsPrivate
        ? parent.createPrivateDirectory(journal.containerName(index))
        : parent.makeDirectory(journal.containerName(index))
      if needsPrivate { journal.containers[index].access = try created.accessEvidence() }
      let identity = try created.objectIdentity
      try emit(.containerCreated(index))
      guard try parent.info(journal.containerName(index)).map(FileObjectIdentity.init) == identity
      else {
        throw conflict(
          journal.containers[index].entry,
          "private container changed before its identity was durable")
      }
      journal.containers[index].identity = identity
    }
    // No object enters any container until all newly created identities are durable.
    try persist(.containers)
    try emit(.containersIdentified)
  }

  func checkCapabilities() throws {
    for index in journal.containers.indices {
      let container = try self.container(index)
      let device = try container.device
      guard !capableDevices.contains(device) else { continue }
      let names = TransactionSlot.probes
      try container.requireAtomicRenames(
        first: names.first, second: names.second, moved: names.moved
      ) { try emit(.probe(index, $0)) }
      capableDevices.insert(device)
    }
  }

  func stage(
    _ index: Int, source: FileTransaction.Source?, expectation: FileTransaction.Expectation,
    privateData: (() throws -> PrivateMaterializationResult)? = nil,
    privateTree: PrivateTree? = nil,
    previousReceipt: MaterializationReceipts.Record? = nil
  ) throws {
    let entry = journal.entries[index]
    let parent = parents[index]
    let container = try self.container(entry.container)
    if let preimage = entry.preimage {
      try parent.synchronize(entry.name, as: preimage, streaming: entry.streamingPreimage)
    }
    try emit(.stage(index, .preimageSynced))
    let staging = TransactionSlot.staging(for: entry)
    var staged: FileSnapshot?
    var workIdentity: FileObjectIdentity?
    if source != nil || entry.security.replacement == .privateMaterialization {
      let sealed = try construct(
        source, expectation: expectation, named: staging.name(index), index: index,
        container: container, parent: parent, privateData: privateData, privateTree: privateTree,
        previousReceipt: previousReceipt, workIdentity: &workIdentity)
      try emit(.stage(index, .constructed))
      let capture = try FileSnapshot.capture(staging.name(index), from: container)
      try verify(source, sealed, capture: capture)
      guard let snapshot = capture.snapshot else {
        throw conflict(index, "missing constructed object")
      }
      staged = snapshot
      stagedSizes[index] = capture.size
      if entry.security.replacement == .privateMaterialization {
        journal.entries[index].security.stagedAccess = try container.requirePrivateAccess(
          staging.name(index))
        journal.entries[index].security.stagedTreeAccess = try TreeMemberAccess.capture(
          staging.name(index), in: container, snapshot: snapshot, requirePrivate: true)
      }
    } else {
      try emit(.stage(index, .constructed))
    }
    if let workIdentity {
      try container.remove(TransactionSlot.work.name(index), identity: workIdentity)
    }
    for slot in TransactionSlot.objectSlots where entry.action == .delete || slot != staging {
      guard try container.info(slot.name(index)) == nil else {
        throw CoreError.invalidState("unexpected private recovery slot before sealing")
      }
    }
    try container.sync()
    journal.entries[index].staged = staged
    try advance(index, to: .ready)
  }

  /// Returns the expectation the sealed staging must meet.
  private func construct(
    _ source: FileTransaction.Source?, expectation: FileTransaction.Expectation,
    named name: String, index: Int, container: DirectoryHandle, parent: DirectoryHandle,
    privateData: (() throws -> PrivateMaterializationResult)?, privateTree: PrivateTree?,
    previousReceipt: MaterializationReceipts.Record?, workIdentity: inout FileObjectIdentity?
  ) throws -> FileTransaction.Expectation {
    let entry = journal.entries[index]
    var expectation = expectation
    if entry.security.replacement == .privateMaterialization {
      if let privateTree {
        var bytes = privateTreeBytes
        defer { privateTreeBytes = bytes }
        try privateTree.construct(
          named: name, in: container, bytes: &bytes,
          admit: { snapshot, access, members in
            // Payload writes change fixed-width digests, not the sealed evidence's shape.
            var candidate = self.journal
            candidate.entries[index].staged = snapshot
            candidate.entries[index].security.stagedAccess = access
            candidate.entries[index].security.stagedTreeAccess = members
            candidate.entries[index].progress = .ready
            try LedgerAdmission.check(StateStore.encode(candidate), limits: .standard)
          },
          validate: { try self.requirePreimage(index) })
        expectation.kind = S_IFDIR
        expectation.mode = 0o700
        return expectation
      }
      guard let privateData else {
        throw conflict(index, "missing private materialization producer")
      }
      let file = try container.createPrivateFile(name)
      try emit(.stage(index, .writeCreated))
      try requirePreimage(index)
      _ = try container.requirePrivateAccess(name, matching: file.evidence)
      // The callback is never given a path or unverified descriptor.
      let result = try privateData()
      let route = NativeTargetRoute.targetRoute(entry.path)
      let arrays = try PrivateNativeArrayRecord.applying(
        result, previous: previousReceipt, admitted: route != nil && route?.isContainer == false,
        hasPreimage: entry.preimage != nil)
      try sealNativeArrays(arrays, for: index)
      let data = result.bytes
      try requireParent(index)
      let hash = "sha256:" + FileHash.sha256Hex(data: data)
      if let expected = expectation.hash, expected != hash {
        throw CoreError.invalidState("staged content digest mismatch")
      }
      try file.write(data)
      expectation.hash = expectation.hash ?? hash
      expectation.kind = S_IFREG
      expectation.mode = file.evidence.mode
      return expectation
    }
    guard let source else { throw conflict(index, "missing ordinary construction input") }
    switch source {
    case .data(let data):
      let original = entry.preimage?.isRegular == true ? entry.preimage : nil
      expectation.mode = original?.mode ?? 0o600
      try container.write(
        name, data: data, preservingMetadataOf: original == nil ? nil : entry.name,
        originalParent: parent, syncParent: false,
        afterCreate: { try emit(.stage(index, .writeCreated)) })
    case .link(let url):
      let destination = expectation.linkDestination ?? url.path
      expectation.linkDestination = destination
      try container.link(name, destination: destination, syncParent: false)
    case .copy(let url):
      try copy(url, named: name, index: index, container: container, expectation: &expectation)
    case .prepared(let produce):
      let work = TransactionSlot.work.name(index)
      let directory = try container.makeDirectory(work, syncParent: false)
      workIdentity = try directory.objectIdentity
      try emit(.stage(index, .workCreated))
      let root = container.url.appendingPathComponent(work)
      let url = try produce(root)
      guard PathSafety.isContained(url.resolvingSymlinksInPath(), in: root) else {
        throw CoreError.unsafePath("prepared content escapes transaction staging")
      }
      let produced = try FileTransaction.copyExpectation(
        url, hash: expectation.hash, flags: expectation.executableFlags)
      guard expectation.kind == nil || expectation.kind == produced.kind else {
        throw CoreError.invalidState("prepared content type contradicts registered target")
      }
      expectation = produced
      try emit(.stage(index, .workPrepared))
      try copy(url, named: name, index: index, container: container, expectation: &expectation)
    }
    return expectation
  }

  private func copy(
    _ source: URL, named name: String, index: Int, container: DirectoryHandle,
    expectation: inout FileTransaction.Expectation
  ) throws {
    let isAntigravityBundle =
      NativeTargetRoute.targetRoute(journal.entries[index].path)?.isAntigravityLocalPlugin == true
    if !isAntigravityBundle { try PathSafety.validateCopyLinks(source) }
    let origin = source.resolvingSymlinksInPath()
    if isAntigravityBundle {
      guard let sourcePath = PathSafety.realPath(origin.path),
        let containerPath = PathSafety.realPath(container.url.path),
        !PathSafety.isContained(containerPath, in: sourcePath)
      else {
        throw CoreError.unsafePath(
          "The external Antigravity bundle overlaps its staging directory.")
      }
    }
    try container.copy(
      name, from: DirectoryHandle(at: origin.deletingLastPathComponent()),
      named: origin.lastPathComponent, syncParent: false, readOnlyFiles: isAntigravityBundle
    ) { try emit(.copy(index, $0)) }
    if isAntigravityBundle {
      let digest = try HostPluginBundleTree.installedDigest(
        at: container.url.appendingPathComponent(name))
      if let expected = expectation.bundleDigest, digest != expected {
        throw CoreError.invalidState("Staged plugin differs from its filtered bundle.")
      }
      expectation.mode = 0o755
    }
  }

  private func verify(
    _ source: FileTransaction.Source?, _ expectation: FileTransaction.Expectation,
    capture: FileSnapshot.Capture
  ) throws {
    let snapshot = capture.snapshot
    if let digest = expectation.objectDigest, snapshot?.digest != digest {
      throw CoreError.invalidState("staged subtree content or executable intent mismatch")
    }
    if let kind = expectation.kind, snapshot?.identity.kind != kind {
      throw CoreError.invalidState("staged content type mismatch")
    }
    if case .data? = source, snapshot?.isRegular != true {
      throw CoreError.invalidState("staged content type mismatch")
    }
    if let mode = expectation.mode, snapshot?.mode != mode {
      throw CoreError.invalidState("staged content permissions mismatch")
    }
    var linked: URL?
    switch source {
    case .data(let data)?:
      guard snapshot?.digest == FileHash.sha256Hex(data: data) else {
        throw CoreError.invalidState("staged content bytes mismatch")
      }
    case .link(let url)?:
      guard snapshot?.isSymbolicLink == true, let destination = expectation.linkDestination,
        snapshot?.digest == FileHash.sha256Hex(data: Data(destination.utf8))
      else { throw CoreError.invalidState("staged symbolic link destination mismatch") }
      linked = url
    case .copy?, .prepared?, nil: break
    }
    if let expected = expectation.hash {
      let actual = try linked.map { try FileHash.folderHash($0) } ?? capture.contentHash
      guard "sha256:" + actual == expected else {
        throw CoreError.invalidState("staged content digest mismatch")
      }
    }
    if let flags = expectation.executableFlags {
      let actual = try linked.map { try FileHash.executableFlags($0) } ?? capture.executableFlags
      guard actual == flags else {
        throw CoreError.invalidState("staged content executable mode mismatch")
      }
    }
  }

  func validatePreimages() throws {
    for index in journal.entries.indices { try requirePreimage(index) }
  }

  func publish(_ index: Int) throws {
    guard journal.footprint.isEmpty || journal.reservationsReady else {
      throw CoreError.invalidState("shared reservations are not ready")
    }
    let entry = journal.entries[index]
    let parent = parents[index]
    let container = try self.container(entry.container)
    let layout = try distribution(index)
    guard layout.kind == .prepared else {
      throw conflict(index, "operation is not prepared")
    }
    // A stale preparation cancels from ready; rechecking after the intent narrows the race.
    try requirePreimage(index)
    if entry.progress == .skipped { return }
    try advance(index, to: .publishing)
    try requirePreimage(index)
    try emit(.publication(index, .validated))
    try requirePreimage(index)
    try grantDirectoryPermissions(index, layout: layout, purpose: .publicationGrant)
    if entry.action == .install {
      let exchange = entry.preimage != nil
      try container.move(
        TransactionSlot.staging(for: entry).name(index), to: parent, named: entry.name,
        mode: exchange ? .exchange : .exclusive
      ) {
        try emit(.publication(index, exchange ? .exchanged : .created))
      }
    } else if entry.preimage != nil {
      try parent.move(
        entry.name, to: container, named: TransactionSlot.deleted.name(index), mode: .exclusive
      ) {
        try emit(.publication(index, .deleted))
      }
    }
    try emit(.publication(index, .synced))
    try restoreDirectoryPermissions(index, purpose: .publicationRestore)
    guard try distribution(index).kind == .installed else {
      throw conflict(index, "publication did not retain its preimage")
    }
    try advance(index, to: .applied)
  }

  func requirePreimage(_ index: Int) throws {
    try requireParent(index)
    let entry = journal.entries[index]
    if let preimage = entry.preimage {
      try entry.security.validateObject(preimage, named: entry.name, in: parents[index])
    }
    guard
      try FileSnapshot.read(entry.name, from: parents[index], streaming: entry.streamingPreimage)
        == entry.preimage
    else {
      throw conflict(index, "preparation is stale; prepare again")
    }
  }

  func materializationReceipts(previous: MaterializationReceipts, targetRoot: String? = nil) throws
    -> MaterializationReceipts
  {

    var records = previous
    for (index, entry) in journal.entries.enumerated()
    where entry.path != "state/" + MaterializationReceipts.fileName
      && NativeTargetRoute.metadataRoute(entry.path) == nil
    {
      let resource = entry.coordination.flatMap { index in
        resources.first { $0.identity == journal.footprint[index] }
      }
      guard resource?.route.root == targetRoot else { continue }
      let recordPath = resource.map { $0.route.root + "/" + entry.name } ?? entry.path
      if entry.security.replacement == .privateMaterialization,
        entry.security.archiveOutput != true
      {
        guard let snapshot = entry.staged, let access = entry.security.stagedAccess,
          let root = entry.path.split(separator: "/").first,
          let identity = journal.roots[String(root)]
        else { throw CoreError.invalidState("materialization is missing sealed receipt evidence") }
        if targetRoot != nil, resource == nil {
          throw CoreError.invalidState("receipt resource is outside the transaction footprint")
        }
        records.targets[recordPath] = .init(
          generation: journal.id,
          rootIdentity: resource?.identity.orderingKey ?? identity,
          digest: snapshot.digest, access: access, treeAccess: entry.security.stagedTreeAccess,
          nativeArrays: privateNativeArrays[index])
        if privateNativeArrays[index] != nil { records.version = 2 }
      } else {
        records.targets.removeValue(forKey: recordPath)
      }
    }
    return records
  }

}
