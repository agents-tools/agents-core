import Foundation

/// Filters Git's ustar/PAX stream in bounded chunks before handing it to tar.
enum GitTarSelection {
  private struct Attributes {
    var path: Data?
    var size: Int?
  }

  static func copy(
    from input: FileHandle, to destination: URL, keeping paths: Set<Data>
  ) throws -> Set<Data> {
    try Data().write(to: destination)
    let output = try FileHandle(forWritingTo: destination)
    defer { try? output.close() }
    var kept = Set<Data>()
    var extended = Data()
    var global = Attributes()
    var local = Attributes()
    let bufferSize = 65_536
    var incoming = Data()
    var offset = 0
    var outgoing = Data()
    func invalid() -> CoreError { .invalidSource("invalid Git tar stream") }
    func read(_ size: Int) throws -> Data {
      while incoming.count - offset < size {
        guard let chunk = try input.read(upToCount: bufferSize), !chunk.isEmpty else {
          throw invalid()
        }
        if offset > 0 {
          incoming.removeSubrange(0..<offset)
          offset = 0
        }
        incoming.append(chunk)
      }
      let end = offset + size
      let result = Data(incoming[offset..<end])
      offset = end
      if offset == incoming.count {
        incoming.removeAll(keepingCapacity: true)
        offset = 0
      }
      return result
    }
    func write(_ bytes: Data) throws {
      if outgoing.count + bytes.count >= bufferSize {
        try output.write(contentsOf: outgoing)
        outgoing.removeAll(keepingCapacity: true)
        if bytes.count >= bufferSize {
          try output.write(contentsOf: bytes)
          return
        }
      }
      outgoing.append(bytes)
    }
    func octal(_ bytes: Data) -> Int? {
      let number = bytes.drop(while: { $0 == 32 || $0 == 0 }).prefix(while: { $0 != 32 && $0 != 0 })
      return number.isEmpty ? 0 : Int(String(decoding: number, as: UTF8.self), radix: 8)
    }
    func padding(for size: Int?) throws -> Int {
      guard let size, size >= 0, size <= Int.max - 511 else { throw invalid() }
      return (size + 511) / 512 * 512
    }
    func apply(_ bytes: Data.SubSequence, to attributes: inout Attributes) throws {
      var bytes = bytes
      while !bytes.isEmpty {
        guard let space = bytes.firstIndex(of: 32),
          let count = Int(String(decoding: bytes[..<space], as: UTF8.self)),
          count > space - bytes.startIndex + 1, count <= bytes.count
        else { throw invalid() }
        let record = bytes.prefix(count).dropFirst(space - bytes.startIndex + 1)
        guard record.last == 10 else { throw invalid() }
        if record.starts(with: "path=".utf8) {
          let path = Data(record.dropFirst(5).dropLast())
          attributes.path = path.isEmpty ? nil : path
        } else if record.starts(with: "size=".utf8) {
          let size = record.dropFirst(5).dropLast()
          if size.isEmpty {
            attributes.size = nil
          } else {
            guard size.allSatisfy({ (48...57).contains($0) }),
              let value = Int(String(decoding: size, as: UTF8.self))
            else { throw invalid() }
            attributes.size = value
          }
        }
        bytes = bytes.dropFirst(count)
      }
    }
    while true {
      try Task.checkCancellation()
      let header = try read(512)
      if header.allSatisfy({ $0 == 0 }) {
        guard extended.isEmpty else { throw invalid() }
        try write(Data(count: 1024))
        try output.write(contentsOf: outgoing)
        return kept
      }
      let type = header[156]
      if type == 120 || type == 103 {
        guard let size = octal(header[124..<136]) else { throw invalid() }
        let padded = try padding(for: size)
        guard padded <= 1024 * 1024, extended.isEmpty else { throw invalid() }
        let data = try read(padded)
        let attributes = data.prefix(size)
        if type == 103 {
          try apply(attributes, to: &global)
          try write(header)
          try write(data)
        } else {
          extended = header + data
          local = global
          try apply(attributes, to: &local)
        }
        continue
      }
      guard [0, 48, 50, 53].contains(type) else { throw invalid() }
      let attributes = extended.isEmpty ? global : local
      let name = header.prefix(100).prefix(while: { $0 != 0 })
      let prefix = header[345..<500].prefix(while: { $0 != 0 })
      var path = attributes.path ?? (prefix.isEmpty ? Data(name) : Data(prefix) + Data([47]) + name)
      while path.last == 47 { path.removeLast() }
      let include = paths.contains(path)
      if include {
        guard kept.insert(path).inserted else { throw invalid() }
        try write(extended)
        try write(header)
      }
      extended = Data()
      var remaining = try padding(for: attributes.size ?? octal(header[124..<136]))
      while remaining > 0 {
        let count = min(remaining, bufferSize)
        let data = try read(count)
        if include { try write(data) }
        remaining -= count
      }
    }
  }
}
