import Foundation
import ScrcpyProtocol

/// Android puts start codes between NAL units. VideoToolbox needs lengths, and separate parameter
/// sets.
enum AnnexB {
    static func units(_ bytes: UnsafeRawBufferPointer) -> [Range<Int>] {
        var units: [Range<Int>] = []
        var start: Int?
        func finish(at end: Int) {
            guard let start else { return }
            // A NAL unit does not end in zero. These zeros are part of the next start code.
            var end = end
            while end > start, bytes[end - 1] == 0 { end -= 1 }
            if end > start { units.append(start..<end) }
        }
        var i = 0
        while i + 2 < bytes.count {
            if bytes[i + 2] > 1 {
                i += 3
            } else if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                finish(at: i)
                i += 3
                start = i
            } else {
                i += 1
            }
        }
        finish(at: bytes.count)
        return units
    }
}

/// SPS and PPS, and VPS for H.265.
struct ParameterSets: Equatable {
    enum Kind: Int, CaseIterable { case vps, sps, pps }
    private var sets: [Kind: Data] = [:]

    static func kind(of firstByte: UInt8, _ codec: VideoCodec) -> Kind? {
        switch codec {
        case .h264:
            switch firstByte & 0x1f {
            case 7: .sps
            case 8: .pps
            default: nil
            }
        case .h265:
            switch firstByte >> 1 & 0x3f {
            case 32: .vps
            case 33: .sps
            case 34: .pps
            default: nil
            }
        }
    }

    subscript(kind: Kind) -> Data? {
        get { sets[kind] }
        set { sets[kind] = newValue }
    }

    /// In the sequence for VideoToolbox. Nil if a set is missing.
    func complete(for codec: VideoCodec) -> [Data]? {
        let needed: [Kind] = codec == .h264 ? [.sps, .pps] : [.vps, .sps, .pps]
        let found = needed.compactMap { sets[$0] }
        return found.count == needed.count ? found : nil
    }
}
