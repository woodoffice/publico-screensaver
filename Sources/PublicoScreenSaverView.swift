import Foundation
import AppKit
import ScreenSaver
import Metal
import QuartzCore
import IOKit.ps

// MARK: - Native macOS ScreenSaverView (Swift + Metal + CoreText)
// Built specifically for macOS 14 Sonoma / 15 Sequoia / 26 Tahoe legacyScreenSaver safety:
//  - Uses Bundle(for: type(of: self)), never Bundle.main
//  - 30 fps motion, 0 fps GPU pause during 16s hold when on battery or Low Power Mode
//  - Full lifecycle teardown on stopAnimation, viewDidMoveToWindow(nil), sleep & unlock notifications
//  - Lightweight contact-sheet-only rendering in System Settings preview (isPreview == true)
//  - Secondary monitors stay quiet #0b0c0c near-black (0% GPU)

@objc(PublicoScreenSaverView)
public final class PublicoScreenSaverView: ScreenSaverView {
    private static weak var activePrimary: PublicoScreenSaverView?

    private var metalLayer: CAMetalLayer?
    private var renderer: MetalWallRenderer?
    private var choreographer: WallChoreographer?
    private var textureCache: TextureCache?
    private var overlayRenderer: OverlayRenderer?

    private var isPrimaryDisplay = true
    private var startTimestamp: Double = 0
    private var lastPowerCheck: Double = 0
    private var cachedOnBattery = false
    private var staticHoldDrawnKey: String = ""
    private var secondaryBlackDrawn = false
    private var observersInstalled = false
    private var tornDown = false

    // Optional override date for offline preview/verification harness
    public var previewDateOverride: Date?

