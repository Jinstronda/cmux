import Foundation

/// Converts JSON-with-comments (JSONC) data into strict JSON.
///
/// The cmux config file uses JSONC so users can leave `// inline` and
/// `/* block */` comments and trailing commas — both rejected by
/// `JSONSerialization`. `JSONCSanitizer` strips those before parsing.
///
/// The sanitizer is a value type held by ``JSONConfigStore``. Inject a custom
/// instance for tests that want stricter or looser behavior; the default
/// initializer is enough for normal use.
public struct JSONCSanitizer: Sendable {
    /// Creates a sanitizer with the default behavior: strip `//` and
    /// `/* */` comments, strip trailing commas before `}` or `]`, accept UTF-8
    /// (with optional BOM), UTF-16 and UTF-32 input.
    public init() {}

    /// Decodes JSONC bytes without changing their source text.
    ///
    /// Mutation code uses this after syntax validation so it can edit the
    /// original authoring text instead of reserializing the parsed object.
    func sourceText(from data: Data) throws -> String {
        try decode(data: data)
    }

    /// Re-encodes an edited document with the original byte order and BOM.
    func encodedSource(_ source: String, preserving original: Data?) throws -> Data {
        let original = original ?? Data()
        let encoding = detectedEncoding(for: original) ?? .utf8
        let markers: [[UInt8]] = [
            [0x00, 0x00, 0xFE, 0xFF], [0xFF, 0xFE, 0x00, 0x00],
            [0xFE, 0xFF], [0xFF, 0xFE], [0xEF, 0xBB, 0xBF],
        ]
        let marker = markers.first { original.starts(with: $0) } ?? []
        // Foundation may consume the decoded BOM depending on the encoding.
        // Preserve exactly the marker read from disk, without introducing one.
        let content = source.hasPrefix("\u{feff}") ? String(source.dropFirst()) : source
        guard let payload = content.data(using: encoding) else {
            throw Failure.invalidTextEncoding
        }
        return Data(marker) + payload
    }

    /// Strips JSONC extensions from ``data`` and returns strict JSON bytes.
    ///
    /// - Parameter data: JSONC-encoded payload.
    /// - Returns: A `Data` payload that `JSONSerialization` parses cleanly.
    /// - Throws: ``Failure/invalidTextEncoding`` if the byte sequence is not
    ///   one of the recognized encodings; ``Failure/unterminatedBlockComment``
    ///   if a `/*` block comment never closes.
    public func sanitize(_ data: Data) throws -> Data {
        let encoding = detectedEncoding(for: data)
        let utf8Data: Data
        if let encoding, encoding != .utf8 {
            guard let decoded = String(data: data, encoding: encoding) else {
                throw Failure.invalidTextEncoding
            }
            let withoutBOM = decoded.hasPrefix("\u{feff}") ? String(decoded.dropFirst()) : decoded
            utf8Data = Data(withoutBOM.utf8)
        } else {
            guard String(data: data, encoding: .utf8) != nil else {
                throw Failure.invalidTextEncoding
            }
            if data.starts(with: [0xEF, 0xBB, 0xBF]) {
                utf8Data = data.dropFirst(3)
            } else {
                utf8Data = data
            }
        }
        return try sanitizeUTF8Bytes(utf8Data)
    }

    /// Errors produced by ``sanitize(_:)``.
    public enum Failure: Error, Sendable {
        /// The byte sequence is not a recognized text encoding.
        case invalidTextEncoding
        /// A `/*` block comment was opened but never closed.
        case unterminatedBlockComment
    }

    private func decode(data: Data) throws -> String {
        if let encoding = detectedEncoding(for: data), let string = String(data: data, encoding: encoding) {
            return string
        }
        if let string = String(data: data, encoding: .utf8) { return string }
        throw Failure.invalidTextEncoding
    }

