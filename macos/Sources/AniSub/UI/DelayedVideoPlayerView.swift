import AppKit
import CoreImage
import CoreVideo
import Metal
import QuartzCore
import SwiftUI

/// Direct GPU IOSurface-backed CALayer view for zero-stall delayed video rendering, PLUS a
/// seamless Metal Core Image Gaussian-blur patch directly on the live video frame that melts
/// hardcoded Chinese subtitles invisibly into the anime's own colors (ZERO Liquid Glass rims,
/// ZERO dark gray boxes, ZERO double capsules!).
public struct DelayedVideoPlayerView: NSViewRepresentable {
    public let pipeline: VideoDelayPipeline
    public let blurCoverRect: CGRect
    public let isBlurActive: Bool
    public let scrimOpacity: Double

    public init(
        pipeline: VideoDelayPipeline,
        blurCoverRect: CGRect = .zero,
        isBlurActive: Bool = false,
        scrimOpacity: Double = 0.12
    ) {
        self.pipeline = pipeline
        self.blurCoverRect = blurCoverRect
        self.isBlurActive = isBlurActive
        self.scrimOpacity = scrimOpacity
    }

    public func makeNSView(context: Context) -> VideoSurfaceView {
        let view = VideoSurfaceView()
        pipeline.displayLayer = view.videoLayer
        pipeline.onPresentFrame = { [weak view] surface, pixelBuffer in
            view?.present(surface: surface, pixelBuffer: pixelBuffer)
        }
        view.updateBlurConfig(rectTopLeft: blurCoverRect, active: isBlurActive, scrimOpacity: scrimOpacity)
        return view
    }

    public func updateNSView(_ nsView: VideoSurfaceView, context: Context) {
        pipeline.displayLayer = nsView.videoLayer
        pipeline.onPresentFrame = { [weak nsView] surface, pixelBuffer in
            nsView?.present(surface: surface, pixelBuffer: pixelBuffer)
        }
        nsView.updateBlurConfig(rectTopLeft: blurCoverRect, active: isBlurActive, scrimOpacity: scrimOpacity)
    }

    public static func dismantleNSView(_ nsView: VideoSurfaceView, coordinator: ()) {
        nsView.clearFrame()
    }

    @MainActor
    public final class VideoSurfaceView: NSView {
        public let videoLayer = CALayer()
        private let blurPatchLayer = CALayer()

        private let ciContext: CIContext
        private var currentPixelBuffer: CVPixelBuffer?

        private var blurCoverRectTopLeft: CGRect = .zero
        private var isBlurActive: Bool = false
        private var scrimOpacity: Double = 0.12

        // Cached C-infinity Gaussian-feathered alpha mask (regenerated only when subtitle box size changes)
        private var cachedMaskKey: CGSize = .zero
        private var cachedMaskCI: CIImage?

        // Generous outward feather so the ENTIRE user-sized core is 100% opaque blur while edges dissolve invisibly
        private let featherX: CGFloat = 44.0
        private let featherY: CGFloat = 28.0

        public override init(frame frameRect: NSRect) {
            if let device = MTLCreateSystemDefaultDevice() {
                self.ciContext = CIContext(mtlDevice: device, options: [
                    .cacheIntermediates: false,
                    .priorityRequestLow: false
                ])
            } else {
                self.ciContext = CIContext(options: [.cacheIntermediates: false])
            }

            super.init(frame: frameRect)
            wantsLayer = true
            layer?.isOpaque = false
            layer?.backgroundColor = NSColor.black.withAlphaComponent(0.992).cgColor

            videoLayer.contentsGravity = .resizeAspect
            videoLayer.isOpaque = false
            videoLayer.backgroundColor = nil
            videoLayer.opacity = 0.996
            layer?.addSublayer(videoLayer)

            blurPatchLayer.contentsGravity = .resize
            blurPatchLayer.backgroundColor = nil
            blurPatchLayer.isOpaque = false
            blurPatchLayer.isHidden = true
            layer?.addSublayer(blurPatchLayer)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        public override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            videoLayer.frame = bounds
            CATransaction.commit()
            refreshBlurPatchFromCurrentFrame()
        }

        // Pure display layer — never intercept mouse events from SwiftUI HUD controls above it
        public override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        public func clearFrame() {
            currentPixelBuffer = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            videoLayer.contents = nil
            blurPatchLayer.contents = nil
            blurPatchLayer.isHidden = true
            CATransaction.commit()
        }

