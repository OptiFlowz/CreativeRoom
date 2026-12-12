import AppKit
import Compression
import ImageIO
import UniformTypeIdentifiers

// The design tree holds the original bytes. Its JSON structure can therefore
// be diffed, validated and sent without repeatedly expanding images to base64.
final class RoomMedia {
    struct Reference: Codable {
        let index: Int
        enum CodingKeys: String, CodingKey { case index = "$creativeRoomMedia" }
    }
    static let context = CodingUserInfoKey(rawValue: "studio.creativeroom.media")!
    private(set) var assets: [Data]
    private var indices: [Data: Int] = [:]

    init(_ assets: [Data] = []) { self.assets = assets }

    func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dataEncodingStrategy = .custom { data, target in
            let index: Int
            if let existing = self.indices[data] {
                index = existing
            } else {
                index = self.assets.count
                self.assets.append(data)
                self.indices[data] = index
            }
            try Reference(index: index).encode(to: target)
        }
        return encoder
    }

    func bytes(_ reference: Reference) throws -> Data {
        guard assets.indices.contains(reference.index) else { throw CocoaError(.fileReadCorruptFile) }
        return assets[reference.index]
    }

    func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.userInfo[Self.context] = self
        decoder.dataDecodingStrategy = .custom { source in
            if let reference = try? Reference(from: source) { return try self.bytes(reference) }
            let string = try source.singleValueContainer().decode(String.self)
            guard let data = Data(base64Encoded: string) else { throw CocoaError(.fileReadCorruptFile) }
            return data
        }
        return decoder
    }
}

// One ordered series of blocks immediately precedes the packet that uses it.
// A batch is private to its sender and discarded after delivery or disconnect.
struct RoomMediaBlock: Codable {
    static let chunkSize = 256 * 1024
    let index: Int
    let offset: Int
    let total: Int
    let data: Data
    var expandedSize: Int? = nil

    // Compress each block independently so the receiver never needs a second
    // full-size copy. Incompressible JPEG, PNG and video blocks go out as-is.
    func packed() -> Self {
        guard data.count >= 4096 else { return self }
        var packed = Data(count: data.count * 7 / 8)
        let capacity = packed.count
        let length = packed.withUnsafeMutableBytes { dst in data.withUnsafeBytes { src in
            compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                      src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_LZ4)
        }}
        guard length > 0 else { return self }
        packed.count = length
        return Self(index: index, offset: offset, total: total, data: packed, expandedSize: data.count)
    }

    func unpacked() throws -> Data {
        guard let size = expandedSize else { return data }
        guard (1...Self.chunkSize).contains(size), !data.isEmpty, data.count < size else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var output = Data(count: size + 1)
        let length = output.withUnsafeMutableBytes { dst in data.withUnsafeBytes { src in
            compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                      src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_LZ4)
        }}
        guard length == size else { throw CocoaError(.fileReadCorruptFile) }
        output.count = size
        return output
    }
}

struct RoomMediaInbox {
    static let limit = 1024 << 20
    private(set) var count = 0
    private var assets: [Data] = []
    private var partial = Data()
    private var currentSize: Int?

    mutating func append(_ block: RoomMediaBlock) throws {
        let bytes = try block.unpacked()
        guard block.index == assets.count, assets.count < 100_000,
              block.offset == partial.count, (0...Self.limit).contains(block.total),
              currentSize == nil || currentSize == block.total,
              block.total >= block.offset,
              bytes.count == min(block.total - block.offset, RoomMediaBlock.chunkSize),
              count <= Self.limit - bytes.count else { throw CocoaError(.fileReadCorruptFile) }
        currentSize = block.total
        partial.append(bytes)
        count += bytes.count
        if partial.count == block.total {
            ImageRasterCache.prepareReceived(partial)
            assets.append(partial)
            partial = Data()
            currentSize = nil
        }
    }

    func finish() throws -> RoomMedia {
        guard currentSize == nil else { throw CocoaError(.fileReadCorruptFile) }
        return RoomMedia(assets)
    }
}

final class RoomMessageReader {
    private struct Envelope: Decodable {
        let kind: String
        let id: String?
        let packet: PacketTag?
        struct PacketTag: Decodable {
            let mediaBlock: Payload?
            struct Payload: Decodable { let _0: RoomMediaBlock }
        }
    }
    private var batches: [String: RoomMediaInbox] = [:]
    private var buffered = 0

    func message(_ data: Data) throws -> PeerIO {
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard let peer = envelope.id else { return try JSONDecoder().decode(PeerIO.self, from: data) }
        // Take ownership before appending to avoid a copy of the partial image.
        var batch = batches.removeValue(forKey: peer) ?? RoomMediaInbox()
        buffered -= batch.count
        if envelope.kind == "message", let block = envelope.packet?.mediaBlock?._0 {
            try batch.append(block)
            guard buffered <= RoomMediaInbox.limit - batch.count else { throw CocoaError(.fileReadTooLarge) }
            buffered += batch.count
            batches[peer] = batch
            return PeerIO(kind: "progress", id: peer)
        }
        let decoder = envelope.kind == "message" ? try batch.finish().decoder() : JSONDecoder()
        return try decoder.decode(PeerIO.self, from: data)
    }
}

