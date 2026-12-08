import SwiftUI
import UIKit
import AVFoundation
import AVKit

private enum CameraMode: String, CaseIterable {
    case video = "视频"
    case photo = "照片"
}

private enum ActiveCameraSheet: Equatable {
    case none
    case controls
    case format
    case exposure
    case layout
}

private enum FormatResolutionOption: String, CaseIterable, Identifiable {
    case hd720p = "720p"
    case hd1080p = "1080p"
    case uhd4K = "4K"

    var id: String { rawValue }
    var label: String { rawValue.hasSuffix("p") ? String(rawValue.dropLast()) : rawValue }

    func matches(_ spec: VideoSpec) -> Bool {
        spec.resolutionLabel == rawValue
    }
}

private struct RecentCapture: Identifiable {
    let url: URL
    var id: URL { url }
    var isVideo: Bool { url.pathExtension.lowercased() == "mp4" }
}

/// Hosts an AVCaptureVideoPreviewLayer with zero implicit CAAnimation lag during layout.
private struct CameraPreviewLayerView: UIViewRepresentable {
    let layer: AVCaptureVideoPreviewLayer?

    func makeUIView(context: Context) -> LayerHostView {
        let view = LayerHostView()
        view.backgroundColor = .black
        view.previewLayer = layer
        return view
    }

    func updateUIView(_ uiView: LayerHostView, context: Context) {
        if uiView.previewLayer !== layer {
            uiView.previewLayer = layer
        }
    }

    final class LayerHostView: UIView {
        var previewLayer: AVCaptureVideoPreviewLayer? {
            didSet {
                oldValue?.removeFromSuperlayer()
                guard let previewLayer else { return }
                layer.addSublayer(previewLayer)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                previewLayer.frame = bounds
                CATransaction.commit()
                StartupDiagnostics.record("preview.host attached bounds=\(bounds.size)")
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            previewLayer?.frame = bounds
            CATransaction.commit()
        }
    }
}

struct CameraView: View {
    @StateObject private var camera = CameraController()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var modePillNamespace

    @State private var mode: CameraMode = .video
    @State private var photoAspect: AspectRatioMode = .ratio4x3
    @State private var activeSheet: ActiveCameraSheet = .none
    @State private var sheetDragOffset: CGFloat = 0
    @State private var recentMedia: RecentCapture?

    // Viewfinder micro-interaction states
    @State private var shutterFlash = false
    @State private var focusPoint: CGPoint?
    @State private var focusIndicatorOpacity: Double = 0
    @State private var focusIndicatorScale: CGFloat = 1.25
    @State private var pipDragOffset: CGSize = .zero
    @State private var pinchStartZoom: CGFloat = 1.0
    @State private var swapRotation: Double = 0

    // Native iOS Camera semantic colors (OLED Dark Mode)
    private let cameraYellow = Color(red: 1.0, green: 0.839, blue: 0.039) // #FFD60A
    private let recordRed = Color(red: 1.0, green: 0.231, blue: 0.188)    // #FF3B30

    private var activeAspect: AspectRatioMode {
        mode == .video ? .ratio16x9 : photoAspect
    }

