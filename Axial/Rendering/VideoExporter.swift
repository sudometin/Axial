import Foundation
import AVFoundation
import CoreGraphics
import CoreVideo
import AppKit

enum VideoExportError: LocalizedError {
    case cannotStart(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .cannotStart(let s): "Couldn't start the video: \(s)"
        case .failed(let s): "The video couldn't be written: \(s)"
        }
    }
}

/// Writes CGImage frames to an H.264 MP4.
final class VideoWriter {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let size: CGSize
    private let fps: Int32
    private var frameIndex: Int64 = 0

    /// Size is rounded to even numbers (required by H.264).
    init(url: URL, size: CGSize, fps: Int) throws {
        let width = max(2, Int(size.width) / 2 * 2), height = max(2, Int(size.height) / 2 * 2)
        self.size = CGSize(width: width, height: height)
        self.fps = Int32(fps)
        try? FileManager.default.removeItem(at: url)
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        } catch {
            throw VideoExportError.cannotStart(error.localizedDescription)
        }
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: width * height * 6],
        ])
        input.expectsMediaDataInRealTime = false
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        guard writer.canAdd(input) else { throw VideoExportError.cannotStart("unsupported settings") }
        writer.add(input)
        guard writer.startWriting() else {
            throw VideoExportError.cannotStart(writer.error?.localizedDescription ?? "unknown error")
        }
        writer.startSession(atSourceTime: .zero)
    }

    /// Draws `image` letterboxed on black, with an optional caption, and appends it.
    func append(_ image: CGImage, caption: String? = nil) throws {
        while !input.isReadyForMoreMediaData { usleep(2000) }
        guard let pool = adaptor.pixelBufferPool else { throw VideoExportError.failed("no pixel buffer pool") }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { throw VideoExportError.failed("no pixel buffer") }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
        ) else { throw VideoExportError.failed("no drawing context") }

        context.setFillColor(CGColor(red: 0.035, green: 0.04, blue: 0.05, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        let scale = min(size.width / CGFloat(image.width), size.height / CGFloat(image.height))
        let w = CGFloat(image.width) * scale, h = CGFloat(image.height) * scale
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h))

        if let caption {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            NSAttributedString(string: caption, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: max(12, size.height / 40), weight: .semibold),
                .foregroundColor: NSColor(white: 1, alpha: 0.75),
            ]).draw(at: CGPoint(x: size.height / 40, y: size.height / 40))
            NSGraphicsContext.restoreGraphicsState()
        }

        guard adaptor.append(buffer, withPresentationTime: CMTime(value: frameIndex, timescale: fps)) else {
            throw VideoExportError.failed(writer.error?.localizedDescription ?? "append failed")
        }
        frameIndex += 1
    }

    func finish() async throws {
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed {
            throw VideoExportError.failed(writer.error?.localizedDescription ?? "status \(writer.status.rawValue)")
        }
    }
}