        public func updateBlurConfig(rectTopLeft: CGRect, active: Bool, scrimOpacity: Double) {
            let rectChanged = abs(rectTopLeft.minX - blurCoverRectTopLeft.minX) > 0.5 ||
                abs(rectTopLeft.minY - blurCoverRectTopLeft.minY) > 0.5 ||
                abs(rectTopLeft.width - blurCoverRectTopLeft.width) > 0.5 ||
                abs(rectTopLeft.height - blurCoverRectTopLeft.height) > 0.5
            let activeChanged = (active != isBlurActive)
            let scrimChanged = abs(scrimOpacity - self.scrimOpacity) > 0.01

            blurCoverRectTopLeft = rectTopLeft
            isBlurActive = active
            self.scrimOpacity = scrimOpacity

            if !active {
                if activeChanged {
                    CATransaction.begin()
                    CATransaction.setAnimationDuration(0.18)
                    blurPatchLayer.opacity = 0.0
                    CATransaction.commit()
                }
                return
            }

            if activeChanged {
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.18)
                blurPatchLayer.opacity = 1.0
                CATransaction.commit()
            }

            if rectChanged || activeChanged || scrimChanged {
                refreshBlurPatchFromCurrentFrame()
            }
        }

        public func present(surface: IOSurface, pixelBuffer: CVPixelBuffer) {
            currentPixelBuffer = pixelBuffer
            let renderedPatch = computeBlurredPatch(for: pixelBuffer)

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            videoLayer.contents = surface
            if let (cgImg, appKitFrame) = renderedPatch {
                blurPatchLayer.frame = appKitFrame
                blurPatchLayer.contents = cgImg
                blurPatchLayer.isHidden = false
                blurPatchLayer.opacity = isBlurActive ? 1.0 : 0.0
            } else {
                blurPatchLayer.isHidden = true
            }
            CATransaction.commit()
        }

        private func refreshBlurPatchFromCurrentFrame() {
            guard let pb = currentPixelBuffer else { return }
            let renderedPatch = computeBlurredPatch(for: pb)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if let (cgImg, appKitFrame) = renderedPatch {
                blurPatchLayer.frame = appKitFrame
                blurPatchLayer.contents = cgImg
                blurPatchLayer.isHidden = false
                blurPatchLayer.opacity = isBlurActive ? 1.0 : 0.0
            } else {
                blurPatchLayer.isHidden = true
            }
            CATransaction.commit()
        }