    private var sheetTransitionAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.16) : .spring(response: 0.34, dampingFraction: 0.86)
    }

    var body: some View {
        GeometryReader { root in
            let safeTop = root.safeAreaInsets.top
            let safeBottom = root.safeAreaInsets.bottom
            let fullWidth = root.size.width
            let fullHeight = root.size.height + safeTop + safeBottom

            let bottomDockHeight: CGFloat = 78
            let bottomAreaTotal = bottomDockHeight + max(safeBottom, 12)
            let viewportHeight = max(240, fullHeight - safeTop - bottomAreaTotal)

            let isFullViewport = activeAspect == .ratio16x9
            let viewfinderSize: CGSize = isFullViewport
                ? CGSize(width: fullWidth, height: viewportHeight)
                : CGSize(width: fullWidth, height: min(fullWidth * 4.0 / 3.0, viewportHeight))

            let viewfinderTopY: CGFloat = {
                if isFullViewport { return safeTop }
                let extra = max(0, viewportHeight - viewfinderSize.height)
                return safeTop + extra * 0.42
            }()

            ZStack(alignment: .top) {
                Color.black.ignoresSafeArea()

                // 1. Live Dual-Camera Viewfinder cleanly framed between top black band and bottom black dock.
                dualViewfinder(
                    size: viewfinderSize,
                    safeTopInset: 54,
                    safeBottomInset: isFullViewport ? 148 : 16
                )
                .frame(width: viewfinderSize.width, height: viewfinderSize.height)
                .position(x: fullWidth / 2, y: viewfinderTopY + viewfinderSize.height / 2)
                .animation(sheetTransitionAnimation, value: isFullViewport)

                // Subtle top & bottom readability gradients over viewfinder (matching native iOS 26)
                VStack(spacing: 0) {
                    LinearGradient(
                        colors: [Color.black.opacity(0.42), Color.black.opacity(0.0)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 76)
                    Spacer()
                    LinearGradient(
                        colors: [Color.black.opacity(0.0), Color.black.opacity(0.48)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 156)
                }
                .frame(width: fullWidth, height: viewportHeight)
                .position(x: fullWidth / 2, y: safeTop + viewportHeight / 2)
                .allowsHitTesting(false)

                // 2. Top Floating Indicators inside Viewfinder (Flash + 4K/60 or Recording Timer)
                topStatusOverlay
                    .padding(.top, safeTop + 10)
                    .frame(width: fullWidth)

                // 3. Viewfinder Bottom Controls (Zoom Selector + Shutter + 6-dot Controls Button)
                VStack(spacing: 0) {
                    Spacer(minLength: 0)

                    // Zoom & Shutter sit inside the lower viewfinder just like Screenshot 2
                    VStack(spacing: 16) {
                        zoomControlBar
                            .disabled(!camera.ready || camera.savingVideo)

                        shutterRow
                    }
                    .padding(.bottom, 16)
                    .opacity(activeSheet == .controls ? 0 : 1)
                    .animation(.easeInOut(duration: 0.18), value: activeSheet)

                    // 4. Bottom Black Dock Bar (Circular Thumbnail + Liquid Glass Mode Pill + Circular Flip)
                    bottomDockBar
                        .frame(height: bottomDockHeight)
                        .padding(.bottom, max(safeBottom, 12))
                        .opacity(activeSheet == .none ? 1 : 0)
                        .allowsHitTesting(activeSheet == .none)
                        .animation(.easeInOut(duration: 0.18), value: activeSheet)
                }
                .frame(width: fullWidth, height: fullHeight)

                // 5. Dismiss Tap Scrim + Floating Liquid Glass Sheet (Screenshots 1 & 3)
                if activeSheet != .none {
                    Color.black.opacity(0.001)
                        .ignoresSafeArea()
                        .onTapGesture {
                            dismissSheet()
                        }

                    VStack {
                        Spacer(minLength: 0)
                        floatingSheetContent
                            .padding(.horizontal, 10)
                            .padding(.bottom, max(safeBottom, 10))
                            .offset(y: max(0, sheetDragOffset))
                            .gesture(sheetDismissDragGesture)
                    }
                    .frame(width: fullWidth, height: fullHeight)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .move(edge: .bottom).combined(with: .opacity)
                    )
                    .zIndex(20)
                }
            }
            .ignoresSafeArea()
        }
        .foregroundStyle(.white)
        .statusBarHidden(true)
        .buttonStyle(.plain)
        .onAppear {
            StartupDiagnostics.record("view.appear scene=\(scenePhase)")
            if scenePhase == .active && recentMedia == nil {
                camera.start()
            }
        }
        .onDisappear { camera.stop() }
        .onChange(of: scenePhase) { phase in
            StartupDiagnostics.record("view.scene phase=\(phase)")
            if phase == .active && recentMedia == nil { camera.start() }
            if phase == .background { camera.stop() }
        }
        .onChange(of: camera.recording) { isRecording in
            if isRecording && activeSheet != .none {
                dismissSheet()
            }
        }
        .sheet(item: $recentMedia, onDismiss: {
            if scenePhase == .active { camera.start() }
        }) { capture in
            RecentCaptureView(capture: capture) { completion in
                camera.deleteRecentCapture(url: capture.url, completion: completion)
            }
            .preferredColorScheme(.dark)
        }
        .alert("提示", isPresented: Binding(
            get: { camera.errorMessage != nil },
            set: { if !$0 { camera.errorMessage = nil } }
        )) {
            Button("确定", role: .cancel) { camera.errorMessage = nil }
        } message: {
            Text(camera.errorMessage ?? "")
        }
    }

    // MARK: - Top Minimalist Indicators (Matching Native iOS 26)

    private var topStatusOverlay: some View {
        ZStack {
            if camera.recording {
                Text(timeLabel)
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(recordRed, in: Capsule())
                    .accessibilityLabel("录像时长 \(timeLabel)")
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
            } else {
                HStack(spacing: 18) {
                    Button {
                        camera.toggleTorch()
                    } label: {
                        Image(systemName: camera.torchOn ? "bolt.fill" : "bolt.slash")
                            .font(.system(size: 16.5, weight: .medium))
                            .foregroundStyle(camera.torchOn ? cameraYellow : .white)
                            .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(camera.torchOn ? "关闭补光灯" : "开启补光灯")
                    .disabled(!camera.ready)

                    if mode == .video {
                        Button {
                            toggleSheet(.format)
                        } label: {
                            Text(formatBadgeText)
                                .font(.system(size: 13.5, weight: .medium, design: .rounded))
                                .monospacedDigit()
                                .lineLimit(1)
                                .foregroundStyle(activeSheet == .format ? cameraYellow : .white)
                                .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("视频格式，当前 \(camera.videoSpec.menuTitle)")
                        .disabled(!camera.ready || camera.savingVideo)

                        if camera.ready && camera.microphoneUnavailable {
                            Image(systemName: "mic.slash")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.white.opacity(0.85))
                                .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                                .accessibilityLabel("无麦克风音频")
                        }
                    } else {
                        Button {
                            withAnimation(sheetTransitionAnimation) {
                                photoAspect = (photoAspect == .ratio4x3) ? .ratio16x9 : .ratio4x3
                            }
                        } label: {
                            Text(photoAspect.rawValue)
                                .font(.system(size: 13.5, weight: .medium, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("画面比例，当前 \(photoAspect.rawValue)")
                    }
                }
            }
        }
        .animation(.easeInOut(duration: 0.18), value: camera.recording)
    }

    private var formatBadgeText: String {
        let resolution = camera.videoSpec.resolutionLabel
        let label = FormatResolutionOption(rawValue: resolution)?.label ?? resolution
        return "\(label) * \(camera.videoSpec.fps)"
    }

    // MARK: - Viewfinder Zoom Selector (Floating Numbers + Active Dark Glass Circle)

    private func formatZoomLabel(_ value: CGFloat, selected: Bool) -> String {
        if abs(value - 0.5) < 0.05 {
            return selected ? ".5×" : ".5"
        }
        if abs(value - round(value)) < 0.05 {
            let i = Int(round(value))
            return selected ? "\(i)×" : "\(i)"
        }
        return String(format: selected ? "%.1f×" : "%.1f", value)
    }

    private var zoomControlBar: some View {
        let presets = camera.zoomPresets
        let activePreset = presets.min(by: { abs($0 - camera.zoom) < abs($1 - camera.zoom) })
        let showActiveDisc = activeSheet == .none

        return HStack(spacing: 12) {
            ForEach(presets, id: \.self) { value in
                let isSelected = activePreset == value
                let displayValue = isSelected ? camera.zoom : value
                Button {
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.8)) {
                        camera.updateZoom(value)
                        pinchStartZoom = value
                    }
                } label: {
                    Text(formatZoomLabel(displayValue, selected: isSelected))
                        .font(.system(size: isSelected ? 13 : 12.5, weight: isSelected ? .semibold : .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? cameraYellow : .white)
                        .shadow(color: .black.opacity(0.6), radius: 2.5, y: 1)
                        .frame(width: 36, height: 36)
                        .background {
                            if isSelected && showActiveDisc {
                                LiquidGlassCircle(darkness: 0.52)
                            }
                        }
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Circle())
                }
                .accessibilityLabel("\(formatZoomLabel(value, selected: true)) 变焦")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .frame(height: 44)
    }

    // MARK: - Shutter Row (Shutter Centered + 6-Dot Controls Button on Right)

    private var shutterRow: some View {
        ZStack {
            shutterButton

            if !camera.recording {
                HStack {
                    Spacer()
                    Button {
                        toggleSheet(.controls)
                    } label: {
                        ControlsGridGlyph()
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(LiquidGlassCircle(darkness: 0.46))
                            .frame(width: 48, height: 48)
                            .contentShape(Circle())
                    }
                    .accessibilityLabel("更多拍摄控制")
                    .disabled(!camera.ready || camera.savingVideo)
                    .opacity(camera.ready && !camera.savingVideo ? 1 : 0.45)
                }
                .padding(.horizontal, 24)
                .opacity(activeSheet == .none ? 1 : 0)
                .allowsHitTesting(activeSheet == .none)
            }
        }
        .frame(height: 78)
    }

    private var shutterButton: some View {
        let disabled = camera.preparingRecording || camera.savingVideo || (!camera.ready && !camera.recording)
        return Button {
            if activeSheet != .none {
                dismissSheet()
            }
            if mode == .video {
                camera.toggleRecording()
            } else {
                triggerShutterFlash()
                camera.takePhoto(aspect: activeAspect)
            }
        } label: {
            ZStack {
                if mode == .video {
                    // Native iOS 26 dark frosted outer ring around red record circle
                    Circle()
                        .fill(Color.black.opacity(0.42))
                        .overlay(
                            Circle()
                                .strokeBorder(
                                    LinearGradient(
                                        colors: [Color.white.opacity(0.32), Color.white.opacity(0.12)],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    ),
                                    lineWidth: 1.5
                                )
                        )
                        .frame(width: 74, height: 74)
                } else {
                    Circle()
                        .strokeBorder(.white, lineWidth: 3.5)
                        .frame(width: 74, height: 74)
                }

                if camera.preparingRecording || camera.savingVideo {
                    ProgressView()
                        .tint(.white)
                } else {
                    RoundedRectangle(cornerRadius: camera.recording ? 7 : 31, style: .continuous)
                        .fill(mode == .video ? recordRed : .white)
                        .frame(
                            width: camera.recording ? 28 : 60,
                            height: camera.recording ? 28 : 60
                        )
                }
            }
            .animation(.spring(response: 0.22, dampingFraction: 0.78), value: camera.recording)
            .animation(.easeInOut(duration: 0.16), value: mode)
            .frame(width: 78, height: 78)
        }
        .buttonStyle(ShutterPressStyle())
        .accessibilityLabel(mode == .photo ? "拍照" : (camera.recording ? "停止录像" : "开始录像"))
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }

    // MARK: - Bottom Black Dock Bar (Matching Screenshot 2)

    private var bottomDockBar: some View {
        HStack {
            thumbnailButton

            Spacer(minLength: 12)

            modeSelectorCapsule
                .disabled(camera.preparingRecording || camera.recording || camera.savingVideo)
                .opacity(camera.recording ? 0.35 : 1)

            Spacer(minLength: 12)

            Button {
                swapCameras()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(.white)
                    .rotationEffect(.degrees(swapRotation))
                    .frame(width: 46, height: 46)
                    .background(LiquidGlassCircle(darkness: 0.52))
            }
            .accessibilityLabel("交换前后摄像头主画面")
            .disabled(!camera.ready || camera.savingVideo)
            .opacity(camera.ready && !camera.savingVideo ? 1 : 0.45)
        }
        .padding(.horizontal, 22)
    }

    private var modeSelectorCapsule: some View {
        HStack(spacing: 4) {
            ForEach(CameraMode.allCases, id: \.self) { item in
                let isSelected = mode == item
                Button {
                    guard mode != item else { return }
                    withAnimation(sheetTransitionAnimation) {
                        mode = item
                    }
                } label: {
                    Text(item.rawValue)
                        .font(.system(size: 14, weight: .semibold))
                        .tracking(1.0)
                        .foregroundStyle(isSelected ? cameraYellow : .white.opacity(0.82))
                        .frame(minWidth: 74, minHeight: 38)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(Color.white.opacity(0.14))
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(
                                                LinearGradient(
                                                    colors: [Color.white.opacity(0.32), Color.white.opacity(0.08)],
                                                    startPoint: .top,
                                                    endPoint: .bottom
                                                ),
                                                lineWidth: 0.75
                                            )
                                    )
                                    .matchedGeometryEffect(id: "modeActivePill", in: modePillNamespace)
                            }
                        }
                        .contentShape(Capsule())
                }
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(4)
        .background {
            LiquidGlassCapsule(darkness: 0.65)
        }
        .gesture(
            DragGesture(minimumDistance: 18).onEnded { drag in
                guard !camera.preparingRecording, !camera.recording, !camera.savingVideo else { return }
                withAnimation(sheetTransitionAnimation) {
                    if drag.translation.width < -18 { mode = .photo }
                    else if drag.translation.width > 18 { mode = .video }
                }
            }
        )
    }

    private var thumbnailButton: some View {
        Button {
            guard let url = camera.lastExportURL else { return }
            camera.stop()
            recentMedia = RecentCapture(url: url)
        } label: {
            ZStack {
                Circle()
                    .fill(Color.white.opacity(0.12))
                if let thumbnail = camera.lastThumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 46, height: 46)
                        .clipped()
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 18, weight: .light))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .frame(width: 46, height: 46)
            .clipShape(Circle())
            .overlay(
                Circle()
                    .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.75)
            )
        }
        .accessibilityLabel("查看最近拍摄")
        .disabled(camera.lastExportURL == nil || camera.recording || camera.savingVideo)
    }

    // MARK: - Floating Liquid Glass Sheets (Matching Screenshots 1 & 3)

    @ViewBuilder
    private var floatingSheetContent: some View {
        switch activeSheet {
        case .none:
            EmptyView()
        case .controls:
            controlsDrawerSheet
        case .format:
            formatSelectionSheet
        case .exposure:
            exposureSheet
        case .layout:
            layoutSelectionSheet
        }
    }

    /// Screenshot 3: Floating Liquid Glass Controls Drawer
    private var controlsDrawerSheet: some View {
        VStack(spacing: 22) {
            Capsule()
                .fill(Color.white.opacity(0.42))
                .frame(width: 36, height: 4)
                .padding(.top, 10)

            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 3),
                spacing: 22
            ) {
                controlCircleItem(
                    title: "闪光灯",
                    isActive: camera.torchOn
                ) {
                    Image(systemName: camera.torchOn ? "bolt.fill" : "bolt.slash")
                        .font(.system(size: 22, weight: .medium))
                } action: {
                    camera.toggleTorch()
                }

                controlCircleItem(
                    title: "曝光",
                    isActive: abs(camera.exposureBias) > 0.05
                ) {
                    if abs(camera.exposureBias) > 0.05 {
                        VStack(spacing: 0) {
                            Image(systemName: "plusminus")
                                .font(.system(size: 16, weight: .medium))
                            Text(String(format: "%+.1f", camera.exposureBias))
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                        }
                    } else {
                        Image(systemName: "plusminus")
                            .font(.system(size: 22, weight: .medium))
                    }
                } action: {
                    switchSheet(to: .exposure)
                }

                controlCircleItem(
                    title: camera.layout == .split ? "上下分屏" : "画中画",
                    isActive: camera.layout == .split
                ) {
                    Image(systemName: camera.layout == .split ? "rectangle.split.1x2" : "rectangle.on.rectangle")
                        .font(.system(size: 21, weight: .medium))
                } action: {
                    switchSheet(to: .layout)
                }
            }
            .padding(.horizontal, 14)

            // Second row centered (matching Screenshot 3's centered 4K 60 / FORMAT button)
            if mode == .video {
                controlCircleItem(
                    title: "格式",
                    isActive: false
                ) {
                    Text(formatBadgeText)
                        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .padding(.horizontal, 4)
                } action: {
                    switchSheet(to: .format)
                }
            } else {
                controlCircleItem(
                    title: "画面比例",
                    isActive: photoAspect == .ratio16x9
                ) {
                    Text(photoAspect.rawValue)
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                } action: {
                    withAnimation(sheetTransitionAnimation) {
                        photoAspect = (photoAspect == .ratio4x3) ? .ratio16x9 : .ratio4x3
                    }
                }
            }
        }
        .padding(.bottom, 26)
        .frame(maxWidth: .infinity)
        .background(LiquidGlassSheetBackground(cornerRadius: 36))
    }

    private func controlCircleItem<Icon: View>(
        title: String,
        isActive: Bool,
        @ViewBuilder icon: () -> Icon,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                icon()
                    .foregroundStyle(isActive ? cameraYellow : .white)
                    .frame(width: 62, height: 62)
                    .background(
                        Circle()
                            .fill(isActive ? Color.white.opacity(0.18) : Color.black.opacity(0.36))
                            .overlay(
                                Circle()
                                    .strokeBorder(
                                        isActive ? cameraYellow.opacity(0.45) : Color.white.opacity(0.14),
                                        lineWidth: 0.75
                                    )
                            )
                    )
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .tracking(0.6)
                    .foregroundStyle(isActive ? cameraYellow : .white.opacity(0.9))
                    .lineLimit(1)
            }
            .frame(minWidth: 74, minHeight: 84)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    /// Screenshot 1: Floating Liquid Glass FORMAT Sheet
    private var formatSelectionSheet: some View {
        let currentSpec = camera.videoSpec
        let supportedSpecs = camera.supportedVideoSpecs
        let specsForSelectedResolution = supportedSpecs.filter { $0.resolutionLabel == currentSpec.resolutionLabel }
        let fpsOptions: [Int32] = [24, 30, 60, 120]

        return VStack(spacing: 22) {
            sheetHeader(title: "格式")

            VStack(alignment: .leading, spacing: 20) {
                // Resolution Row
                HStack(spacing: 18) {
                    Text("分辨率")
                        .font(.system(size: 11.5, weight: .medium))
                        .tracking(0.8)
                        .foregroundStyle(.white.opacity(0.58))
                        .frame(width: 64, alignment: .trailing)

                    HStack(spacing: 12) {
                        ForEach(FormatResolutionOption.allCases) { option in
                            let isSelected = option.matches(currentSpec)
                            let available = supportedSpecs.contains(where: option.matches)
                            Button {
                                selectResolution(option)
                            } label: {
                                formatOptionLabel(text: option.label, selected: isSelected, enabled: available)
                            }
                            .disabled(!available)
                            .accessibilityLabel("\(option.rawValue) 分辨率")
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    Spacer(minLength: 0)
                }

                // Frame Rate Row
                HStack(spacing: 18) {
                    Text("帧率")
                        .font(.system(size: 11.5, weight: .medium))
                        .tracking(0.8)
                        .foregroundStyle(.white.opacity(0.58))
                        .frame(width: 64, alignment: .trailing)

                    HStack(spacing: 8) {
                        ForEach(fpsOptions, id: \.self) { fps in
                            let isSelected = currentSpec.fps == fps
                            let targetSpec = specsForSelectedResolution.first { $0.fps == fps }
                            let available = targetSpec != nil
                            Button {
                                if let targetSpec {
                                    camera.updateVideoSpec(targetSpec)
                                }
                            } label: {
                                formatOptionLabel(text: "\(fps)", selected: isSelected, enabled: available)
                            }
                            .disabled(!available)
                            .accessibilityLabel("\(fps) 帧每秒")
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .padding(.top, 14)
        .frame(maxWidth: .infinity)
        .background(LiquidGlassSheetBackground(cornerRadius: 36))
    }

    private func formatOptionLabel(text: String, selected: Bool, enabled: Bool) -> some View {
        HStack(spacing: 5) {
            if selected {
                Circle()
                    .fill(cameraYellow)
                    .frame(width: 5.5, height: 5.5)
            }
            Text(text)
                .font(.system(size: 16, weight: selected ? .semibold : .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(
                    selected ? cameraYellow : (enabled ? .white : .white.opacity(0.26))
                )
        }
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }

    private func selectResolution(_ option: FormatResolutionOption) {
        let specs = camera.supportedVideoSpecs.filter(option.matches)
        let preferredSpec = specs.first { $0.fps == camera.videoSpec.fps }
            ?? specs.first { $0.fps == 30 }
            ?? specs.first
        if let preferredSpec {
            camera.updateVideoSpec(preferredSpec)
        }
    }

    /// Floating Liquid Glass Exposure Sheet
    private var exposureSheet: some View {
        VStack(spacing: 18) {
            sheetHeader(title: "曝光") {
                Button {
                    camera.updateExposureBias(0)
                } label: {
                    Text(String(format: "%+.1f EV", camera.exposureBias))
                        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(abs(camera.exposureBias) > 0.05 ? cameraYellow : .white.opacity(0.75))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.12), in: Capsule())
                }
                .accessibilityLabel("重置曝光")
            }

            VStack(spacing: 10) {
                Slider(
                    value: Binding(
                        get: { Double(camera.exposureBias) },
                        set: { camera.updateExposureBias(Float($0)) }
                    ),
                    in: -2.0...2.0,
                    step: 0.1
                )
                .tint(cameraYellow)

                HStack {
                    Text("-2.0")
                    Spacer()
                    Text("0")
                    Spacer()
                    Text("+2.0")
                }
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.55))
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 22)
        }
        .padding(.top, 14)
        .frame(maxWidth: .infinity)
        .background(LiquidGlassSheetBackground(cornerRadius: 36))
    }

    /// Floating Liquid Glass Dual-Camera Layout Sheet
    private var layoutSelectionSheet: some View {
        VStack(spacing: 20) {
            sheetHeader(title: "双摄布局")

            HStack(spacing: 10) {
                ForEach(CaptureLayout.allCases) { layout in
                    let isSelected = camera.layout == layout
                    Button {
                        withAnimation(sheetTransitionAnimation) {
                            camera.updateLayout(layout, frontIsMain: camera.frontIsMain)
                        }
                    } label: {
                        VStack(spacing: 8) {
                            LayoutMiniIcon(layout: layout, active: isSelected, accent: cameraYellow)
                                .frame(width: 44, height: 54)
                            Text(shortLayoutName(layout))
                                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? cameraYellow : .white.opacity(0.82))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(isSelected ? Color.white.opacity(0.14) : Color.clear)
                        )
                    }
                    .accessibilityLabel(layout.title)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 22)
        }
        .padding(.top, 14)
        .frame(maxWidth: .infinity)
        .background(LiquidGlassSheetBackground(cornerRadius: 36))
    }

    private func shortLayoutName(_ layout: CaptureLayout) -> String {
        switch layout {
        case .topRight: return "右上"
        case .topLeft: return "左上"
        case .bottomRight: return "右下"
        case .bottomLeft: return "左下"
        case .split: return "分屏"
        }
    }

    private func sheetHeader<Trailing: View>(
        title: String,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) -> some View {
        ZStack {
            Text(title)
                .font(.system(size: 13.5, weight: .semibold))
                .tracking(1.2)
                .foregroundStyle(.white.opacity(0.95))

            HStack {
                Button {
                    dismissSheet()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(Color.white.opacity(0.14), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .accessibilityLabel("关闭")

                Spacer()

                trailing()
            }
            .padding(.horizontal, 12)
        }
        .frame(height: 36)
    }

    private func toggleSheet(_ target: ActiveCameraSheet) {
        withAnimation(sheetTransitionAnimation) {
            sheetDragOffset = 0
            activeSheet = (activeSheet == target) ? .none : target
        }
    }

    private func switchSheet(to target: ActiveCameraSheet) {
        withAnimation(sheetTransitionAnimation) {
            sheetDragOffset = 0
            activeSheet = target
        }
    }

    private func dismissSheet() {
        withAnimation(sheetTransitionAnimation) {
            sheetDragOffset = 0
            activeSheet = .none
        }
    }

    private var sheetDismissDragGesture: some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                if value.translation.height > 0 {
                    sheetDragOffset = value.translation.height
                }
            }
            .onEnded { value in
                if value.predictedEndTranslation.height > 80 || value.translation.height > 60 {
                    dismissSheet()
                } else {
                    withAnimation(sheetTransitionAnimation) {
                        sheetDragOffset = 0
                    }
                }
            }
    }

    // MARK: - Dual Viewfinder

    private func dualViewfinder(
        size: CGSize,
        safeTopInset: CGFloat,
        safeBottomInset: CGFloat
    ) -> some View {
        let pipWidth = round(size.width * 0.285)
        let pipHeight = round(pipWidth * 4.0 / 3.0)
        let pipCornerRadius: CGFloat = 18
        let pipMarginX: CGFloat = 14

        let minCenterX = pipMarginX + pipWidth / 2
        let maxCenterX = size.width - pipMarginX - pipWidth / 2
        let minCenterY = safeTopInset + pipHeight / 2
        let maxCenterY = max(minCenterY, size.height - safeBottomInset - pipHeight / 2)

        func pipCenter(for layout: CaptureLayout) -> CGPoint {
            let x = (layout == .topLeft || layout == .bottomLeft) ? minCenterX : maxCenterX
            let y = (layout == .topLeft || layout == .topRight) ? minCenterY : maxCenterY
            return CGPoint(x: x, y: y)
        }

        let isSplit = camera.layout == .split
        let backIsMain = !camera.frontIsMain

        return ZStack {
            Color.black

            CameraPreviewLayerView(layer: camera.previewLayers?.back)
                .frame(
                    width: isSplit ? size.width : (backIsMain ? size.width : pipWidth),
                    height: isSplit ? size.height / 2 : (backIsMain ? size.height : pipHeight)
                )
                .clipShape(
                    RoundedRectangle(
                        cornerRadius: (!isSplit && !backIsMain) ? pipCornerRadius : 0,
                        style: .continuous
                    )
                )
                .overlay {
                    if !isSplit && !backIsMain {
                        RoundedRectangle(cornerRadius: pipCornerRadius, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75)
                    }
                }
                .shadow(
                    color: (!isSplit && !backIsMain) ? .black.opacity(0.45) : .clear,
                    radius: 12, x: 0, y: 4
                )
                .position(
                    x: isSplit ? size.width / 2 : (backIsMain ? size.width / 2 : pipCenter(for: camera.layout).x + pipDragOffset.width),
                    y: isSplit ? (backIsMain ? size.height * 0.25 : size.height * 0.75) : (backIsMain ? size.height / 2 : pipCenter(for: camera.layout).y + pipDragOffset.height)
                )
                .zIndex(backIsMain ? 1 : 2)
                .allowsHitTesting(!isSplit && !backIsMain)
                .onTapGesture {
                    if !isSplit && !backIsMain { swapCameras() }
                }
                .gesture(pipDragGesture(
                    enabled: !isSplit && !backIsMain,
                    baseCenter: pipCenter(for: camera.layout),
                    midX: size.width / 2,
                    midY: (minCenterY + maxCenterY) / 2
                ))

            CameraPreviewLayerView(layer: camera.previewLayers?.front)
                .frame(
                    width: isSplit ? size.width : (backIsMain ? pipWidth : size.width),
                    height: isSplit ? size.height / 2 : (backIsMain ? pipHeight : size.height)
                )
                .clipShape(
                    RoundedRectangle(
                        cornerRadius: (!isSplit && backIsMain) ? pipCornerRadius : 0,
                        style: .continuous
                    )
                )
                .overlay {
                    if !isSplit && backIsMain {
                        RoundedRectangle(cornerRadius: pipCornerRadius, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75)
                    }
                }
                .shadow(
                    color: (!isSplit && backIsMain) ? .black.opacity(0.45) : .clear,
                    radius: 12, x: 0, y: 4
                )
                .position(
                    x: isSplit ? size.width / 2 : (backIsMain ? pipCenter(for: camera.layout).x + pipDragOffset.width : size.width / 2),
                    y: isSplit ? (backIsMain ? size.height * 0.75 : size.height * 0.25) : (backIsMain ? pipCenter(for: camera.layout).y + pipDragOffset.height : size.height / 2)
                )
                .opacity(camera.ready ? 1 : 0)
                .zIndex(backIsMain ? 2 : 1)
                .allowsHitTesting(camera.ready && !isSplit && backIsMain)
                .onTapGesture {
                    if !isSplit && backIsMain { swapCameras() }
                }
                .gesture(pipDragGesture(
                    enabled: !isSplit && backIsMain,
                    baseCenter: pipCenter(for: camera.layout),
                    midX: size.width / 2,
                    midY: (minCenterY + maxCenterY) / 2
                ))

            if isSplit {
                Rectangle()
                    .fill(Color.black.opacity(0.6))
                    .frame(height: 1)
                    .position(x: size.width / 2, y: size.height / 2)
                    .zIndex(3)
                    .allowsHitTesting(false)
            }

            if let pt = focusPoint {
                FocusReticleView(color: cameraYellow)
                    .position(pt)
                    .scaleEffect(focusIndicatorScale)
                    .opacity(focusIndicatorOpacity)
                    .zIndex(4)
                    .allowsHitTesting(false)
            }

            if shutterFlash {
                Color.black.opacity(0.65)
                    .zIndex(5)
                    .allowsHitTesting(false)
            }

            if camera.startupFailed {
                notReadyPlaceholder
                    .zIndex(6)
            } else if camera.starting {
                ProgressView()
                    .tint(.white)
                    .accessibilityLabel("正在启动相机")
                    .allowsHitTesting(false)
                    .zIndex(6)
            }
        }
        .clipped()
        .contentShape(Rectangle())
        .onTapGesture { location in
            if activeSheet != .none {
                dismissSheet()
                return
            }
            guard camera.ready, let previews = camera.previewLayers else { return }
            let layer = camera.frontIsMain ? previews.front : previews.back
            camera.focus(at: location, in: layer, isFront: camera.frontIsMain)
            showFocusReticle(at: location)
        }
        .gesture(
            MagnificationGesture()
                .onChanged { scale in
                    guard camera.ready else { return }
                    camera.updateZoom(pinchStartZoom * scale)
                }
                .onEnded { _ in
                    pinchStartZoom = camera.zoom
                }
        )
        .onAppear { pinchStartZoom = camera.zoom }
    }

    private func pipDragGesture(
        enabled: Bool,
        baseCenter: CGPoint,
        midX: CGFloat,
        midY: CGFloat
    ) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                guard enabled else { return }
                pipDragOffset = value.translation
            }
            .onEnded { value in
                guard enabled else { return }
                let endX = baseCenter.x + value.predictedEndTranslation.width
                let endY = baseCenter.y + value.predictedEndTranslation.height
                let target: CaptureLayout
                switch (endX < midX, endY < midY) {
                case (true, true):   target = .topLeft
                case (false, true):  target = .topRight
                case (true, false):  target = .bottomLeft
                case (false, false): target = .bottomRight
                }
                withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) {
                    pipDragOffset = .zero
                    camera.updateLayout(target, frontIsMain: camera.frontIsMain)
                }
            }
    }

    private func swapCameras() {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            swapRotation += 180
            camera.updateLayout(camera.layout, frontIsMain: !camera.frontIsMain)
        }
    }

    private func showFocusReticle(at point: CGPoint) {
        focusPoint = point
        focusIndicatorScale = 1.28
        focusIndicatorOpacity = 1.0
        withAnimation(.spring(response: 0.22, dampingFraction: 0.72)) {
            focusIndicatorScale = 1.0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) {
            withAnimation(.easeOut(duration: 0.28)) {
                focusIndicatorOpacity = 0.0
            }
        }
    }

    private func triggerShutterFlash() {
        shutterFlash = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            withAnimation(.easeOut(duration: 0.1)) {
                shutterFlash = false
            }
        }
    }

    private var notReadyPlaceholder: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.on.rectangle")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.white.opacity(0.75))
            Text(camera.status)
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button("重新连接") { camera.start() }
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Color.white.opacity(0.16), in: Capsule())
                Button("系统设置") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.75))
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
        .padding(24)
        .background(Color.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private var timeLabel: String {
        let seconds = camera.recording ? max(0, Int(camera.elapsed)) : 0
        return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }
}

