import AVFoundation
import enum ScrcpyProtocol.AudioCodec
import Testing

@testable import MediaKit

@Suite(.timeLimit(.minutes(1))) struct AudioTests {
    @Test(arguments: AudioCodec.allCases) func decodes(_ codec: AudioCodec) throws {
        let packets = try Self.encode(codec, left: 440, right: 1000)
        let decoder = AudioDecoder(codec: codec)
        var left: [Float] = [], right: [Float] = []
        for packet in packets {
            guard let sound = decoder.decode(packet) else { continue }
            let count = Int(sound.frameLength)
            left += UnsafeBufferPointer(start: sound.floatChannelData![0], count: count)
            right += UnsafeBufferPointer(start: sound.floatChannelData![1], count: count)
        }
        #expect((46_000...51_000).contains(left.count))
        // Encoders increase the volume slowly at the start.
        #expect(abs(Self.frequency(left[10_000..<40_000]) - 440) < 5)
        #expect(abs(Self.frequency(right[10_000..<40_000]) - 1000) < 5)
        #expect((0.4...0.6).contains(left[10_000..<40_000].max()!))
    }

    @Test func survivesDamage() throws {
        let packets = try Self.encode(.opus, left: 440, right: 440)
        let decoder = AudioDecoder(codec: .opus)
        #expect(decoder.decode(Data()) == nil)
        _ = decoder.decode(Data(repeating: 7, count: 160))
        _ = decoder.decode(Data([0xff, 0xff, 0xff]))
        let frames = packets.reduce(0) { $0 + Int(decoder.decode($1)?.frameLength ?? 0) }
        #expect(frames > 40_000)
    }

    @Test func opusLengths() {
        func frames(_ bytes: UInt8...) -> Int? { AudioDecoder.frameCount(Data(bytes), .opus) }
        #expect(frames(0xfc) == 960)  // CELT, 20 ms, one frame, as Android sends.
        #expect(frames(0xfd) == 1920 && frames(0xe0) == 120 && frames(0x18) == 2880 && frames(0x68) == 960)
        #expect(frames(0xff, 3) == 2880 && frames(0xff) == nil && frames(0xff, 0) == nil && frames(0xff, 63) == nil)
    }

    @Test func jitterBuffer() {
        let buffer = JitterBuffer(target: 4, limit: 8)
        var next: Float = 1
        func write(_ count: Int) {
            let samples = (0..<count).map { next + Float($0) }
            next += Float(count)
            buffer.write(samples, samples.map { -$0 }, count: count)
        }
        func read(_ count: Int) -> [Float] {
            var left = [Float](repeating: 9, count: count), right = left
            buffer.read(&left, &right, count: count)
            #expect(right == left.map { -$0 })
            return left
        }
        write(3)
        #expect(read(2) == [0, 0])  // Not full.
        write(2)
        #expect(read(2) == [1, 2] && read(2) == [3, 4])
        #expect(read(2) == [5, 0])  // Empty, so it fills again.
        write(3)
        #expect(read(2) == [0, 0])
        write(1)
        #expect(read(2) == [6, 7])
        write(8)  // 10 frames are too many. The newest 4 stay.
        #expect(read(5) == [14, 15, 16, 17, 0])
    }

    private static func frequency(_ samples: ArraySlice<Float>) -> Double {
        let crossings = zip(samples, samples.dropFirst()).count { $0 < 0 && $1 >= 0 }
        return Double(crossings) * 48_000 / Double(samples.count)
    }

    private static func encode(_ codec: AudioCodec, left: Double, right: Double) throws -> [Data] {
        let pcm = AVAudioPCMBuffer(pcmFormat: AudioDecoder.format, frameCapacity: 48_000)!
        pcm.frameLength = 48_000
        for (channel, frequency) in [left, right].enumerated() {
            for index in 0..<48_000 {
                pcm.floatChannelData![channel][index] = Float(0.5 * sin(2 * .pi * frequency * Double(index) / 48_000))
            }
        }
        var description = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: codec == .opus ? kAudioFormatOpus : kAudioFormatMPEG4AAC, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: codec == .opus ? 960 : 1024, mBytesPerFrame: 0, mChannelsPerFrame: 2,
            mBitsPerChannel: 0, mReserved: 0)
        let format = try #require(AVAudioFormat(streamDescription: &description))
        let encoder = try #require(AVAudioConverter(from: AudioDecoder.format, to: format))
        encoder.bitRate = 128_000
        var packets: [Data] = []
        nonisolated(unsafe) var input: AVAudioPCMBuffer? = pcm
        while true {
            let output = AVAudioCompressedBuffer(format: format, packetCapacity: 1, maximumPacketSize: encoder.maximumOutputPacketSize)
            var error: NSError?
            let status = encoder.convert(to: output, error: &error) { _, status in
                defer { input = nil }
                status.pointee = input == nil ? .endOfStream : .haveData
                return input
            }
            if output.byteLength > 0 { packets.append(Data(bytes: output.data, count: Int(output.byteLength))) }
            if status != .haveData { return packets }
        }
    }
}