enum RoomMessageWriter {
    static func write(_ message: PeerIO, streamMedia: Bool, fastMedia: Bool = false, line: (Data) throws -> Void) throws {
        let media = RoomMedia()
        let encoder = streamMedia ? media.encoder() : JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let metadata = try encoder.encode(message)
        guard metadata.count < 64 << 20,
              media.assets.reduce(0, { $0 + $1.count }) <= RoomMediaInbox.limit else { throw CocoaError(.fileReadTooLarge) }
        let plain = JSONEncoder()
        plain.outputFormatting = [.withoutEscapingSlashes]
        if fastMedia, let preview = try preview(of: message, metadata: metadata, assets: media.assets) {
            try write(preview, streamMedia: true, fastMedia: true, line: line)
        }
        for (index, asset) in media.assets.enumerated() {
            var offset = 0
            repeat {
                let end = min(asset.count, offset + RoomMediaBlock.chunkSize)
                let block = RoomMediaBlock(index: index, offset: offset, total: asset.count,
                                           data: Data(asset[(asset.startIndex + offset)..<(asset.startIndex + end)]))
                try line(plain.encode(PeerIO(kind: "send", id: message.id, packet: .mediaBlock(fastMedia ? block.packed() : block), binaryMedia: fastMedia ? true : nil)))
                offset = end
            } while offset < asset.count
        }
        try line(metadata)
    }

    private static let thumbnails: NSCache<NSData, NSData> = {
        let cache = NSCache<NSData, NSData>()
        cache.totalCostLimit = 96 << 20
        return cache
    }()

    private static func thumbnail(_ data: Data) -> Data? {
        let key = data as NSData
        if let cached = thumbnails.object(forKey: key) { return cached as Data }
        guard var source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        // Noisy transparent artwork can make even a small PNG surprisingly large.
        // Downsample the already reduced image when we need a smaller first paint.
        for edge in [768, 320, 128] {
            guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: edge
            ] as CFDictionary) else { return nil }
            let output = NSMutableData()
            let alpha = [.first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly].contains(thumb.alphaInfo)
            let format = alpha ? UTType.png : UTType.jpeg
            guard let dest = CGImageDestinationCreateWithData(output, format.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(dest, thumb, [kCGImageDestinationLossyCompressionQuality: 0.68] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { return nil }
            if output.length <= 96 * 1024 {
                thumbnails.setObject(output, forKey: key, cost: output.length + data.count)
                return output as Data
            }
            guard let smaller = CGImageSourceCreateWithData(output, nil) else { return nil }
            source = smaller
        }
        return nil
    }

    // Server messages are ordinary JSON. Reuse the peer thumbnail encoder,
    // but keep previews below the server's presence packet limit.
    static func serverPreview(_ packet: RoomPacket) throws -> Data? {
        guard case .edit(_, let edits) = packet, edits.changes.contains(where: { $0.value?.carriesMedia == true }),
              let path = edits.changes.first?.path, path.count > 1, case .item(let page) = path[1],
              let pageID = UUID(uuidString: page) else { return nil }
        let message = PeerIO(kind: "send", packet: packet)
        let media = RoomMedia()
        let metadata = try media.encoder().encode(message)
        guard metadata.count < 512 * 1024,
              case let .mediaPreview(.edit(tag, patch))? = try preview(of: message, metadata: metadata, assets: media.assets)?.packet else { return nil }
        let pointer = RoomPointer(page: pageID, transfer: .preview(tag, patch))
        let data = try JSONEncoder().encode(RoomPacket.cursor("", pointer))
        return data.count <= 1 << 20 ? data : nil
    }

    private static func preview(of message: PeerIO, metadata: Data, assets: [Data]) throws -> PeerIO? {
        switch message.packet {
        case .welcome, .edit, .commit: break
        default: return nil
        }
        guard assets.contains(where: { $0.count >= 256 * 1024 }) else { return nil }
        var reduced = false
        var bytes = 0
        var small: [Data] = []
        for asset in assets {
            let value: Data
            if asset.count >= 128 * 1024 {
                if let image = thumbnail(asset) { value = image; reduced = true }
                else { value = asset.count < 256 * 1024 ? asset : Data() }
            } else { value = asset }
            bytes += value.count
            guard bytes <= 16 << 20 else { return nil }
            small.append(value)
        }
        guard reduced, let packet = try RoomMedia(small).decoder().decode(PeerIO.self, from: metadata).packet else { return nil }
        return PeerIO(kind: message.kind, id: message.id, packet: .mediaPreview(packet))
    }
}