// MARK: - Native iOS 26 Liquid Glass Materials & Glyphs

private struct LiquidGlassSheetBackground: View {
    let cornerRadius: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            shape
                .fill(Color.black.opacity(0.32))
                .glassEffect(.regular.tint(Color.black.opacity(0.28)), in: shape)
                .shadow(color: .black.opacity(0.42), radius: 24, y: 8)
        } else {
            ZStack {
                shape.fill(.ultraThinMaterial)
                shape.fill(Color.black.opacity(0.46))
            }
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.42),
                            Color.white.opacity(0.10),
                            Color.white.opacity(0.06),
                            Color.white.opacity(0.24)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.9
                )
            )
            .shadow(color: .black.opacity(0.45), radius: 24, y: 8)
        }
    }
}

private struct LiquidGlassCircle: View {
    var darkness: Double = 0.48

    var body: some View {
        if #available(iOS 26.0, *) {
            Circle()
                .fill(Color.black.opacity(darkness * 0.6))
                .glassEffect(.regular.tint(Color.black.opacity(0.22)), in: Circle())
        } else {
            ZStack {
                Circle().fill(.ultraThinMaterial)
                Circle().fill(Color.black.opacity(darkness))
            }
            .overlay(
                Circle()
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.30), Color.white.opacity(0.08)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.75
                    )
            )
        }
    }
}