        /// Computes a single GPU Gaussian-blurred patch directly from the live video frame
        /// multiplied by a smooth C-infinity Gaussian alpha mask so the blurred subtitle area
        /// dissolves seamlessly into the anime's own artwork with ZERO borders or double slots!
        private func computeBlurredPatch(for pixelBuffer: CVPixelBuffer) -> (CGImage, CGRect)? {
            guard isBlurActive,
                  blurCoverRectTopLeft.width >= 40,
                  blurCoverRectTopLeft.height >= 20,
                  bounds.width >= 40,
                  bounds.height >= 40 else { return nil }

            let viewW = bounds.width
            let viewH = bounds.height
            let imgW = CGFloat(CVPixelBufferGetWidth(pixelBuffer))
            let imgH = CGFloat(CVPixelBufferGetHeight(pixelBuffer))
            guard imgW > 16, imgH > 16 else { return nil }

            // Exact aspect-fit video display rectangle inside bounds (top-left coordinates)
            let scale = min(viewW / imgW, viewH / imgH)
            let dispW = imgW * scale
            let dispH = imgH * scale
            let dispX = (viewW - dispW) / 2.0
            let dispY = (viewH - dispH) / 2.0
            let videoRectTopLeft = CGRect(x: dispX, y: dispY, width: dispW, height: dispH)

            let expandedTopLeft = blurCoverRectTopLeft.insetBy(dx: -featherX, dy: -featherY)
            let clampedTopLeft = expandedTopLeft.intersection(videoRectTopLeft)
            guard !clampedTopLeft.isNull, clampedTopLeft.width >= 16, clampedTopLeft.height >= 16 else { return nil }

            func toCIRect(_ r: CGRect) -> CGRect {
                let px = (r.minX - dispX) / scale
                let pw = r.width / scale
                let ph = r.height / scale
                let pyTop = (r.minY - dispY) / scale
                let pyBottom = imgH - (pyTop + ph)
                return CGRect(x: px, y: pyBottom, width: pw, height: ph)
            }

            let fullExtent = CGRect(x: 0, y: 0, width: imgW, height: imgH)
            let ciPatchRect = toCIRect(clampedTopLeft).integral.intersection(fullExtent)
            guard !ciPatchRect.isEmpty, ciPatchRect.width >= 8, ciPatchRect.height >= 8 else { return nil }

            let ciExpandedRect = toCIRect(expandedTopLeft)
            guard let baseMaskCI = gaussianMaskCI(corePointSize: blurCoverRectTopLeft.size),
                  baseMaskCI.extent.width > 1, baseMaskCI.extent.height > 1 else { return nil }

            // Position & scale the cached smooth mask to match `ciExpandedRect` pixel-for-pixel
            let sx = ciExpandedRect.width / baseMaskCI.extent.width
            let sy = ciExpandedRect.height / baseMaskCI.extent.height
            let positionedMask = baseMaskCI
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                .transformed(by: CGAffineTransform(translationX: ciExpandedRect.minX, y: ciExpandedRect.minY))
                .cropped(to: ciPatchRect)

            // Sample real surrounding anime pixels (clamped at video edge so edges never bleed black)
            let blurRadius = max(20.0, min(42.0, 26.0 / scale))
            let sampleMargin = ceil(blurRadius * 2.5)
            let sampleRect = ciPatchRect.insetBy(dx: -sampleMargin, dy: -sampleMargin).intersection(fullExtent)
            guard !sampleRect.isEmpty else { return nil }

            let fullImage = CIImage(cvPixelBuffer: pixelBuffer)
            var blurred = fullImage
                .cropped(to: sampleRect)
                .clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blurRadius])
                .cropped(to: ciPatchRect)

            // Optional whisper of neutral dimming (keeps the anime's colors natural while helping white JP text pop!)
            let clampedScrim = max(0.0, min(0.42, scrimOpacity))
            if clampedScrim > 0.005 {
                let scrim = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: clampedScrim))
                    .cropped(to: ciPatchRect)
                blurred = scrim.composited(over: blurred)
            }

            let clearBg = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0))
                .cropped(to: ciPatchRect)
            let feathered = blurred
                .applyingFilter("CIBlendWithAlphaMask", parameters: [
                    kCIInputBackgroundImageKey: clearBg,
                    kCIInputMaskImageKey: positionedMask
                ])
                .cropped(to: ciPatchRect)

            guard let cgImg = ciContext.createCGImage(feathered, from: ciPatchRect) else { return nil }

            // Convert clamped top-left rect to AppKit bottom-left view coordinates for blurPatchLayer
            let appKitFrame = CGRect(
                x: clampedTopLeft.minX,
                y: viewH - clampedTopLeft.maxY,
                width: clampedTopLeft.width,
                height: clampedTopLeft.height
            )
            return (cgImg, appKitFrame)
        }

        /// Builds & caches ONE mathematically smooth C-infinity Gaussian-feathered alpha mask
        /// (single solid white rounded pill blurred with CIGaussianBlur over clear alpha -> ZERO steps, ZERO borders!).
        private func gaussianMaskCI(corePointSize: CGSize) -> CIImage? {
            let cw = max(60, Int(corePointSize.width.rounded()))
            let ch = max(24, Int(corePointSize.height.rounded()))
            let key = CGSize(width: cw, height: ch)
            if key == cachedMaskKey, let cached = cachedMaskCI {
                return cached
            }

            let fx = Int(featherX.rounded())
            let fy = Int(featherY.rounded())
            let totalW = cw + fx * 2
            let totalH = ch + fy * 2

            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let cgCtx = CGContext(
                      data: nil,
                      width: totalW,
                      height: totalH,
                      bitsPerComponent: 8,
                      bytesPerRow: totalW * 4,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return nil }

            cgCtx.clear(CGRect(x: 0, y: 0, width: totalW, height: totalH))
            // Expand pill slightly inside the feather band so the ENTIRE user-configured core stays ~100% opaque blur
            // while still leaving >= 2.2 sigma of clean transparent margin to reach alpha ~0.00 at all 4 edges!
            let padX: CGFloat = 8.0
            let padY: CGFloat = 4.0
            let pillRect = CGRect(
                x: CGFloat(fx) - padX,
                y: CGFloat(fy) - padY,
                width: CGFloat(cw) + padX * 2,
                height: CGFloat(ch) + padY * 2
            )
            let radius = min(pillRect.height * 0.45, 28.0)
            let path = CGPath(roundedRect: pillRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            cgCtx.setFillColor(CGColor(colorSpace: colorSpace, components: [1, 1, 1, 1])!)
            cgCtx.addPath(path)
            cgCtx.fillPath()

            guard let rawMaskCG = cgCtx.makeImage() else { return nil }
            let maskExtent = CGRect(x: 0, y: 0, width: totalW, height: totalH)
            let clearPad = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0))
                .cropped(to: maskExtent.insetBy(dx: -48, dy: -48))
            let blurredMask = CIImage(cgImage: rawMaskCG)
                .composited(over: clearPad)
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 11.5])
                .cropped(to: maskExtent)

            // Rasterize once into an owned CGImage-backed CIImage so per-frame blending costs ~0ms
            guard let bakedCG = ciContext.createCGImage(blurredMask, from: maskExtent) else { return nil }
            let bakedCI = CIImage(cgImage: bakedCG)
            cachedMaskKey = key
            cachedMaskCI = bakedCI
            return bakedCI
        }
    }
}

