import SwiftUI
import AVFoundation
import Photos
import UIKit

@main
struct DualCaptureApp: App {
    @StateObject private var permissions = StartupPermissions()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        StartupDiagnostics.record("app.init iOS=\(ProcessInfo.processInfo.operatingSystemVersionString)")
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if permissions.canEnter {
                    CameraView()
                } else {
                    StartupPermissionView(permissions: permissions)
                }
            }
            .preferredColorScheme(.dark)
            .onAppear { permissions.update(active: scenePhase == .active) }
            .onChange(of: scenePhase) { phase in
                permissions.update(active: phase == .active)
            }
        }
    }
}

private enum StartupPermission: String, CaseIterable {
    case camera, microphone, photos

    var title: String {
        switch self {
        case .camera: return "相机"
        case .microphone: return "麦克风"
        case .photos: return "相册"
        }
    }

    var state: PermissionState {
        switch self {
        case .camera, .microphone:
            switch AVCaptureDevice.authorizationStatus(for: self == .camera ? .video : .audio) {
            case .notDetermined: return .pending
            case .authorized: return .allowed
            case .denied: return .denied
            case .restricted: return .restricted
            @unknown default: return .restricted
            }
        case .photos:
            switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
            case .notDetermined: return .pending
            case .authorized, .limited: return .allowed
            case .denied: return .denied
            case .restricted: return .restricted
            @unknown default: return .restricted
            }
        }
    }

    func request() async {
        switch self {
        case .camera, .microphone:
            _ = await AVCaptureDevice.requestAccess(for: self == .camera ? .video : .audio)
        case .photos:
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
    }
}

private enum PermissionState: String {
    case pending, allowed, denied, restricted

    var appearance: (icon: String, color: Color, title: String) {
        switch self {
        case .pending: return ("circle", .secondary, "待授权")
        case .allowed: return ("checkmark", .green, "已允许")
        case .denied: return ("xmark", .red, "已拒绝")
        case .restricted: return ("minus.circle", .secondary, "受限制")
        }
    }
}

@MainActor
private final class StartupPermissions: ObservableObject {
    @Published private var states: [StartupPermission: PermissionState] = [:]
    @Published private(set) var needsRetry = false
    private var active = false
    private var requesting = false

    init() {
        refresh()
    }

    var canEnter: Bool { StartupPermission.allCases.allSatisfy { self[$0] == .allowed } }
    var canOpenSettings: Bool { states.values.contains(.denied) }

    subscript(_ permission: StartupPermission) -> PermissionState {
        states[permission, default: .pending]
    }

    /// 回到前台后从系统读取权限，并按顺序申请尚未决定的项目。
    func update(active: Bool) {
        self.active = active
        refresh()
        guard active, !requesting, !needsRetry,
              let permission = StartupPermission.allCases.first(where: { self[$0] == .pending }) else { return }

        requesting = true
        StartupDiagnostics.record("permission.\(permission.rawValue) requested")
        Task { @MainActor in
            await permission.request()
            requesting = false
            let result = permission.state
            needsRetry = result == .pending
            StartupDiagnostics.record("permission.\(permission.rawValue) result=\(result.rawValue)")
            update(active: self.active)
        }
    }

    func retry() {
        needsRetry = false
        update(active: active)
    }

    private func refresh() {
        let current = Dictionary(uniqueKeysWithValues: StartupPermission.allCases.map { ($0, $0.state) })
        guard states != current else { return }
        states = current
        StartupDiagnostics.record("permission.checklist camera=\(self[.camera].rawValue) microphone=\(self[.microphone].rawValue) photos=\(self[.photos].rawValue)")
    }
}

private struct StartupPermissionView: View {
    @ObservedObject var permissions: StartupPermissions
    @Environment(\.openURL) private var openURL

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 12) {
                    appIcon
                        .accessibilityHidden(true)
                    Text("DualCapture")
                        .font(.title2.bold())
                    Text("开启权限")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                }
                .multilineTextAlignment(.center)

                VStack(spacing: 8) {
                    ForEach(StartupPermission.allCases, id: \.self) { permission in
                        permissionRow(permission)
                    }
                }
            }
            .frame(maxWidth: 440)
            .padding(.horizontal, 20)
            .padding(.vertical, 32)
            .frame(maxWidth: .infinity)
        }
        .background(Color.black.ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            if permissions.canOpenSettings || permissions.needsRetry {
                Button {
                    if permissions.canOpenSettings {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    } else {
                        permissions.retry()
                    }
                } label: {
                    Text(permissions.canOpenSettings ? "打开系统设置" : "重试权限申请")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(.yellow)
                .foregroundStyle(.black)
                .frame(maxWidth: 440)
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(.black)
            }
        }
    }

    @ViewBuilder
    private var appIcon: some View {
        let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any]
        let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
        let files = primary?["CFBundleIconFiles"] as? [String]
        if let image = UIImage(named: files?.last ?? "AppIcon60x60") {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 16))
        } else {
            Image(systemName: "camera.on.rectangle")
                .font(.system(size: 36))
                .frame(width: 72, height: 72)
        }
    }

    private func permissionRow(_ permission: StartupPermission) -> some View {
        let appearance = permissions[permission].appearance
        return HStack(spacing: 12) {
            Image(systemName: appearance.icon)
                .foregroundStyle(appearance.color)
                .frame(width: 22)
            Text(permission.title)
            Spacer(minLength: 8)
            Text(appearance.title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minHeight: 48)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(permission.title)
        .accessibilityValue(appearance.title)
    }
}