private struct LiquidGlassCapsule: View {
    var darkness: Double = 0.62

    var body: some View {
        if #available(iOS 26.0, *) {
            Capsule()
                .fill(Color.black.opacity(darkness * 0.6))
                .glassEffect(.regular.tint(Color.black.opacity(0.26)), in: Capsule())
        } else {
            ZStack {
                Capsule().fill(.ultraThinMaterial)
                Capsule().fill(Color.black.opacity(darkness))
            }
            .overlay(
                Capsule()
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.26), Color.white.opacity(0.06)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
            )
        }
    }
}

/// 6-dot grid glyph matching native iOS 26 Camera controls drawer button.
private struct ControlsGridGlyph: View {
    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                Circle().frame(width: 4, height: 4)
                Circle().frame(width: 4, height: 4)
                Circle().frame(width: 4, height: 4)
            }
            HStack(spacing: 4) {
                Circle().frame(width: 4, height: 4)
                Circle().frame(width: 4, height: 4)
                Circle().frame(width: 4, height: 4)
            }
        }
    }
}

/// Minimal geometric preview icon for each dual-camera layout option.
private struct LayoutMiniIcon: View {
    let layout: CaptureLayout
    let active: Bool
    let accent: Color

    var body: some View {
        let strokeColor = active ? accent : Color.white.opacity(0.78)
        let pipFill = active ? accent.opacity(0.85) : Color.white.opacity(0.75)

        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(strokeColor, lineWidth: 1.5)

            if layout == .split {
                Rectangle()
                    .fill(strokeColor)
                    .frame(height: 1.5)
            } else {
                GeometryReader { geo in
                    let pipW = geo.size.width * 0.36
                    let pipH = geo.size.height * 0.34
                    let pad: CGFloat = 5
                    let x: CGFloat = (layout == .topLeft || layout == .bottomLeft)
                        ? pad + pipW / 2
                        : geo.size.width - pad - pipW / 2
                    let y: CGFloat = (layout == .topLeft || layout == .topRight)
                        ? pad + pipH / 2
                        : geo.size.height - pad - pipH / 2

                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(pipFill)
                        .frame(width: pipW, height: pipH)
                        .position(x: x, y: y)
                }
            }
        }
    }
}