/// Hosts the single persistent WKWebView inside SwiftUI while in Browse Mode.
public struct PersistentWebViewContainer: NSViewRepresentable {
    public let webHost: PersistentAnimeWebHost

    public init(webHost: PersistentAnimeWebHost) {
        self.webHost = webHost
    }

    public func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: .zero)
        webHost.attachToBrowseContainer(container)
        return container
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        webHost.attachToBrowseContainer(nsView)
    }
}

/// Lightweight borderless radial/feathered scrim ONLY for Browse Mode live captions
/// (in Theater Mode, `VideoSurfaceView` renders the real live-video GPU Gaussian blur directly!).
public struct SoftBrowseSubtitleBackdropView: View {
    public let tintColor: Color
    public let tintOpacity: Double

    public init(tintColor: Color, tintOpacity: Double) {
        self.tintColor = tintColor
        self.tintOpacity = tintOpacity
    }

    public var body: some View {
        Rectangle()
            .fill(tintColor.opacity(max(0.28, min(0.75, tintOpacity))))
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .black, location: 0.14),
                        .init(color: .black, location: 0.86),
                        .init(color: .clear, location: 1.0)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black, location: 0.22),
                            .init(color: .black, location: 0.78),
                            .init(color: .clear, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            }
            .allowsHitTesting(false)
    }
}

/// Captures the enclosing NSWindow reference cleanly for ordering our background capture window
/// and supporting native macOS Fullscreen Spaces.
public struct WindowAccessorView: NSViewRepresentable {
    public let onResolve: @MainActor (NSWindow) -> Void

    public init(onResolve: @escaping @MainActor (NSWindow) -> Void) {
        self.onResolve = onResolve
    }

    public func makeNSView(context: Context) -> NSView {
        let v = PassthroughAccessorNSView()
        DispatchQueue.main.async {
            if let win = v.window {
                onResolve(win)
            }
        }
        return v
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        if let win = nsView.window {
            onResolve(win)
        }
    }
}

private final class PassthroughAccessorNSView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Tiny 1x1pt `.behindWindow` NSVisualEffectView (`alphaValue = 1.0`, positioned strictly inside
/// `bgWindow`'s centered 16:9 corner) that instructs macOS WindowServer to keep `bgWindow`
/// non-occluded 24/7 inside Full Screen Space even when all HUD bars are hidden!
public struct BehindWindowOcclusionKeeperView: NSViewRepresentable {
    public init() {}

    public func makeNSView(context: Context) -> NSVisualEffectView {
        let v = OcclusionKeeperEffectView()
        v.blendingMode = .behindWindow
        v.material = .underWindowBackground
        v.state = .active
        v.appearance = NSAppearance(named: .darkAqua)
        v.alphaValue = 1.0
        return v
    }

    public func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.blendingMode = .behindWindow
        nsView.state = .active
        nsView.alphaValue = 1.0
    }
}

private final class OcclusionKeeperEffectView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