    public override init?(frame: NSRect, isPreview: Bool) {
        super.init(frame: frame, isPreview: isPreview)
        commonInit()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    deinit {
        teardown(releaseSheets: true)
    }

    public override var hasConfigureSheet: Bool { false }
    public override var configureSheet: NSWindow? { nil }

    private func commonInit() {
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        animationTimeInterval = isPreview ? (1.0 / 12.0) : (1.0 / 30.0)

        let mLayer = CAMetalLayer()
        mLayer.pixelFormat = .bgra8Unorm_srgb
        mLayer.framebufferOnly = true
        mLayer.isOpaque = true
        mLayer.backgroundColor = CGColor(srgbRed: 11.0 / 255.0, green: 12.0 / 255.0, blue: 12.0 / 255.0, alpha: 1.0)
        if let device = MTLCreateSystemDefaultDevice() {
            mLayer.device = device
        }
        self.layer = mLayer
        self.metalLayer = mLayer

        setupPipeline()
        installLifecycleObservers()
    }

    private func setupPipeline() {
        guard let device = metalLayer?.device ?? MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let metalRenderer = MetalWallRenderer(device: device, commandQueue: queue) else {
            return
        }
        let bundle = Bundle(for: type(of: self))
        guard let wallURL = bundle.resourceURL?.appendingPathComponent("wall.json"),
              let data = try? Data(contentsOf: wallURL),
              let catalogue = try? JSONDecoder().decode(WallCatalogue.self, from: data) else {
            return
        }

        let cache = TextureCache(device: device, commandQueue: queue, bundle: bundle)
        cache.preloadSheets(catalogue.sheets)

        self.renderer = metalRenderer
        self.choreographer = WallChoreographer(catalogue: catalogue)
        self.textureCache = cache
        self.overlayRenderer = OverlayRenderer(device: device, bundle: bundle)
    }

    private func installLifecycleObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(handleSystemSleepOrStop), name: NSWorkspace.screensDidSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(handleSystemSleepOrStop), name: NSWorkspace.willSleepNotification, object: nil)

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(handleSystemSleepOrStop), name: NSNotification.Name("com.apple.screensaver.didstop"), object: nil)
        dnc.addObserver(self, selector: #selector(handleSystemSleepOrStop), name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)
    }

    @objc private func handleSystemSleepOrStop() {
        if !isPreview {
            stopAnimation()
            textureCache?.releaseVolatileTextures()
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            // Detached from view hierarchy -> release GPU resources cleanly (prevents legacyScreenSaver leaks)
            teardown(releaseSheets: false)
            return
        }
        tornDown = false
        textureCache?.resume()
        determinePrimaryRole()
        updateDrawableSize()
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    private func determinePrimaryRole() {
        if isPreview {
            isPrimaryDisplay = true
            return
        }
        let myScreen = window?.screen
        let mainScreen = NSScreen.main ?? NSScreen.screens.first
        let matchesMain = (myScreen == nil) || (myScreen == mainScreen)
        if matchesMain {
            // Guard against macOS legacyScreenSaver stacking an orphaned instance underneath us
            if let prior = Self.activePrimary, prior !== self {
                prior.teardown(releaseSheets: false)
            }
            Self.activePrimary = self
            isPrimaryDisplay = true
        } else {
            isPrimaryDisplay = false
        }
    }

    private func updateDrawableSize() {
        guard let mLayer = metalLayer else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let w = max(1.0, bounds.width)
        let h = max(1.0, bounds.height)
        mLayer.contentsScale = scale
        mLayer.drawableSize = CGSize(width: round(w * scale), height: round(h * scale))
        choreographer?.hang(width: Double(w), height: Double(h), scale: Double(scale))
        staticHoldDrawnKey = ""
        secondaryBlackDrawn = false
    }

    public override func startAnimation() {
        super.startAnimation()
        tornDown = false
        textureCache?.resume()
        determinePrimaryRole()
        updateDrawableSize()
        startTimestamp = CACurrentMediaTime()
        staticHoldDrawnKey = ""
        secondaryBlackDrawn = false
    }

    public override func stopAnimation() {
        super.stopAnimation()
        // Keep last clean frame on screen during OS wake fade, stop submitting GPU work immediately
        textureCache?.releaseVolatileTextures()
    }

    private func teardown(releaseSheets: Bool) {
        guard !tornDown else { return }
        tornDown = true
        if isAnimating {
            super.stopAnimation()
        }
        if Self.activePrimary === self {
            Self.activePrimary = nil
        }
        if releaseSheets {
            textureCache?.teardown()
            overlayRenderer?.clearCache()
            NSWorkspace.shared.notificationCenter.removeObserver(self)
            DistributedNotificationCenter.default().removeObserver(self)
            observersInstalled = false
        } else {
            textureCache?.releaseVolatileTextures()
        }
    }

    private func isOnBatteryOrLowPower(now: Double) -> Bool {
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return true }
        if now - lastPowerCheck < 10.0 { return cachedOnBattery }
        lastPowerCheck = now
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef],
              !list.isEmpty else {
            cachedOnBattery = false
            return false
        }
        for ps in list {
            if let desc = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any],
               let state = desc[kIOPSPowerSourceStateKey as String] as? String {
                if state == (kIOPSBatteryPowerValue as String) {
                    cachedOnBattery = true
                    return true
                }
            }
        }
        cachedOnBattery = false
        return false
    }

    public override func animateOneFrame() {
        guard !tornDown,
              let mLayer = metalLayer,
              let renderer = renderer,
              let choreographer = choreographer,
              let cache = textureCache,
              let overlay = overlayRenderer else {
            return
        }

        // Secondary monitors stay calm #0b0c0c near-black (drawn once -> 0% GPU)
        if !isPrimaryDisplay {
            if !secondaryBlackDrawn, let drawable = mLayer.nextDrawable() {
                renderer.renderBlack(into: drawable)
                secondaryBlackDrawn = true
            }
            return
        }

        let now = CACurrentMediaTime()
        let introAlpha = isPreview ? 1.0 : WallMath.clamp((now - startTimestamp) / 1.2, 0.0, 1.0)
        let onBattery = isPreview ? true : isOnBatteryOrLowPower(now: now)
        let date = previewDateOverride ?? Date()
        let plan = choreographer.plan(at: date, breathe: !onBattery)

        // Battery-smart 0 fps hold: once settled, intro complete, and full texture decoded, skip GPU work!
        let focusWork = choreographer.catalogue.works[plan.workIndex]
        let fullReady = isPreview || (cache.cachedFull(key: focusWork.key) != nil)
        let holdKey = "\(focusWork.key)|\(Int(bounds.width))x\(Int(bounds.height))"
        if plan.isStaticHold && introAlpha >= 1.0 && fullReady && staticHoldDrawnKey == holdKey {
            return
        }

        autoreleasepool {
            guard let drawable = mLayer.nextDrawable() else { return }
            renderer.render(
                into: drawable,
                plan: plan,
                choreographer: choreographer,
                cache: cache,
                overlay: overlay,
                now: now,
                introAlpha: introAlpha,
                isPreview: isPreview
            )
            if plan.isStaticHold && introAlpha >= 1.0 && fullReady {
                staticHoldDrawnKey = holdKey
            } else {
                staticHoldDrawnKey = ""
            }
        }
    }
}
