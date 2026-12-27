import CoreMedia
import Foundation
import ScrcpyProtocol
import VideoToolbox

/// Use from one task at a time. Frames come out in sequence on a VideoToolbox thread. After an
/// error, ignores all frames until the next key frame.
public final class VideoDecoder: @unchecked Sendable {
    private let codec: VideoCodec
    private let onFrame: @Sendable (CVPixelBuffer) -> Void
    private let onNeedsKeyFrame: @Sendable () -> Void

    // Only for the task that calls `decode`.
    private var parameters = ParameterSets()
    private var usedParameters: ParameterSets?
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var isWaitingForKeyFrame = true
    private var lastRequest: ContinuousClock.Instant?

    /// Set on the VideoToolbox thread.
    private let failure = FailureFlag()

    public init(
        codec: VideoCodec, onFrame: @escaping @Sendable (CVPixelBuffer) -> Void,
        onNeedsKeyFrame: @escaping @Sendable () -> Void
    ) {
        self.codec = codec
        self.onFrame = onFrame
        self.onNeedsKeyFrame = onNeedsKeyFrame
    }

    deinit { endSession() }

    public func decode(_ data: Data, isKeyFrame: Bool) {
        // iPadOS removes the hardware decoder from apps in the background.
        if failure.take() { recover() }

        var frame = Data(capacity: data.count + 16)
        data.withUnsafeBytes { bytes in
            for unit in AnnexB.units(bytes) {
                if let kind = ParameterSets.kind(of: bytes[unit.lowerBound], codec) {
                    parameters[kind] = Data(bytes[unit])
                } else {
                    withUnsafeBytes(of: UInt32(unit.count).bigEndian) { frame.append(contentsOf: $0) }
                    frame.append(contentsOf: bytes[unit])
                }
            }
        }
        guard !frame.isEmpty else { return }

        if isKeyFrame {
            guard prepareSession() else { return recover() }
            isWaitingForKeyFrame = false
        }
        guard !isWaitingForKeyFrame, let session, let format else {
            requestKeyFrame()
            return
        }
        guard let sample = Self.sampleBuffer(frame, format) else { return recover() }
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression, ._1xRealTimePlayback],
            infoFlagsOut: nil
        ) { [onFrame, failure] status, _, image, _, _ in
            if status == noErr, let image { onFrame(image) } else if status != noErr { failure.set() }
        }
        if status != noErr { recover() }
    }

    public func finish() {
        if let session { VTDecompressionSessionWaitForAsynchronousFrames(session) }
    }

    // MARK: Session

    /// Parameter sets change when the device turns.
    private func prepareSession() -> Bool {
        if session != nil, parameters == usedParameters { return true }
        guard let sets = parameters.complete(for: codec), let format = Self.format(sets, codec) else { return false }
        self.format = format
        usedParameters = parameters
        if let session, VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: format) { return true }

        endSession()
        // Without a pixel format, no conversion is necessary.
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: attributes, outputCallback: nil, decompressionSessionOut: &created)
        guard status == noErr, let created else { return false }
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = created
        return true
    }

    private func endSession() {
        guard let session else { return }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        VTDecompressionSessionInvalidate(session)
        self.session = nil
    }

    private func recover() {
        endSession()
        // Errors from old frames are for the old session.
        _ = failure.take()
        usedParameters = nil
        isWaitingForKeyFrame = true
        requestKeyFrame()
    }

    /// Maximum one time each second, because each request restarts the encoder.
    private func requestKeyFrame() {
        let now = ContinuousClock.now
        if let lastRequest, now - lastRequest < .seconds(1) { return }
        lastRequest = now
        onNeedsKeyFrame()
    }

    // MARK: Core Media

    private static func format(_ sets: [Data], _ codec: VideoCodec) -> CMVideoFormatDescription? {
        // One buffer, so all pointers stay valid during the call.
        let joined = [UInt8](sets.reduce(Data(), +))
        let sizes = sets.map(\.count)
        var format: CMVideoFormatDescription?
        joined.withUnsafeBufferPointer { buffer in
            var offset = 0
            let pointers = sizes.map { size in
                defer { offset += size }
                return buffer.baseAddress! + offset
            }
            switch codec {
            case .h264:
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
            case .h265:
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
            }
        }
        return format
    }

    private static func sampleBuffer(_ frame: Data, _ format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: frame.count, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: frame.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        ) == noErr, let block else { return nil }
        let copied = frame.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: frame.count)
        }
        guard copied == noErr else { return nil }
        var sample: CMSampleBuffer?
        var size = frame.count
        CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
            sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        return sample
    }
}

private final class FailureFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false
    func set() { lock.withLock { isSet = true } }
    func take() -> Bool {
        lock.withLock {
            defer { isSet = false }
            return isSet
        }
    }
}
