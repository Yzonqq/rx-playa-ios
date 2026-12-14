import Foundation

/// Fallback for Vorbis comments and embedded pictures not exposed as common
/// AVMetadataItems. See RFC 9639, sections 8.6 and 8.8.
struct FLACTags {
    private(set) var fields: [String: String] = [:]
    private(set) var cover: Data?

    init(file url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard try handle.read(upToCount: 4) == Data("fLaC".utf8) else { return }
        var front = false
        while true {
            try Task.checkCancellation()
            guard let header = try handle.read(upToCount: 4), header.count == 4 else { break }
            let flags = header[0]
            let type = flags & 0x7f
            let length = header.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
            guard type != 127, type != 0 || length == 34 else { break }
            let readComment = type == 4 && length <= 1_048_576
            let readPicture = type == 6 && !front && length <= 12 * 1_048_576
            if (readComment || readPicture) && length > 0 {
                guard let block = try handle.read(upToCount: length), block.count == length else { break }
                if readComment {
                    fields = Self.comments(block)
                } else if let picture = Self.picture(block), picture.front || cover == nil {
                    cover = picture.bytes
                    front = picture.front
                }
            } else {
                let position = try handle.offset()
                try handle.seek(toOffset: position + UInt64(length))
            }
            if flags & 0x80 != 0 { break }
        }
    }

    private struct Cursor {
        var data: Data
        var position = 0

        mutating func take(_ size: Int) -> Data? {
            guard size >= 0, size <= data.count - position else { return nil }
            defer { position += size }
            return data.subdata(in: position..<(position + size))
        }

        mutating func integer(little: Bool = false) -> Int? {
            guard let bytes = take(4) else { return nil }
            if little { return bytes.reversed().reduce(0) { ($0 << 8) | Int($1) } }
            return bytes.reduce(0) { ($0 << 8) | Int($1) }
        }

        mutating func field(little: Bool = false) -> Data? {
            guard let size = integer(little: little) else { return nil }
            return take(size)
        }
    }

    static func comments(_ block: Data) -> [String: String] {
        var cursor = Cursor(data: block)
        guard cursor.field(little: true) != nil,
              let count = cursor.integer(little: true) else { return [:] }
        var result: [String: String] = [:]
        // Every field consumes at least a four-byte length. Bound the work by
        // the actual block, even if a corrupt file advertises UInt32.max tags.
        for _ in 0..<min(count, (block.count - cursor.position) / 4) {
            guard let bytes = cursor.field(little: true) else { break }
            guard let text = String(data: bytes, encoding: .utf8), let split = text.firstIndex(of: "=") else { continue }
            let name = text[..<split].uppercased()
            let value = String(text[text.index(after: split)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, result[name] == nil,
                  ["TITLE", "ARTIST", "ALBUM", "ALBUMARTIST", "ISRC"].contains(name) else { continue }
            result[name] = value
        }
        return result
    }

    static func picture(_ block: Data) -> (front: Bool, bytes: Data)? {
        var cursor = Cursor(data: block)
        guard let kind = cursor.integer(), let mime = cursor.field(), mime != Data("-->".utf8),
              cursor.field() != nil, cursor.take(16) != nil,
              let picture = cursor.field(), !picture.isEmpty else { return nil }
        return (kind == 3, picture)
    }
}