    private func detectedEncoding(for data: Data) -> String.Encoding? {
        let bytes = Array(data.prefix(4))
        if bytes.starts(with: [0x00, 0x00, 0xFE, 0xFF]) { return .utf32BigEndian }
        if bytes.starts(with: [0xFF, 0xFE, 0x00, 0x00]) { return .utf32LittleEndian }
        if bytes.starts(with: [0xFE, 0xFF]) { return .utf16BigEndian }
        if bytes.starts(with: [0xFF, 0xFE]) { return .utf16LittleEndian }
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { return .utf8 }
        return nil
    }

    /// Single-pass UTF-8 byte scanner that strips `//` and `/* */` comments
    /// and trailing commas before `}` or `]` without Swift grapheme breaking.
    ///
    /// In UTF-8 no multibyte lead or continuation byte can equal any ASCII
    /// JSON punctuation byte, so scanning raw bytes produces byte-for-byte
    /// identical output to scalar/character stripping while running orders of
    /// magnitude faster on large `cmux.json` files.
    private func sanitizeUTF8Bytes(_ data: Data) throws -> Data {
        try data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            let count = bytes.count
            var output: [UInt8] = []
            output.reserveCapacity(count)

            var index = 0
            var inString = false
            var isEscaped = false
            var pendingCommaIndex: Int?

            while index < count {
                let byte = bytes[index]
                if inString {
                    output.append(byte)
                    if isEscaped {
                        isEscaped = false
                    } else if byte == 0x5C { // '\'
                        isEscaped = true
                    } else if byte == 0x22 { // '"'
                        inString = false
                    }
                    index += 1
                    continue
                }

                if byte == 0x22 { // '"'
                    pendingCommaIndex = nil
                    inString = true
                    output.append(byte)
                    index += 1
                    continue
                }

                if byte == 0x2F, index + 1 < count { // '/'
                    let next = bytes[index + 1]
                    if next == 0x2F { // '//'
                        index += 2
                        while index < count, bytes[index] != 0x0A, bytes[index] != 0x0D {
                            index += 1
                        }
                        continue
                    }
                    if next == 0x2A { // '/*'
                        index += 2
                        var didClose = false
                        while index < count {
                            if bytes[index] == 0x2A, index + 1 < count, bytes[index + 1] == 0x2F {
                                index += 2
                                didClose = true
                                break
                            }
                            index += 1
                        }
                        guard didClose else { throw Failure.unterminatedBlockComment }
                        continue
                    }
                }

                if byte == 0x2C { // ','
                    pendingCommaIndex = output.count
                    output.append(byte)
                    index += 1
                    continue
                }

                if byte == 0x7D || byte == 0x5D { // '}' or ']'
                    if let commaIndex = pendingCommaIndex {
                        output.remove(at: commaIndex)
                        pendingCommaIndex = nil
                    }
                    output.append(byte)
                    index += 1
                    continue
                }

                if pendingCommaIndex != nil {
                    if Self.isASCIIWhitespace(byte) {
                        output.append(byte)
                        index += 1
                        continue
                    }
                    if byte >= 0x80 {
                        let (scalarLength, isWhitespace) = Self.classifyUTF8ScalarWhitespace(
                            in: bytes,
                            at: index
                        )
                        if !isWhitespace {
                            pendingCommaIndex = nil
                        }
                        let end = min(index + scalarLength, count)
                        while index < end {
                            output.append(bytes[index])
                            index += 1
                        }
                        continue
                    }
                    pendingCommaIndex = nil
                }

                output.append(byte)
                index += 1
            }

            return Data(output)
        }
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0B || byte == 0x0C
    }

    private static func classifyUTF8ScalarWhitespace(
        in bytes: UnsafeBufferPointer<UInt8>,
        at index: Int
    ) -> (length: Int, isWhitespace: Bool) {
        let lead = bytes[index]
        let length: Int
        if lead < 0xE0 {
            length = 2
        } else if lead < 0xF0 {
            length = 3
        } else {
            length = 4
        }
        guard index + length <= bytes.count else {
            return (1, false)
        }
        let slice = UnsafeBufferPointer(rebasing: bytes[index..<(index + length)])
        guard let decoded = String(bytes: slice, encoding: .utf8),
              let first = decoded.first else {
            return (length, false)
        }
        return (length, first.isWhitespace)
    }
}
