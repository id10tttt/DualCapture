import Foundation
import CoreImage
import CoreGraphics
import CoreVideo
import Metal

/// Coordinates are in the output image (Core Image origin is bottom left).
enum CaptureLayout: String, CaseIterable, Identifiable {
    case topRight, topLeft, bottomRight, bottomLeft, split
    var id: String { rawValue }
    var title: String {
        switch self {
        case .topRight: return "右上角画中画"
        case .topLeft: return "左上角画中画"
        case .bottomRight: return "右下角画中画"
        case .bottomLeft: return "左下角画中画"
        case .split: return "上下分屏"
        }
    }
    var isPiP: Bool { self != .split }
}

enum AspectRatioMode: String, CaseIterable, Identifiable {
    case ratio16x9 = "16:9"
    case ratio4x3 = "4:3"
    var id: String { rawValue }
}

/// Video recording specifications matching native iOS Camera settings.
enum VideoSpec: String, CaseIterable, Identifiable {
    case hd720p30   = "720p30"
    case hd1080p30  = "1080p30"
    case hd1080p60  = "1080p60"
    case hd1080p120 = "1080p120"
    case uhd4K24    = "4K24"
    case uhd4K30    = "4K30"
    case uhd4K60    = "4K60"
    case uhd4K120   = "4K120"

    var id: String { rawValue }

    var resolutionLabel: String {
        switch self {
        case .hd720p30: return "720p"
        case .hd1080p30, .hd1080p60, .hd1080p120: return "1080p"
        case .uhd4K24, .uhd4K30, .uhd4K60, .uhd4K120: return "4K"
        }
    }

    var fps: Int32 {
        switch self {
        case .uhd4K24: return 24
        case .hd720p30, .hd1080p30, .uhd4K30: return 30
        case .hd1080p60, .uhd4K60: return 60
        case .hd1080p120, .uhd4K120: return 120
        }
    }

    var badgeText: String {
        "\(resolutionLabel) · \(fps)"
    }

    var menuTitle: String {
        switch self {
        case .hd720p30:   return "720p HD · 30 fps"
        case .hd1080p30:  return "1080p HD · 30 fps"
        case .hd1080p60:  return "1080p HD · 60 fps"
        case .hd1080p120: return "1080p HD · 120 fps"
        case .uhd4K24:    return "4K · 24 fps"
        case .uhd4K30:    return "4K · 30 fps"
        case .uhd4K60:    return "4K · 60 fps"
        case .uhd4K120:   return "4K · 120 fps"
        }
    }

    var subtitle: String {
        switch self {
        case .hd720p30:   return "约 45 MB/分 · 节省空间"
        case .hd1080p30:  return "约 65 MB/分 · 默认"
        case .hd1080p60:  return "约 100 MB/分 · 更流畅"
        case .hd1080p120: return "约 190 MB/分 · 高帧率"
        case .uhd4K24:    return "约 150 MB/分 · 电影风格"
        case .uhd4K30:    return "约 190 MB/分 · 更高分辨率"
        case .uhd4K60:    return "约 440 MB/分 · 超清更流畅"
        case .uhd4K120:   return "约 800 MB/分 · 极致高帧率"
        }
    }

    /// Landscape sensor dimensions to negotiate with AVCaptureDevice.Format.
    var sensorDimensions: (width: Int32, height: Int32) {
        switch self {
        case .hd720p30: return (1280, 720)
        case .hd1080p30, .hd1080p60, .hd1080p120: return (1920, 1080)
        case .uhd4K24, .uhd4K30, .uhd4K60, .uhd4K120: return (3840, 2160)
        }
    }

    /// Portrait output video dimensions (9:16).
    var portraitOutputSize: CGSize {
        let d = sensorDimensions
        return CGSize(width: CGFloat(d.height), height: CGFloat(d.width))
    }

