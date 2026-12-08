import Foundation
import AVFoundation
import AudioToolbox
import CoreGraphics
import CoreImage
import Photos
import UIKit
import Combine

/// High-performance dual-camera controller using native hardware AVCaptureVideoPreviewLayer,
/// multi-lens optical zoom (0.5x / 1x / 2x / 3x / 5x), fast startup, and decoupled capture queues.
final class CameraController: NSObject, ObservableObject,
                              AVCaptureVideoDataOutputSampleBufferDelegate,
                              AVCaptureAudioDataOutputSampleBufferDelegate {
    @Published private(set) var ready = false
    @Published private(set) var starting = false
    @Published private(set) var startupFailed = false
    @Published private(set) var preparingRecording = false
    @Published private(set) var recording = false
    @Published private(set) var savingVideo = false
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var status = ""
    @Published private(set) var videoSpec: VideoSpec = .hd1080p30
    @Published private(set) var supportedVideoSpecs: [VideoSpec] = [.hd720p30, .hd1080p30]
    @Published private(set) var microphoneUnavailable = false
    @Published private(set) var torchOn = false
    @Published private(set) var exposureBias: Float = 0.0
    @Published private(set) var lastExportURL: URL?
    @Published private(set) var lastThumbnail: UIImage?
    @Published var layout: CaptureLayout = .topRight
    @Published var frontIsMain = false
    @Published private(set) var zoom: CGFloat = 1.0
    @Published private(set) var minZoom: CGFloat = 1.0
    @Published private(set) var maxZoom: CGFloat = 5.0
    @Published private(set) var zoomPresets: [CGFloat] = [1.0, 2.0, 5.0]
    @Published var errorMessage: String?

    var resolutionBadge: String { videoSpec.resolutionLabel }

    struct PreviewLayers {
        let back: AVCaptureVideoPreviewLayer
        let front: AVCaptureVideoPreviewLayer

        init(session: AVCaptureMultiCamSession) {
            back = AVCaptureVideoPreviewLayer(sessionWithNoConnection: session)
            front = AVCaptureVideoPreviewLayer(sessionWithNoConnection: session)
            back.videoGravity = .resizeAspectFill
            front.videoGravity = .resizeAspectFill
        }
    }

    private final class CapturePipeline {
        let session = AVCaptureMultiCamSession()
        let backOutput = AVCaptureVideoDataOutput()
        let frontOutput = AVCaptureVideoDataOutput()
        let audioOutput = AVCaptureAudioDataOutput()
        let previews: PreviewLayers

        init() {
            previews = PreviewLayers(session: session)
        }
    }

    @Published private(set) var previewLayers: PreviewLayers?

    // 采集对象在会话队列创建，避免取景界面首帧等待 AVFoundation 初始化。
    private lazy var pipeline = CapturePipeline()
    private var session: AVCaptureMultiCamSession { pipeline.session }
    private var backOutput: AVCaptureVideoDataOutput { pipeline.backOutput }
    private var frontOutput: AVCaptureVideoDataOutput { pipeline.frontOutput }
    private var audioOutput: AVCaptureAudioDataOutput { pipeline.audioOutput }
    private let sessionQueue = DispatchQueue(label: "app.dualcapture.session", qos: .userInteractive)
    private let videoQueue = DispatchQueue(label: "app.dualcapture.video", qos: .userInitiated)
    private let photoQueue = DispatchQueue(label: "app.dualcapture.photo", qos: .userInitiated)

    // Lazily created on background queues so app launch has 0ms Metal/CIContext startup cost.
    private lazy var videoCompositor = FrameCompositor()
    private lazy var photoCompositor = FrameCompositor()

    private var backDevice: AVCaptureDevice?
    private var frontDevice: AVCaptureDevice?
    private var zoomScaleToHardware: CGFloat = 1.0
    private var activeVideoSpec: VideoSpec = .hd1080p30
    private var hasAudio = false

    // Accessed on videoQueue only.
    private var latestBackFrame: CVPixelBuffer?
    private var latestBackTime: CMTime = .invalid
    private var latestFrontFrame: CVPixelBuffer?
    private var latestFrontTime: CMTime = .invalid
    private var currentLayout: CaptureLayout = .topRight
    private var currentFrontIsMain = false
    private var recorder: MovieRecorder?
    private var lastElapsedPublishTime = -Double.infinity

    // Accessed on main thread only.
    private var assetLocalIdentifiers: [URL: String] = [:]
    private var pendingPhotoSaves: Set<URL> = []
    private var pendingDeleteAfterSave: [URL: (Bool, String?) -> Void] = [:]
    private var wantsRunning = false
    private var startGeneration = 0
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private let impactFeedback = UIImpactFeedbackGenerator(style: .medium)
    private let lightFeedback = UIImpactFeedbackGenerator(style: .light)

    private var observers: [NSObjectProtocol] = []

    private func observeSession() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: session,
            queue: nil
        ) { [weak self] note in
            let message = (note.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription ?? "相机运行异常"
            StartupDiagnostics.record("session.runtimeError \(message)")
            self?.videoQueue.async { [weak self] in
                guard let self else { return }
                self.finishRecordingIfNeeded()
                self.latestBackFrame = nil
                self.latestFrontFrame = nil
                self.publish {
                    guard $0.wantsRunning, $0.ready else { return }
                    $0.ready = false
                    $0.startupFailed = true
                    $0.status = "相机运行异常"
                    $0.errorMessage = message
                }
            }
        })

        observers.append(center.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: session,
            queue: nil
        ) { [weak self] _ in
            StartupDiagnostics.record("session.interrupted")
            self?.videoQueue.async { [weak self] in
                guard let self else { return }
                self.finishRecordingIfNeeded()
                self.latestBackFrame = nil
                self.latestFrontFrame = nil
                self.publish {
                    guard $0.wantsRunning else { return }
                    $0.ready = false
                    $0.status = "相机已中断"
                }
            }
        })

        observers.append(center.addObserver(
            forName: AVCaptureSession.interruptionEndedNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            StartupDiagnostics.record("session.interruptionEnded")
            guard let self, self.wantsRunning else { return }
            self.start()
        })
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    private func publish(_ change: @escaping (CameraController) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            change(self)
        }
    }

    // MARK: - Capture Lifecycle

    func start() {
        StartupDiagnostics.record("camera.start ready=\(ready) starting=\(starting)")
        wantsRunning = true
        guard !ready, !starting else { return }
        startupFailed = false
        let authorization = AVCaptureDevice.authorizationStatus(for: .video)
        StartupDiagnostics.record("permission.camera status=\(authorization.rawValue)")
        guard authorization == .authorized else {
            startupFailed = true
            status = "未获得相机权限，请在系统设置中开启"
            return
        }
        startGeneration += 1
        starting = true
        startSessionAsync(generation: startGeneration)
    }

    private func startSessionAsync(generation: Int) {
        let requestedAt = DispatchTime.now().uptimeNanoseconds
        sessionQueue.async { [weak self] in
            guard let self else { return }
            StartupDiagnostics.record("session.queue entered generation=\(generation)")
            guard AVCaptureMultiCamSession.isMultiCamSupported else {
                StartupDiagnostics.record("session.multicam unsupported")
                self.publish {
                    guard $0.startGeneration == generation else { return }
                    $0.starting = false
                    $0.startupFailed = true
                    $0.status = "此设备不支持双摄同时采集（请使用真机）"
                }
                return
            }
            StartupDiagnostics.record("session.pipeline begin")
            let previews = self.pipeline.previews
            StartupDiagnostics.record("session.pipeline ready")
            if self.observers.isEmpty { self.observeSession() }
            do {
                if self.backDevice == nil {
                    try self.configureDualCamera()
                }
                if !self.session.isRunning {
                    StartupDiagnostics.record("session.startRunning begin audio=\(self.hasAudio)")
                    self.session.startRunning()
                }
                let running = self.session.isRunning
                let backPreviewing = previews.back.isPreviewing
                let frontPreviewing = previews.front.isPreviewing
                StartupDiagnostics.record("session.startRunning returned running=\(running) back=\(backPreviewing) front=\(frontPreviewing)")
                guard running, backPreviewing, frontPreviewing else {
                    throw CaptureError("无法同时启动前后摄像头预览")
                }

                let (minZ, maxZ, presets) = self.computeZoomCapabilities()
                let specs = self.computeSupportedVideoSpecs()
                let currentSpec = self.activeVideoSpec
                let microphoneAuthorization = AVCaptureDevice.authorizationStatus(for: .audio)
                let milliseconds = (DispatchTime.now().uptimeNanoseconds - requestedAt) / 1_000_000
                StartupDiagnostics.record("session.ready elapsedMs=\(milliseconds) spec=\(currentSpec.rawValue)")
                self.publish {
                    guard $0.startGeneration == generation else { return }
                    StartupDiagnostics.record("view.ready publishing generation=\(generation)")
                    if $0.previewLayers == nil { $0.previewLayers = previews }
                    $0.microphoneUnavailable = microphoneAuthorization == .denied || microphoneAuthorization == .restricted
                    $0.videoSpec = currentSpec
                    $0.supportedVideoSpecs = specs
                    $0.minZoom = minZ
                    $0.maxZoom = maxZ
                    $0.zoomPresets = presets
                    $0.startupFailed = false
                    $0.starting = false
                    $0.ready = true
                    $0.status = ""
                }
            } catch {
                StartupDiagnostics.record("session.start failed \(error.localizedDescription)")
                if self.session.isRunning { self.session.stopRunning() }
                self.session.beginConfiguration()
                self.clearConfiguration()
                self.session.commitConfiguration()
                self.backDevice = nil
                self.frontDevice = nil
                self.publish {
                    guard $0.startGeneration == generation else { return }
                    $0.ready = false
                    $0.starting = false
                    $0.startupFailed = true
                    $0.status = error.localizedDescription
                }
            }
        }
    }

    func stop() {
        StartupDiagnostics.record("camera.stop")
        wantsRunning = false
        startGeneration += 1
        ready = false
        starting = false
        preparingRecording = false
        torchOn = false
        if recording || savingVideo { beginBackgroundTask() }
        videoQueue.async { [weak self] in
            guard let self else { return }
            self.finishRecordingIfNeeded()
            self.latestBackFrame = nil
            self.latestFrontFrame = nil
        }
        sessionQueue.async { [weak self] in
            guard let self, !self.observers.isEmpty else { return }
            self.setTorchLocked(false)
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    // MARK: - Controls

    func updateLayout(_ layout: CaptureLayout, frontIsMain: Bool) {
        let changed = self.layout != layout || self.frontIsMain != frontIsMain
        self.layout = layout
        self.frontIsMain = frontIsMain
        if changed { lightFeedback.impactOccurred() }
        videoQueue.async { [weak self] in
            self?.currentLayout = layout
            self?.currentFrontIsMain = frontIsMain
        }
    }

    /// Updates back camera zoom using user-facing display zoom (e.g. 0.5x, 1x, 2x, 5x).
    func updateZoom(_ displayValue: CGFloat) {
        let clamped = min(maxZoom, max(minZoom, displayValue))
        zoom = clamped
        sessionQueue.async { [weak self] in
            guard let self, let device = self.backDevice else { return }
            let hwTarget = clamped * self.zoomScaleToHardware
            let hwClamped = min(device.activeFormat.videoMaxZoomFactor, max(device.minAvailableVideoZoomFactor, hwTarget))
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                device.videoZoomFactor = hwClamped
            } catch {
                // Ignore transient zoom lock errors.
            }
        }
    }

    func toggleTorch() {
        let next = !torchOn
        lightFeedback.impactOccurred()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let applied = self.setTorchLocked(next)
            self.publish { $0.torchOn = applied }
        }
    }

    func updateExposureBias(_ value: Float) {
        let clamped = min(2.0, max(-2.0, value))
        exposureBias = clamped
        let useFront = frontIsMain
        sessionQueue.async { [weak self] in
            guard let self, let device = useFront ? self.frontDevice : self.backDevice else { return }
            let target = min(device.maxExposureTargetBias, max(device.minExposureTargetBias, clamped))
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                device.setExposureTargetBias(target, completionHandler: nil)
            } catch {
                // Ignore transient exposure lock errors.
            }
        }
    }

    func updateVideoSpec(_ spec: VideoSpec) {
        guard !recording, !savingVideo, spec != videoSpec else { return }
        lightFeedback.impactOccurred()
        sessionQueue.async { [weak self] in
            guard let self, let back = self.backDevice,
                  let backInput = self.session.inputs.compactMap({ $0 as? AVCaptureDeviceInput })
                    .first(where: { $0.device === back }),
                  spec != self.activeVideoSpec else { return }
            let previousSpec = self.activeVideoSpec
            let prevFormat = back.activeFormat
            let prevMinDur = back.activeVideoMinFrameDuration
            let prevMaxDur = back.activeVideoMaxFrameDuration
            let prevDurationOverride = backInput.videoMinFrameDurationOverride
            let prevZoom = back.videoZoomFactor

            self.session.beginConfiguration()
            do {
                try self.setFormat(
                    back,
                    targetWidth: spec.sensorDimensions.width,
                    targetHeight: spec.sensorDimensions.height,
                    fps: spec.fps,
                    preservingZoom: prevZoom
                )
                backInput.videoMinFrameDurationOverride = CMTime(value: 1, timescale: spec.fps)
            } catch {
                self.session.commitConfiguration()
                self.publish { $0.errorMessage = "当前双摄模式不支持 \(spec.menuTitle)" }
                return
            }
            self.session.commitConfiguration()

            if self.session.hardwareCost <= 1.0 {
                self.activeVideoSpec = spec
                let appliedZoom = back.videoZoomFactor
                let (minZ, maxZ, presets) = self.computeZoomCapabilities()
                self.publish {
                    let bounds = $0.previewLayers?.back.bounds.size ?? .zero
                    StartupDiagnostics.record("format.applied from=\(previousSpec.rawValue) to=\(spec.rawValue) zoomBefore=\(prevZoom) zoomAfter=\(appliedZoom) previewBounds=\(bounds)")
                    $0.videoSpec = spec
                    $0.minZoom = minZ
                    $0.maxZoom = maxZ
                    $0.zoomPresets = presets
                }
            } else {
                // Rollback if multi-cam hardware budget exceeded.
                self.session.beginConfiguration()
                try? back.lockForConfiguration()
                back.activeFormat = prevFormat
                back.activeVideoMinFrameDuration = prevMinDur
                back.activeVideoMaxFrameDuration = prevMaxDur
                back.videoZoomFactor = prevZoom
                back.unlockForConfiguration()
                backInput.videoMinFrameDurationOverride = prevDurationOverride
                self.session.commitConfiguration()
                self.activeVideoSpec = previousSpec
                self.publish {
                    $0.videoSpec = previousSpec
                    $0.errorMessage = "双摄同时采集硬件负载受限，当前设备不支持 \(spec.menuTitle)"
                }
            }
        }
    }

    @discardableResult
    private func setTorchLocked(_ on: Bool) -> Bool {
        guard let device = backDevice, device.hasTorch, device.isTorchAvailable else { return false }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if on {
                try device.setTorchModeOn(level: AVCaptureDevice.maxAvailableTorchLevel)
                return true
            } else {
                device.torchMode = .off
                return false
            }
        } catch {
            return false
        }
    }

    func focus(at layerPoint: CGPoint, in layer: AVCaptureVideoPreviewLayer, isFront: Bool) {
        let devicePoint = layer.captureDevicePointConverted(fromLayerPoint: layerPoint)
        lightFeedback.impactOccurred()
        sessionQueue.async { [weak self] in
            guard let self, let device = isFront ? self.frontDevice : self.backDevice else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                    if device.isFocusModeSupported(.autoFocus) {
                        device.focusMode = .autoFocus
                    } else if device.isFocusModeSupported(.continuousAutoFocus) {
                        device.focusMode = .continuousAutoFocus
                    }
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = devicePoint
                    if device.isExposureModeSupported(.autoExpose) {
                        device.exposureMode = .autoExpose
                    } else if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                }
                device.isSubjectAreaChangeMonitoringEnabled = true
            } catch {
                // Ignore transient focus lock errors.
            }
        }
    }

    // MARK: - Session Configuration

    private func computeZoomCapabilities() -> (min: CGFloat, max: CGFloat, presets: [CGFloat]) {
        guard let device = backDevice else { return (1.0, 5.0, [1.0, 2.0, 5.0]) }
        let scale = zoomScaleToHardware
        let minDisplay = max(0.5, device.minAvailableVideoZoomFactor / scale)
        let maxDisplay = min(15.0, max(5.0, device.activeFormat.videoMaxZoomFactor / scale))

        var presets: [CGFloat] = []
        if minDisplay <= 0.6 {
            presets.append(0.5)
        }
        presets.append(1.0)
        if maxDisplay >= 2.0 {
            presets.append(2.0)
        }

        // Detect native optical telephoto switch point (e.g. 5x on iPhone 15/16/17 Pro, 3x on 13/14/15 Pro).
        let switches = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) / scale }
        if let tele = switches.last, tele >= 2.5, tele <= maxDisplay {
            let roundedTele = (tele * 2).rounded() / 2 // clean 3.0 or 5.0
            if !presets.contains(where: { abs($0 - roundedTele) < 0.25 }) {
                presets.append(roundedTele)
            }
        } else if maxDisplay >= 5.0 {
            presets.append(5.0)
        } else if maxDisplay >= 3.0 {
            presets.append(3.0)
        }

        return (minDisplay, maxDisplay, presets)
    }

    private func computeSupportedVideoSpecs() -> [VideoSpec] {
        guard let device = backDevice else { return [.hd720p30, .hd1080p30] }
        var supported: [VideoSpec] = []
        for spec in VideoSpec.allCases {
            let target = spec.sensorDimensions
            let fps = Double(spec.fps)
            let hasMatch = device.formats.contains { format in
                guard format.isMultiCamSupported else { return false }
                let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                let w = max(d.width, d.height), h = min(d.width, d.height)
                guard w == target.width && h == target.height else { return false }
                return format.videoSupportedFrameRateRanges.contains {
                    $0.minFrameRate <= fps && $0.maxFrameRate >= fps
                }
            }
            if hasMatch {
                supported.append(spec)
            }
        }
        if !supported.contains(activeVideoSpec) {
            supported.insert(activeVideoSpec, at: 0)
        }
        return supported.isEmpty ? [activeVideoSpec] : supported
    }

    /// 按设备支持的组合配置双摄，优先保留多镜头变焦，超出硬件预算时降档。
    private func configureDualCamera() throws {
        StartupDiagnostics.record("devices.discovery begin")
        let backTypes: [AVCaptureDevice.DeviceType] = [
            .builtInTripleCamera,
            .builtInDualWideCamera,
            .builtInDualCamera,
            .builtInWideAngleCamera
        ]
        let frontTypes: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .builtInTrueDepthCamera]
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: backTypes + [.builtInTrueDepthCamera],
            mediaType: .video,
            position: .unspecified
        )
        let backDevices = backTypes.compactMap { type in
            discovery.devices.first { $0.position == .back && $0.deviceType == type }
        }
        let frontDevices = frontTypes.compactMap { type in
            discovery.devices.first { $0.position == .front && $0.deviceType == type }
        }

        let supportedSets = discovery.supportedMultiCamDeviceSets
        let pairs = backDevices.flatMap { back in
            frontDevices.filter { front in
                supportedSets.contains { $0.contains(back) && $0.contains(front) }
            }.map { (back: back, front: $0) }
        }
        StartupDiagnostics.record("devices.discovery result back=\(backDevices.count) front=\(frontDevices.count) pairs=\(pairs.count)")
        guard !pairs.isEmpty else {
            throw CaptureError("找不到可同时使用的前后摄像头组合")
        }

        let frontSize = VideoSpec.hd720p30.sensorDimensions
        let tiers = pairs.map { (pair: $0, spec: VideoSpec.hd1080p30) }
            + pairs.map { (pair: $0, spec: VideoSpec.hd720p30) }
        var lastError: Error = CaptureError("此设备的双摄硬件负载过高，无法启动当前组合")
        for tier in tiers {
            let backSize = tier.spec.sensorDimensions
            StartupDiagnostics.record("configuration.try back=\(tier.pair.back.deviceType.rawValue) front=\(tier.pair.front.deviceType.rawValue) spec=\(tier.spec.rawValue)")
            session.beginConfiguration()
            clearConfiguration()
            do {
                try addCamera(
                    tier.pair.back,
                    output: backOutput,
                    previewLayer: pipeline.previews.back,
                    mirrored: false,
                    targetWidth: backSize.width,
                    targetHeight: backSize.height
                )
                try addCamera(
                    tier.pair.front,
                    output: frontOutput,
                    previewLayer: pipeline.previews.front,
                    mirrored: true,
                    targetWidth: frontSize.width,
                    targetHeight: frontSize.height
                )
            } catch {
                StartupDiagnostics.record("configuration.failed \(error.localizedDescription)")
                clearConfiguration()
                session.commitConfiguration()
                lastError = error
                continue
            }
            StartupDiagnostics.record("configuration.commit begin")
            session.commitConfiguration()

            let cost = session.hardwareCost
            StartupDiagnostics.record("configuration.commit returned hardwareCost=\(cost)")
            if cost <= 1.0 {
                backDevice = tier.pair.back
                frontDevice = tier.pair.front
                activeVideoSpec = tier.spec
                applyInitialZoomScale(for: tier.pair.back)
                return
            }
        }

        throw lastError
    }

    private func applyInitialZoomScale(for device: AVCaptureDevice) {
        let hasUltraWide = device.deviceType == .builtInTripleCamera || device.deviceType == .builtInDualWideCamera
        let scale = hasUltraWide
            ? CGFloat(device.virtualDeviceSwitchOverVideoZoomFactors.first?.doubleValue ?? 2.0)
            : 1.0
        zoomScaleToHardware = scale
        guard scale > 1.0, (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        device.videoZoomFactor = min(device.activeFormat.videoMaxZoomFactor, scale)
    }

    private func clearConfiguration() {
        session.connections.forEach { session.removeConnection($0) }
        session.outputs.forEach { session.removeOutput($0) }
        session.inputs.forEach { session.removeInput($0) }
        hasAudio = false
    }

    private func setFormat(
        _ device: AVCaptureDevice,
        targetWidth: Int32,
        targetHeight: Int32,
        fps: Int32 = 30,
        preservingZoom: CGFloat? = nil
    ) throws {
        let tw = Double(targetWidth), th = Double(targetHeight)
        let targetFPS = Double(fps)
        var bestFormat: AVCaptureDevice.Format?
        var bestScore = Double.infinity

        for format in device.formats where format.isMultiCamSupported {
            let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let w = max(d.width, d.height), h = min(d.width, d.height)
            guard w <= 3840, h <= 2160, w >= 640, h >= 480 else { continue }
            guard format.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= targetFPS && $0.maxFrameRate >= targetFPS }) else {
                continue
            }
            let score = abs(Double(w) - tw) + abs(Double(h) - th) + abs(Double(w) / Double(h) - 16.0 / 9.0) * 1000
            if score < bestScore {
                bestScore = score
                bestFormat = format
                if score == 0 { break } // Exact match found — stop scanning immediately.
            }
        }

        guard let format = bestFormat else {
            throw CaptureError("\(device.localizedName) 没有适用的多摄像头 \(fps) fps 格式")
        }
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        device.activeFormat = format
        let duration = CMTime(value: 1, timescale: fps)
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        if let preservingZoom {
            // 在切换格式的同一次会话配置中保持变焦，避免先显示默认倍率的画面。
            device.videoZoomFactor = min(format.videoMaxZoomFactor, max(device.minAvailableVideoZoomFactor, preservingZoom))
        }
        if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
        if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
    }

    private func addCamera(
        _ device: AVCaptureDevice,
        output: AVCaptureVideoDataOutput,
        previewLayer: AVCaptureVideoPreviewLayer,
        mirrored: Bool,
        targetWidth: Int32,
        targetHeight: Int32
    ) throws {
        StartupDiagnostics.record("input.begin type=\(device.deviceType.rawValue) position=\(device.position.rawValue)")
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw CaptureError("无法添加 \(device.localizedName)") }
        session.addInputWithNoConnections(input)
        try setFormat(device, targetWidth: targetWidth, targetHeight: targetHeight)
        // MultiCam 按输入的帧率上限预留带宽，单独设置 activeVideoMinFrameDuration 不会降低预算。
        input.videoMinFrameDurationOverride = device.activeVideoMinFrameDuration

        guard session.canAddOutput(output) else { throw CaptureError("无法添加视频输出") }
        session.addOutputWithNoConnections(output)
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: videoQueue)

        guard let port = input.ports.first(where: { $0.mediaType == .video }) else {
            throw CaptureError("摄像头视频端口不可用")
        }

        let dataConnection = AVCaptureConnection(inputPorts: [port], output: output)
        guard session.canAddConnection(dataConnection) else { throw CaptureError("无法连接摄像头输出") }
        session.addConnection(dataConnection)
        if dataConnection.isVideoOrientationSupported { dataConnection.videoOrientation = .portrait }
        if dataConnection.isVideoMirroringSupported {
            dataConnection.automaticallyAdjustsVideoMirroring = false
            dataConnection.isVideoMirrored = mirrored
        }
        if dataConnection.isVideoStabilizationSupported {
            dataConnection.preferredVideoStabilizationMode = .standard
        }

        let previewConnection = AVCaptureConnection(inputPort: port, videoPreviewLayer: previewLayer)
        guard session.canAddConnection(previewConnection) else { throw CaptureError("无法连接预览图层") }
        session.addConnection(previewConnection)
        if previewConnection.isVideoOrientationSupported { previewConnection.videoOrientation = .portrait }
        if previewConnection.isVideoMirroringSupported {
            previewConnection.automaticallyAdjustsVideoMirroring = false
            previewConnection.isVideoMirrored = mirrored
        }
        StartupDiagnostics.record("input.connected position=\(device.position.rawValue)")
    }

    private func configureAuthorizedMicrophone() {
        guard !hasAudio, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              let device = AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: device),
              let port = input.ports.first(where: { $0.mediaType == .audio }) else { return }

        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { return }
        session.addInputWithNoConnections(input)
        guard session.canAddOutput(audioOutput) else {
            session.removeInput(input)
            return
        }
        session.addOutputWithNoConnections(audioOutput)
        let connection = AVCaptureConnection(inputPorts: [port], output: audioOutput)
        guard session.canAddConnection(connection) else {
            session.removeOutput(audioOutput)
            session.removeInput(input)
            return
        }
        session.addConnection(connection)
        audioOutput.setSampleBufferDelegate(self, queue: videoQueue)
        hasAudio = true
    }

    // MARK: - Capture Actions

    func toggleRecording() {
        impactFeedback.impactOccurred()
        if recording {
            recording = false
            savingVideo = true
            videoQueue.async { [weak self] in self?.finishRecordingIfNeeded() }
            return
        }

        guard ready, !savingVideo, !preparingRecording else { return }
        preparingRecording = true
        prepareRecordingAudio(generation: startGeneration)
    }

    private func prepareRecordingAudio(generation: Int) {
        guard startGeneration == generation else { return }
        guard ready else {
            preparingRecording = false
            return
        }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning { self.configureAuthorizedMicrophone() }
            let audioEnabled = self.hasAudio && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            self.publish {
                guard $0.startGeneration == generation else { return }
                $0.preparingRecording = false
                guard $0.ready, !$0.savingVideo else { return }
                $0.microphoneUnavailable = !audioEnabled
                $0.beginRecording(audioEnabled: audioEnabled)
            }
        }
    }

    private func beginRecording(audioEnabled: Bool) {
        elapsed = 0
        recording = true
        let specSnapshot = videoSpec
        videoQueue.async { [weak self] in
            guard let self else { return }
            do {
                guard self.session.isRunning else { throw CaptureError("相机尚未运行") }
                let settings: [String: Any]? = audioEnabled ?
                    (self.audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mp4) ?? [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: 48000,
                        AVNumberOfChannelsKey: 1,
                        AVEncoderBitRateKey: 128000
                    ]) : nil
                self.lastElapsedPublishTime = -Double.infinity
                self.recorder = try MovieRecorder(spec: specSnapshot, audioSettings: settings)
            } catch {
                self.recordingFailed(error)
            }
        }
    }

    func takePhoto(aspect: AspectRatioMode) {
        guard ready, !recording else { return }
        impactFeedback.impactOccurred()
        AudioServicesPlaySystemSound(1108)

        let size = FrameCompositor.photoOutputSize(for: videoSpec, aspect: aspect)
        videoQueue.async { [weak self] in
            guard let self else { return }
            guard let back = self.latestBackFrame, let front = self.latestFrontFrame else {
                self.publish { $0.errorMessage = "画面尚未就绪，请稍后再试" }
                return
            }
            let layoutSnapshot = self.currentLayout
            let frontMainSnapshot = self.currentFrontIsMain

            self.photoQueue.async { [weak self] in
                guard let self else { return }
                let composited = self.photoCompositor.composite(
                    back: back,
                    front: front,
                    layout: layoutSnapshot,
                    frontIsMain: frontMainSnapshot,
                    outputSize: size
                )

                if let thumbCG = self.photoCompositor.thumbnail(composited, maxDimension: 180) {
                    let thumbUI = UIImage(cgImage: thumbCG)
                    self.publish { $0.lastThumbnail = thumbUI }
                }

                guard let data = self.photoCompositor.jpeg(composited, quality: 0.92) else {
                    self.publish { $0.errorMessage = "照片编码失败" }
                    return
                }
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("DualCapture-\(UUID().uuidString).jpg")
                do {
                    try data.write(to: url, options: .atomic)
                    self.saveToPhotos(url, isVideo: false)
                } catch {
                    self.publish { $0.errorMessage = error.localizedDescription }
                }
            }
        }
    }

    /// Deletes the recent capture both from Photos library (if saved) and temporary disk storage.
    func deleteRecentCapture(url: URL, completion: @escaping (_ deleted: Bool, _ errorMessage: String?) -> Void) {
        if pendingPhotoSaves.contains(url) {
            pendingDeleteAfterSave[url] = completion
            return
        }
        performDelete(url: url, completion: completion)
    }

    private func performDelete(url: URL, completion: @escaping (_ deleted: Bool, _ errorMessage: String?) -> Void) {
        let localID = assetLocalIdentifiers[url]

        let cleanupLocal: () -> Void = { [weak self] in
            try? FileManager.default.removeItem(at: url)
            guard let self else { return }
            self.assetLocalIdentifiers.removeValue(forKey: url)
            if self.lastExportURL == url {
                self.lastExportURL = nil
                self.lastThumbnail = nil
            }
        }

        guard let localID else {
            cleanupLocal()
            completion(true, nil)
            return
        }

        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil)
        guard assets.count > 0 else {
            cleanupLocal()
            completion(true, nil)
            return
        }

        PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets)
        } completionHandler: { success, error in
            DispatchQueue.main.async {
                if success {
                    cleanupLocal()
                    completion(true, nil)
                } else if let phError = error as? PHPhotosError, phError.code == .userCancelled {
                    // User tapped Cancel on the system delete alert — keep the photo intact.
                    completion(false, nil)
                } else {
                    completion(false, error?.localizedDescription ?? "无法从相册删除该文件")
                }
            }
        }
    }

    // MARK: - AVCapture Sample Buffer Delegate

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        if output === audioOutput {
            if recorder != nil {
                do { try recorder?.appendAudio(sampleBuffer) }
                catch { recordingFailed(error) }
            }
            return
        }

        guard let frame = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        if output === frontOutput {
            if latestFrontFrame == nil {
                StartupDiagnostics.record("frame.front first \(CVPixelBufferGetWidth(frame))x\(CVPixelBufferGetHeight(frame))")
            }
            latestFrontFrame = frame
            latestFrontTime = time
            return
        }

        guard output === backOutput else { return }
        if latestBackFrame == nil {
            StartupDiagnostics.record("frame.back first \(CVPixelBufferGetWidth(frame))x\(CVPixelBufferGetHeight(frame))")
        }
        latestBackFrame = frame
        latestBackTime = time

        guard let activeRecorder = recorder,
              let front = latestFrontFrame,
              time.isNumeric,
              latestFrontTime.isNumeric,
              abs(CMTimeGetSeconds(CMTimeSubtract(time, latestFrontTime))) < 0.25 else {
            return
        }

        let image = videoCompositor.composite(
            back: frame,
            front: front,
            layout: currentLayout,
            frontIsMain: currentFrontIsMain,
            outputSize: activeRecorder.outputSize
        )
        do {
            try activeRecorder.appendVideo(image, at: time, compositor: videoCompositor)
        } catch {
            recordingFailed(error)
            return
        }

        let seconds = CMTimeGetSeconds(time)
        if seconds - lastElapsedPublishTime >= 0.2 {
            lastElapsedPublishTime = seconds
            if let start = activeRecorder.startTime {
                let duration = max(0, CMTimeGetSeconds(CMTimeSubtract(time, start)))
                publish {
                    if $0.recording { $0.elapsed = duration }
                }
            }
        }
    }

    // MARK: - Finalize & Photos

    private func finishRecordingIfNeeded() {
        guard let current = recorder else { return }
        recorder = nil
        publish {
            $0.recording = false
            $0.savingVideo = true
        }
        current.finish { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let url):
                self.generateVideoThumbnail(url)
                self.saveToPhotos(url, isVideo: true)
            case .failure(let error):
                self.videoQueue.async { self.recordingFailed(error) }
            }
        }
    }

    private func generateVideoThumbnail(_ url: URL) {
        photoQueue.async { [weak self] in
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 180, height: 180)
            if let frame = try? generator.copyCGImage(at: .zero, actualTime: nil) {
                let image = UIImage(cgImage: frame)
                self?.publish { $0.lastThumbnail = image }
            }
        }
    }

    private func recordingFailed(_ error: Error) {
        recorder?.cancel()
        recorder = nil
        publish {
            $0.recording = false
            $0.savingVideo = false
            $0.errorMessage = error.localizedDescription
            $0.endBackgroundTask()
        }
    }

    private func saveToPhotos(_ url: URL, isVideo: Bool) {
        publish {
            $0.lastExportURL = url
            $0.pendingPhotoSaves.insert(url)
        }
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { [weak self] authorization in
            guard let self else { return }
            guard authorization == .authorized || authorization == .limited else {
                self.publish {
                    $0.pendingPhotoSaves.remove(url)
                    if isVideo { $0.savingVideo = false }
                    if let deferredDelete = $0.pendingDeleteAfterSave.removeValue(forKey: url) {
                        $0.performDelete(url: url, completion: deferredDelete)
                    } else {
                        $0.errorMessage = "没有相册权限，可通过左下角缩略图分享导出。"
                    }
                    $0.endBackgroundTask()
                }
                return
            }
            var createdID: String?
            PHPhotoLibrary.shared().performChanges {
                let asset = PHAssetCreationRequest.forAsset()
                asset.addResource(with: isVideo ? .video : .photo, fileURL: url, options: nil)
                createdID = asset.placeholderForCreatedAsset?.localIdentifier
            } completionHandler: { success, error in
                self.publish {
                    $0.pendingPhotoSaves.remove(url)
                    if isVideo { $0.savingVideo = false }
                    if success, let createdID {
                        $0.assetLocalIdentifiers[url] = createdID
                    } else if !success {
                        $0.errorMessage = error?.localizedDescription ?? "保存失败，请通过左下角缩略图分享导出"
                    }
                    if let deferredDelete = $0.pendingDeleteAfterSave.removeValue(forKey: url) {
                        $0.performDelete(url: url, completion: deferredDelete)
                    }
                    $0.endBackgroundTask()
                }
            }
        }
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "FinishDualCapture") { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}

