import Foundation

// Only the root store setting is consumed. Other values are scanned structurally,
// so quoted text and nested collections cannot introduce keys or table headers.
struct CodexConfig {
  private static let setting: Substring = "cli_auth_credentials_store"
  private var input: Substring

  init(_ text: String) {
    input = text[...]
  }

  mutating func store() throws -> CodexAuthAdapter.Store {
    var result: CodexAuthAdapter.Store?
    while !input.isEmpty {
      skipSpace()
      if input.first == "#" { skipComment() }
      guard let first = input.first else { break }
      if Self.lineBreak(first) {
        input.removeFirst()
        continue
      }
      if first == "[" {
        input.removeFirst()
        let array = take("[")
        let path = try key()
        guard path.first != Self.setting, take("]"), !array || take("]") else {
          throw AppCredentialError.ambiguous
        }
        try endOfLine()
        // Once a table is opened, subsequent assignments cannot be at the root.
        break
      }
      let path = try key()
      guard take("=") else { throw AppCredentialError.ambiguous }
      skipSpace()
      if path.first == Self.setting {
        guard path.count == 1, result == nil, let quote = input.first,
          quote == "'" || quote == "\"",
          let mode = CodexAuthAdapter.Store(rawValue: String(try quoted(quote, multiline: false)))
        else { throw AppCredentialError.ambiguous }
        result = mode
      } else {
        try skipValue()
      }
      try endOfLine()
    }
    return result ?? .file
  }

  private mutating func key() throws -> [Substring] {
    var parts: [Substring] = []
    repeat {
      skipSpace()
      guard let first = input.first else { throw AppCredentialError.ambiguous }
      if first == "'" || first == "\"" {
        let part = try quoted(first, multiline: false)
        guard first != "\"" || !part.contains("\\") else { throw AppCredentialError.ambiguous }
        parts.append(part)
      } else {
        let part = input.prefix {
          $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
        }
        guard !part.isEmpty else { throw AppCredentialError.ambiguous }
        input = input[part.endIndex...]
        parts.append(part)
      }
      skipSpace()
    } while take(".")
    return parts
  }

  private mutating func skipValue() throws {
    var closers: [Character] = []
    let start = input.startIndex
    while let ch = input.first {
      if closers.isEmpty && (Self.lineBreak(ch) || ch == "#") { break }
      switch ch {
      case "'", "\"": _ = try quoted(ch, multiline: true)
      case "#": skipComment()
      case "=" where closers.last != "}": throw AppCredentialError.ambiguous
      case "[", "{":
        closers.append(ch == "[" ? "]" : "}")
        input.removeFirst()
      case "]", "}":
        guard closers.popLast() == ch else { throw AppCredentialError.ambiguous }
        input.removeFirst()
      default: input.removeFirst()
      }
    }
    guard input.startIndex != start, closers.isEmpty else { throw AppCredentialError.ambiguous }
  }

  private mutating func quoted(_ quote: Character, multiline: Bool) throws -> Substring {
    let triple = multiline && input.starts(with: [quote, quote, quote])
    let width = triple ? 3 : 1
    input.removeFirst(width)
    let content = input
    while let ch = input.first {
      if !triple && ch.isNewline { throw AppCredentialError.ambiguous }
      if ch == quote {
        let count = triple ? input.prefix(while: { $0 == quote }).count : 1
        guard count <= 5 else { throw AppCredentialError.ambiguous }
        input.removeFirst(count)
        if count >= width {
          return content[..<content.index(input.startIndex, offsetBy: -width)]
        }
      } else {
        input.removeFirst()
        if quote == "\"" && ch == "\\" {
          guard let next = input.first, triple || !next.isNewline else {
            throw AppCredentialError.ambiguous
          }
          input.removeFirst()
        }
      }
    }
    throw AppCredentialError.ambiguous
  }

  private mutating func endOfLine() throws {
    skipSpace()
    if input.first == "#" { skipComment() }
    guard input.first.map(Self.lineBreak) ?? true else { throw AppCredentialError.ambiguous }
  }

  private mutating func take(_ token: Character) -> Bool {
    guard input.first == token else { return false }
    input.removeFirst()
    return true
  }

  private mutating func skipSpace() {
    input = input.drop(while: { $0 == " " || $0 == "\t" })
  }

  private static func lineBreak(_ value: Character) -> Bool {
    value == "\n" || value == "\r\n"
  }

  private mutating func skipComment() {
    input = input.drop(while: { !Self.lineBreak($0) })
  }
}