    /// Recommended HEVC bitrate in bits per second.
    var hevcBitRate: Int {
        switch self {
        case .hd720p30:   return 4_500_000
        case .hd1080p30:  return 8_500_000
        case .hd1080p60:  return 14_000_000
        case .hd1080p120: return 24_000_000
        case .uhd4K24:    return 22_000_000
        case .uhd4K30:    return 28_000_000
        case .uhd4K60:    return 48_000_000
        case .uhd4K120:   return 80_000_000
        }
    }
}

/// Metal-accelerated compositor with pre-rasterized rounded PiP mask & shadow cache
/// so 60fps / 4K recording never re-runs Gaussian blur per frame.
final class FrameCompositor {
    let context: CIContext
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    private struct OverlayCacheKey: Equatable {
        let layout: CaptureLayout
        let width: Int
        let height: Int
    }

    private var cachedKey: OverlayCacheKey?
    private var cachedMask: CIImage?
    private var cachedShadow: CIImage?
    private var cachedPiPRect: CGRect = .zero

    init() {
        if let device = MTLCreateSystemDefaultDevice() {
            context = CIContext(mtlDevice: device, options: [
                .cacheIntermediates: false,
                .priorityRequestLow: false,
                .useSoftwareRenderer: false
            ])
        } else {
            context = CIContext(options: [.cacheIntermediates: false])
        }
    }

    static func photoOutputSize(for spec: VideoSpec, aspect: AspectRatioMode) -> CGSize {
        let is4K = spec.sensorDimensions.width >= 3840
        let is1080 = spec.sensorDimensions.width >= 1920
        switch (is4K, is1080, aspect) {
        case (true, _, .ratio16x9):  return CGSize(width: 2160, height: 3840)
        case (true, _, .ratio4x3):   return CGSize(width: 2160, height: 2880)
        case (false, true, .ratio16x9): return CGSize(width: 1080, height: 1920)
        case (false, true, .ratio4x3):  return CGSize(width: 1080, height: 1440)
        case (false, false, .ratio16x9): return CGSize(width: 720, height: 1280)
        case (false, false, .ratio4x3):  return CGSize(width: 720, height: 960)
        }
    }

    private func aspectFill(_ image: CIImage, into rect: CGRect) -> CIImage {
        let e = image.extent
        guard e.width > 0, e.height > 0 else { return image }
        let scale = max(rect.width / e.width, rect.height / e.height)
        let normalized = image.transformed(by: .init(translationX: -e.minX, y: -e.minY))
        let scaled = normalized.transformed(by: .init(scaleX: scale, y: scale))
        return scaled.transformed(by: .init(
            translationX: rect.midX - scaled.extent.midX,
            y: rect.midY - scaled.extent.midY
        )).cropped(to: rect)
    }

    private func roundedRectImage(rect: CGRect, radius: CGFloat, color: CIColor) -> CIImage? {
        guard let filter = CIFilter(name: "CIRoundedRectangleGenerator") else { return nil }
        filter.setValue(CIVector(cgRect: rect), forKey: "inputExtent")
        filter.setValue(radius, forKey: "inputRadius")
        filter.setValue(color, forKey: "inputColor")
        return filter.outputImage
    }