enum StartupDiagnostics {
    private static let queue = DispatchQueue(label: "app.dualcapture.diagnostics", qos: .utility)
    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let startedAt = DispatchTime.now()
    private static let maxLogBytes: UInt64 = 256 * 1024

    /// 将启动事件写到 App 沙盒，界面卡住时仍可从设备读取。
    static func record(_ message: String) {
        let startedAt = startedAt
        let elapsedMilliseconds = (DispatchTime.now().uptimeNanoseconds - startedAt.uptimeNanoseconds) / 1_000_000
        let date = Date()
        let thread = Thread.isMainThread ? "main" : "background"
        queue.async {
            let line = "\(formatter.string(from: date)) +\(elapsedMilliseconds)ms [\(thread)] \(message)"
            NSLog("DualCapture %@", line)
            do {
                let fileManager = FileManager.default
                let documents = try fileManager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                let directory = documents.appendingPathComponent("Diagnostics", isDirectory: true)
                let log = directory.appendingPathComponent("startup.log")
                let data = Data((line + "\n").utf8)
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                if !fileManager.fileExists(atPath: log.path) {
                    try data.write(to: log, options: .atomic)
                    return
                }

                let file = try FileHandle(forWritingTo: log)
                defer { try? file.close() }
                let size = try file.seekToEnd()
                if size >= maxLogBytes {
                    try data.write(to: log, options: .atomic)
                } else {
                    try file.write(contentsOf: data)
                }
            } catch {
                NSLog("DualCapture diagnostics write failed: %@", error.localizedDescription)
            }
        }
    }
}
