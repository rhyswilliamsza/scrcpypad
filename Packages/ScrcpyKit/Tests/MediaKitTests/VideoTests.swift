import CoreMedia
import Foundation
import ScrcpyProtocol
import Testing
import VideoToolbox

@testable import MediaKit

@Suite(.timeLimit(.minutes(1))) struct VideoTests {
    @Test func splitsUnits() {
        func split(_ bytes: [UInt8]) -> [[UInt8]] {
            bytes.withUnsafeBytes { raw in AnnexB.units(raw).map { Array(raw[$0]) } }
        }
        #expect(split([0, 0, 0, 1, 0x67, 1, 2, 0, 0, 1, 0x68, 3]) == [[0x67, 1, 2], [0x68, 3]])
        #expect(split([0, 0, 1, 0x65, 0, 0, 3, 1, 9]) == [[0x65, 0, 0, 3, 1, 9]])
        #expect(split([0, 0, 0, 1]) == [] && split([]) == [] && split([1, 2, 3]) == [])
    }

    @Test(arguments: VideoCodec.allCases) func decodesInOrder(_ codec: VideoCodec) throws {
        let output = Output()
        let decoder = output.decoder(codec)
        // The luma increases with each frame, to show an incorrect sequence.
        for packet in try Encoder.encode(codec, width: 640, height: 1360, lumas: Array(stride(from: 40, to: 200, by: 10))) {
            decoder.decode(packet.data, isKeyFrame: packet.isKeyFrame)
        }
        decoder.finish()
        #expect(output.frames.count == 16)
        #expect(output.frames.allSatisfy { $0.width == 640 && $0.height == 1360 })
        for (frame, luma) in zip(output.frames, stride(from: 40, to: 200, by: 10)) { #expect(abs(frame.luma - luma) <= 4) }
        #expect(output.keyFrameRequests == 0)
    }

    @Test(arguments: VideoCodec.allCases) func followsRotation(_ codec: VideoCodec) throws {
        let output = Output()
        let decoder = output.decoder(codec)
        for (width, height) in [(640, 1360), (1360, 640), (640, 1360)] {
            for packet in try Encoder.encode(codec, width: width, height: height, lumas: [60, 70]) {
                decoder.decode(packet.data, isKeyFrame: packet.isKeyFrame)
            }
        }
        decoder.finish()
        #expect(output.frames.map(\.width) == [640, 640, 1360, 1360, 640, 640])
    }

    /// Some encoders repeat the parameter sets.
    @Test func parameterSetsWithinTheKeyFrame() throws {
        let packets = try Encoder.encode(.h264, width: 320, height: 240, lumas: [100, 110])
        let output = Output()
        let decoder = output.decoder(.h264)
        decoder.decode(packets[0].data + packets[1].data, isKeyFrame: true)
        decoder.decode(packets[2].data, isKeyFrame: false)
        decoder.finish()
        #expect(output.frames.count == 2)
    }

    @Test func waitsForAKeyFrame() throws {
        let packets = try Encoder.encode(.h264, width: 320, height: 240, lumas: [100, 110, 120])
        let output = Output()
        let decoder = output.decoder(.h264)
        decoder.decode(packets[0].data, isKeyFrame: false)
        decoder.decode(packets[2].data, isKeyFrame: false)
        decoder.decode(packets[3].data, isKeyFrame: false)
        #expect(output.frames.isEmpty && output.keyFrameRequests == 1)
        decoder.decode(packets[1].data, isKeyFrame: true)
        decoder.finish()
        #expect(output.frames.count == 1)
    }

    @Test func recoversFromDamage() throws {
        let packets = try Encoder.encode(.h264, width: 320, height: 240, lumas: [100, 110])
        let output = Output()
        let decoder = output.decoder(.h264)
        decoder.decode(packets[0].data, isKeyFrame: false)
        decoder.decode(Data([0, 0, 0, 1, 0x67, 0xff, 0, 0, 0, 1, 0x68, 0xff, 0, 0, 0, 1, 0x65, 0x88]), isKeyFrame: true)
        #expect(output.keyFrameRequests == 1)
        for packet in packets { decoder.decode(packet.data, isKeyFrame: packet.isKeyFrame) }
        decoder.finish()
        #expect(output.frames.count == 2)
    }

    @Test func samplesAreShownImmediately() throws {
        let sample = try #require(VideoRenderer.sampleBuffer(Encoder.image(width: 64, height: 64, luma: 90)))
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [NSDictionary]
        #expect(attachments?.first?[kCMSampleAttachmentKey_DisplayImmediately] as? Bool == true)
    }
}

final class Output: @unchecked Sendable {
    struct Frame { var width, height, luma: Int }
    private let lock = NSLock()
    private var _frames: [Frame] = []
    private var _requests = 0
    var frames: [Frame] { lock.withLock { _frames } }
    var keyFrameRequests: Int { lock.withLock { _requests } }

    func decoder(_ codec: VideoCodec) -> VideoDecoder {
        VideoDecoder(codec: codec) { image in
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let (width, height) = (CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image))
            let plane = CVPixelBufferGetBaseAddressOfPlane(image, 0)!.assumingMemoryBound(to: UInt8.self)
            let luma = Int(plane[height / 2 * CVPixelBufferGetBytesPerRowOfPlane(image, 0) + width / 2])
            self.lock.withLock { self._frames.append(Frame(width: width, height: height, luma: luma)) }
        } onNeedsKeyFrame: {
            self.lock.withLock { self._requests += 1 }
        }
    }
}