    private func ensureOverlayCache(layout: CaptureLayout, bounds: CGRect) {
        let key = OverlayCacheKey(layout: layout, width: Int(bounds.width), height: Int(bounds.height))
        if cachedKey == key { return }

        let marginX = bounds.width * 0.04
        let marginTop = bounds.height * 0.075
        let marginBottom = bounds.height * 0.045
        let pipW = round(bounds.width * 0.285)
        let pipH = round(pipW * 4.0 / 3.0)
        let cornerRadius = round(pipW * 0.14)

        let isLeft = layout == .topLeft || layout == .bottomLeft
        let isTop = layout == .topLeft || layout == .topRight
        let pipRect = CGRect(
            x: isLeft ? marginX : bounds.width - pipW - marginX,
            y: isTop ? bounds.height - pipH - marginTop : marginBottom,
            width: pipW,
            height: pipH
        )

        // Pre-rasterize mask & blurred shadow once so per-frame 60fps compositing has zero blur overhead.
        if let maskCI = roundedRectImage(rect: pipRect, radius: cornerRadius, color: CIColor.white),
           let maskCG = context.createCGImage(maskCI, from: pipRect) {
            cachedMask = CIImage(cgImage: maskCG).transformed(by: .init(translationX: pipRect.minX, y: pipRect.minY))
        } else {
            cachedMask = nil
        }

        let blurRadius = max(8, bounds.width * 0.011)
        let shadowExpand = ceil(blurRadius * 2.5)
        let shadowCrop = pipRect.offsetBy(dx: 0, dy: -max(3, bounds.width * 0.004))
            .insetBy(dx: -shadowExpand, dy: -shadowExpand)
            .intersection(bounds)

        if let shadowRect = roundedRectImage(
            rect: pipRect.offsetBy(dx: 0, dy: -max(3, bounds.width * 0.004)),
            radius: cornerRadius,
            color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.28)
        ) {
            let blurred = shadowRect.applyingGaussianBlur(sigma: blurRadius).cropped(to: shadowCrop)
            if let shadowCG = context.createCGImage(blurred, from: shadowCrop) {
                cachedShadow = CIImage(cgImage: shadowCG)
                    .transformed(by: .init(translationX: shadowCrop.minX, y: shadowCrop.minY))
            } else {
                cachedShadow = nil
            }
        } else {
            cachedShadow = nil
        }

        cachedPiPRect = pipRect
        cachedKey = key
    }

    func composite(
        back: CVPixelBuffer,
        front: CVPixelBuffer,
        layout: CaptureLayout,
        frontIsMain: Bool,
        outputSize: CGSize
    ) -> CIImage {
        let mainImage = CIImage(cvPixelBuffer: frontIsMain ? front : back)
        let insetImage = CIImage(cvPixelBuffer: frontIsMain ? back : front)
        let bounds = CGRect(origin: .zero, size: outputSize)

        if layout == .split {
            let halfH = bounds.height / 2
            let topRect = CGRect(x: 0, y: halfH, width: bounds.width, height: halfH)
            let bottomRect = CGRect(x: 0, y: 0, width: bounds.width, height: halfH)
            let top = aspectFill(mainImage, into: topRect)
            let bottom = aspectFill(insetImage, into: bottomRect)
            return top.composited(over: bottom).cropped(to: bounds)
        }

        ensureOverlayCache(layout: layout, bounds: bounds)

        var composed = aspectFill(mainImage, into: bounds)
        if let shadow = cachedShadow {
            composed = shadow.composited(over: composed)
        }

        let filledInset = aspectFill(insetImage, into: cachedPiPRect)
        if let mask = cachedMask,
           let roundedPiP = CIFilter(name: "CISourceInCompositing", parameters: [
               kCIInputImageKey: filledInset,
               kCIInputBackgroundImageKey: mask
           ])?.outputImage {
            return roundedPiP.composited(over: composed).cropped(to: bounds)
        }

        return filledInset.composited(over: composed).cropped(to: bounds)
    }

    func render(_ image: CIImage, into pixelBuffer: CVPixelBuffer, bounds: CGRect) {
        context.render(image, to: pixelBuffer, bounds: bounds, colorSpace: colorSpace)
    }

    func jpeg(_ image: CIImage, quality: CGFloat = 0.92) -> Data? {
        context.jpegRepresentation(
            of: image,
            colorSpace: colorSpace,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]
        )
    }

    func thumbnail(_ image: CIImage, maxDimension: CGFloat = 180) -> CGImage? {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        let scale = min(maxDimension / extent.width, maxDimension / extent.height)
        let scaled = image.transformed(by: .init(scaleX: scale, y: scale))
        return context.createCGImage(scaled, from: scaled.extent)
    }
}
