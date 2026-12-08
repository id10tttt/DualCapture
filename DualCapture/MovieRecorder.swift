import Foundation
import AVFoundation
import CoreImage
import CoreVideo

struct CaptureError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// All calls except the finish completion are made on CameraController.videoQueue.
final class MovieRecorder {
    let url: URL
    let outputSize: CGSize
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let audio: AVAssetWriterInput?
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private(set) var startTime: CMTime?
    private var lastVideoTime: CMTime?
    private var lastAudioTime: CMTime?

    init(spec: VideoSpec, audioSettings: [String: Any]?) throws {
        let size = spec.portraitOutputSize
        self.outputSize = size
        let width = Int(size.width)
        let height = Int(size.height)
        let useHEVC = spec.sensorDimensions.width >= 3840 || spec.fps >= 60

        url = FileManager.default.temporaryDirectory.appendingPathComponent("DualCapture-\(UUID().uuidString).mp4")
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: useHEVC ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: spec.hevcBitRate,
                AVVideoExpectedSourceFrameRateKey: Int(spec.fps)
            ]
        ])
        video.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ])
        if let settings = audioSettings {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            audio = input
        } else {
            audio = nil
        }
        guard writer.canAdd(video) else { throw CaptureError("无法创建视频编码器") }
        writer.add(video)
        if let audio {
            guard writer.canAdd(audio) else { throw CaptureError("无法创建音频编码器") }
            writer.add(audio)
        }
    }

    func appendVideo(_ image: CIImage, at time: CMTime, compositor: FrameCompositor) throws {
        guard time.isNumeric else { return }
        if startTime == nil {
            guard writer.startWriting() else { throw writer.error ?? CaptureError("无法开始录像") }
            writer.startSession(atSourceTime: time)
            startTime = time
        }
        guard writer.status == .writing else { throw writer.error ?? CaptureError("录像编码失败") }
        if let lastVideoTime, CMTimeCompare(time, lastVideoTime) <= 0 { return }
        guard video.isReadyForMoreMediaData else { return } // Drop rather than block capture.
        guard let pool = adaptor.pixelBufferPool else { throw CaptureError("视频缓冲池不可用") }
        var buffer: CVPixelBuffer?
        let result = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        guard result == kCVReturnSuccess, let buffer else { throw CaptureError("视频缓冲区分配失败：\(result)") }
        compositor.render(image, into: buffer, bounds: CGRect(origin: .zero, size: outputSize))
        guard adaptor.append(buffer, withPresentationTime: time) else {
            throw writer.error ?? CaptureError("无法写入视频帧")
        }
        lastVideoTime = time
    }

    func appendAudio(_ sample: CMSampleBuffer) throws {
        guard let audio, let startTime, writer.status == .writing else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        guard time.isNumeric, CMTimeCompare(time, startTime) >= 0 else { return }
        if let lastAudioTime, CMTimeCompare(time, lastAudioTime) <= 0 { return }
        guard audio.isReadyForMoreMediaData else { return }
        guard audio.append(sample) else { throw writer.error ?? CaptureError("无法写入音频") }
        lastAudioTime = time
    }

    func finish(_ completion: @escaping (Result<URL, Error>) -> Void) {
        guard writer.status == .writing, lastVideoTime != nil else {
            let error = writer.error ?? CaptureError("没有录到有效的视频帧")
            cancel()
            completion(.failure(error))
            return
        }
        video.markAsFinished()
        audio?.markAsFinished()
        writer.finishWriting { [self] in
            if writer.status == .completed {
                completion(.success(url))
            } else {
                try? FileManager.default.removeItem(at: url)
                completion(.failure(writer.error ?? CaptureError("视频文件保存失败")))
            }
        }
    }

    func cancel() {
        if writer.status == .writing || writer.status == .unknown { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: url)
    }
}
