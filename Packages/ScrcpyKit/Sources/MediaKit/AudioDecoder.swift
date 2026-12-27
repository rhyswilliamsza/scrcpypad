import AVFoundation
import enum ScrcpyProtocol.AudioCodec

/// Decodes to 48 kHz stereo. Use from one task at a time.
public final class AudioDecoder {
    public static let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!

    private let codec: AudioCodec
    private var converter: AVAudioConverter?
    private var framesPerPacket = 0

    public init(codec: AudioCodec) { self.codec = codec }

    /// Returns nil if the packet is damaged, or only fills the decoder.
    public func decode(_ packet: Data) -> AVAudioPCMBuffer? {
        guard let frames = Self.frameCount(packet, codec) else { return nil }
        if converter == nil || frames != framesPerPacket {
            var description = AudioStreamBasicDescription(
                mSampleRate: 48_000, mFormatID: codec == .opus ? kAudioFormatOpus : kAudioFormatMPEG4AAC,
                mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: UInt32(frames), mBytesPerFrame: 0,
                mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
            guard let input = AVAudioFormat(streamDescription: &description) else { return nil }
            converter = AVAudioConverter(from: input, to: Self.format)
            framesPerPacket = frames
        }
        guard let converter,
            let output = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(frames * 2))
        else { return nil }

        let input = AVAudioCompressedBuffer(format: converter.inputFormat, packetCapacity: 1, maximumPacketSize: packet.count)
        packet.withUnsafeBytes { input.data.copyMemory(from: $0.baseAddress!, byteCount: packet.count) }
        input.byteLength = UInt32(packet.count)
        input.packetCount = 1
        input.packetDescriptions?.pointee = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))

        nonisolated(unsafe) var next: AVAudioCompressedBuffer? = input
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            defer { next = nil }
            inputStatus.pointee = next == nil ? .noDataNow : .haveData
            return next
        }
        if status == .error {
            self.converter = nil
            return nil
        }
        return output.frameLength > 0 ? output : nil
    }

    /// Samples for each channel.
    static func frameCount(_ packet: Data, _ codec: AudioCodec) -> Int? {
        guard let first = packet.first else { return nil }
        if codec == .aac { return 1024 }
        // RFC 6716, section 3.1.
        let config = Int(first >> 3)
        let length =
            switch config {
            case 0..<12: [480, 960, 1920, 2880][config % 4]
            case 12..<16: [480, 960][config % 2]
            default: [120, 240, 480, 960][config % 4]
            }
        let count: Int
        switch first & 3 {
        case 0: count = 1
        case 1, 2: count = 2
        default:
            guard packet.count > 1 else { return nil }
            count = Int(packet[packet.startIndex + 1] & 0x3f)
        }
        // 120 ms.
        return count > 0 && length * count <= 5760 ? length * count : nil
    }
}