// MARK: - Supporting Views

private struct ShutterPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.91 : 1.0)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

private struct FocusReticleView: View {
    let color: Color
    var body: some View {
        ZStack {
            Rectangle()
                .strokeBorder(color, lineWidth: 1.5)
                .frame(width: 74, height: 74)
            VStack {
                Rectangle().fill(color).frame(width: 1.5, height: 6)
                Spacer()
                Rectangle().fill(color).frame(width: 1.5, height: 6)
            }
            .frame(height: 74)
            HStack {
                Rectangle().fill(color).frame(width: 6, height: 1.5)
                Spacer()
                Rectangle().fill(color).frame(width: 6, height: 1.5)
            }
            .frame(width: 74)
        }
    }
}

private struct RecentCaptureView: View {
    let capture: RecentCapture
    let onDelete: (@escaping (_ deleted: Bool, _ errorMessage: String?) -> Void) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var deleting = false
    @State private var deleteError: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                if capture.isVideo {
                    if let player {
                        VideoPlayer(player: player)
                            .ignoresSafeArea(edges: .horizontal)
                    } else {
                        ProgressView()
                            .tint(.white)
                    }
                } else if let image = UIImage(contentsOfFile: capture.url.path) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                } else {
                    Text("无法打开照片")
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
            .safeAreaInset(edge: .bottom) {
                HStack {
                    ShareLink(item: capture.url) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 19, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: 48, height: 48)
                            .background(LiquidGlassCircle(darkness: 0.55))
                    }
                    .accessibilityLabel("分享")
                    .disabled(deleting)

                    Spacer()

                    Button(role: .destructive) {
                        deleting = true
                        player?.pause()
                        onDelete { deleted, errorMessage in
                            if deleted {
                                player = nil
                                dismiss()
                            } else {
                                deleting = false
                                if let errorMessage {
                                    deleteError = errorMessage
                                }
                            }
                        }
                    } label: {
                        Group {
                            if deleting {
                                ProgressView()
                                    .tint(.red)
                            } else {
                                Image(systemName: "trash")
                                    .font(.system(size: 19, weight: .medium))
                                    .foregroundStyle(.red)
                            }
                        }
                        .frame(width: 48, height: 48)
                        .background(LiquidGlassCircle(darkness: 0.55))
                    }
                    .accessibilityLabel(capture.isVideo ? "删除视频" : "删除照片")
                    .disabled(deleting)
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 12)
                .background(
                    LinearGradient(
                        colors: [Color.black.opacity(0.0), Color.black.opacity(0.72)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .ignoresSafeArea(edges: .bottom)
                )
            }
            .navigationTitle(capture.isVideo ? "最近录像" : "最近照片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                        .foregroundStyle(.white)
                        .disabled(deleting)
                }
            }
            .tint(.white)
            .alert("删除失败", isPresented: Binding(
                get: { deleteError != nil },
                set: { if !$0 { deleteError = nil } }
            )) {
                Button("确定", role: .cancel) { deleteError = nil }
            } message: {
                Text(deleteError ?? "")
            }
        }
        .onAppear {
            if capture.isVideo {
                let avPlayer = AVPlayer(url: capture.url)
                player = avPlayer
                avPlayer.play()
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}
