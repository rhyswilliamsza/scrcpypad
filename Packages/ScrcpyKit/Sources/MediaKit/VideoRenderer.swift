import AVFoundation
import CoreMedia

public final class VideoRenderer: @unchecked Sendable {
    @MainActor public let layer: AVSampleBufferDisplayLayer
    /// Thread-safe, but the layer is not.
    private let renderer: AVSampleBufferVideoRenderer

    @MainActor public init() {
        layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        renderer = layer.sampleBufferRenderer
    }

    public func show(_ image: CVPixelBuffer) {
        // Occurs after the app was in the background. New frames have no effect before a flush.
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        guard let sample = Self.sampleBuffer(image) else { return }
        renderer.enqueue(sample)
    }

    static func sampleBuffer(_ image: CVPixelBuffer) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &format)
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: image, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary]
        else { return nil }
        // No clock and no queue - always shows the newest frame.
        attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        return sample
    }
}
