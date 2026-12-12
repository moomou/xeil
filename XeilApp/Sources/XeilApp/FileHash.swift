import CryptoKit
import Foundation

/// Streaming SHA-256 of a file's bytes without copying chunks or loading
/// large PDFs into memory.
enum XeilFileHash {
    static func sha256(at url: URL) -> String? {
        guard let stream = InputStream(url: url) else { return nil }
        stream.open()
        defer { stream.close() }

        var hasher = SHA256()
        let bufSize = 1 << 20    // 1 MiB
        var buf = [UInt8](repeating: 0, count: bufSize)
        while stream.hasBytesAvailable {
            let n = buf.withUnsafeMutableBufferPointer {
                stream.read($0.baseAddress!, maxLength: bufSize)
            }
            if n < 0 { return nil }
            if n == 0 { break }
            buf.withUnsafeBytes { raw in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: raw.prefix(n)))
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
