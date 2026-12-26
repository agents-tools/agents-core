import CPlatform
import Foundation
import Testing

#if os(macOS)
  import CryptoKit
#endif

struct CPlatformSHA256Tests {
  private func digest(_ bytes: [UInt8], chunkSize: Int) -> [UInt8] {
    var context = platform_sha256()
    platform_sha256_init(&context)
    platform_sha256_update(&context, nil, 0)
    bytes.withUnsafeBytes { input in
      for offset in stride(from: 0, to: input.count, by: chunkSize) {
        platform_sha256_update(
          &context, input.baseAddress?.advanced(by: offset), min(chunkSize, input.count - offset))
      }
    }
    var result = [UInt8](repeating: 0, count: 32)
    platform_sha256_final(&context, &result)
    return result
  }

  @Test func knownAnswers() {
    let vectors = [
      ("", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
      ("abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
      (
        "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
        "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
      ),
      (
        String(repeating: "a", count: 64),
        "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb"
      ),
      (
        String(repeating: "a", count: 1_000_000),
        "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
      ),
    ]
    for (input, expected) in vectors {
      let bytes = Array(input.utf8)
      let hash = digest(bytes, chunkSize: 997)
      #expect(hash.map { String(format: "%02x", $0) }.joined() == expected)
      #if os(macOS)
        #expect(hash == Array(SHA256.hash(data: Data(bytes))))
      #endif
    }
  }

  @Test(arguments: [0, 1, 55, 56, 57, 63, 64, 65, 119, 120, 127, 128, 129, 4097])
  func streaming(_ length: Int) {
    let bytes = (0..<length).map { UInt8(truncatingIfNeeded: $0) }
    let whole = digest(bytes, chunkSize: max(1, length))
    #if os(macOS)
      #expect(whole == Array(SHA256.hash(data: Data(bytes))))
    #endif
    for size in [1, 3, 17, 61, 65, 127] {
      #expect(digest(bytes, chunkSize: size) == whole)
    }
  }
}