/// As the Android encoder, but on the Mac.
enum Encoder {
    struct Packet { var data: Data; var isKeyFrame: Bool }

    static func image(width: Int, height: Int, luma: Int) -> CVPixelBuffer {
        var image: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &image)
        CVPixelBufferLockBaseAddress(image!, [])
        for (plane, value) in [(0, luma), (1, 128)] {
            memset(CVPixelBufferGetBaseAddressOfPlane(image!, plane), Int32(value),
                CVPixelBufferGetBytesPerRowOfPlane(image!, plane) * CVPixelBufferGetHeightOfPlane(image!, plane))
        }
        CVPixelBufferUnlockBaseAddress(image!, [])
        return image!
    }

    static func encode(_ codec: VideoCodec, width: Int, height: Int, lumas: [Int]) throws -> [Packet] {
        var session: VTCompressionSession?
        VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC, encoderSpecification: nil,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &session)
        let encoder = try #require(session)
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        let samples = Samples()
        for (index, luma) in lumas.enumerated() {
            VTCompressionSessionEncodeFrame(
                encoder, imageBuffer: image(width: width, height: height, luma: luma),
                presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: 60), duration: .invalid,
                frameProperties: index == 0 ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil,
                infoFlagsOut: nil) { _, _, sample in if let sample { samples.add(sample) } }
        }
        VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid)

        let all = samples.all
        let format = try #require(all.first.flatMap(CMSampleBufferGetFormatDescription))
        var config = Data()
        for index in 0..<(codec == .h264 ? 2 : 3) {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let get = codec == .h264 ? CMVideoFormatDescriptionGetH264ParameterSetAtIndex : CMVideoFormatDescriptionGetHEVCParameterSetAtIndex
            #expect(get(format, index, &pointer, &size, nil, nil) == noErr)
            config += Data([0, 0, 0, 1]) + Data(bytes: pointer!, count: size)
        }
        return [Packet(data: config, isKeyFrame: false)] + all.enumerated().map { index, sample in
            let block = CMSampleBufferGetDataBuffer(sample)!
            var bytes = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: &bytes)
            var data = Data()
            var offset = 0
            while offset < bytes.count {
                let length = bytes[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
                data += [0, 0, 0, 1] + bytes[offset + 4..<offset + 4 + length]
                offset += 4 + length
            }
            return Packet(data: data, isKeyFrame: index == 0)
        }
    }

    private final class Samples: @unchecked Sendable {
        private let lock = NSLock()
        private var samples: [CMSampleBuffer] = []
        var all: [CMSampleBuffer] { lock.withLock { samples } }
        func add(_ sample: CMSampleBuffer) { lock.withLock { samples.append(sample) } }
    }
}
