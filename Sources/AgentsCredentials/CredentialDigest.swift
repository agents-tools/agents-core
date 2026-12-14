import CPlatform
import Foundation

#if os(macOS)
  import CryptoKit
#endif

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
