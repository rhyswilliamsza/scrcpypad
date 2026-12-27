import Foundation

/// A 4-byte codec ID or a status code.
public enum StreamStart: Equatable, Sendable {
    case video(VideoCodec)
    case audio(AudioCodec)
    /// Not available, for example audio before Android 11.
    case disabled
    case failed
    case unknown(UInt32)

    public static let size = 4

    public init(_ data: Data) {
        switch data.be32(at: 0) {
        case 0: self = .disabled
        case 1: self = .failed
        case 0x6832_3634: self = .video(.h264)
        case 0x6832_3635: self = .video(.h265)
        case 0x6f70_7573: self = .audio(.opus)
        case 0x0061_6163: self = .audio(.aac)
        case let id: self = .unknown(id)
        }
    }
}

public enum StreamHeader: Equatable, Sendable {
    /// Sent first, and when the size changes.
    case session(width: Int, height: Int)
    /// Config packets have no timestamp.
    case packet(size: Int, timestamp: UInt64?, isKeyFrame: Bool)

    public static let size = 12
    public static let maxPacketSize = 64 * 1024 * 1024

    /// Nil if the header is not valid.
    public init?(_ data: Data) {
        guard data.count == Self.size else { return nil }
        let flags = UInt64(data.be32(at: 0)) << 32 | UInt64(data.be32(at: 4))
        if flags >> 63 == 1 {
            let (width, height) = (Int(data.be32(at: 4)), Int(data.be32(at: 8)))
            guard (1...16384).contains(width), (1...16384).contains(height) else { return nil }
            self = .session(width: width, height: height)
        } else {
            let size = Int(data.be32(at: 8))
            guard (1...Self.maxPacketSize).contains(size) else { return nil }
            let isConfig = flags >> 62 & 1 == 1
            self = .packet(
                size: size, timestamp: isConfig ? nil : flags & (1 << 61 - 1), isKeyFrame: flags >> 61 & 1 == 1)
        }
    }
}

extension Data {
    func be32(at offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 << 8 | UInt32(self[startIndex + offset + $1]) }
    }
}
