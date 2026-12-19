import CryptoKit

// `createHash("sha256").update(x).digest("hex")`. A JS string is hashed as its UTF-8 bytes (Node's default).

/// sha256 hex of a string's UTF-8 bytes.
public func sha256Hex(_ s: String) -> String { sha256Hex(bytes: Array(s.utf8)) }

/// sha256 hex of raw bytes.
public func sha256Hex(bytes: some Sequence<UInt8>) -> String {
  var h = SHA256()
  h.update(data: Array(bytes))
  return h.finalize().map { b in
    let s = String(b, radix: 16)
    return b < 16 ? "0" + s : s
  }.joined()
}
