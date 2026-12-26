import Foundation
import Metal
import CoreGraphics
import CoreText
import AppKit

// MARK: - CoreText Overlay Renderer matching exact Publico museum.css / Wall.astro typography

final class OverlayRenderer {
    private let device: MTLDevice
    private let bundle: Bundle

    private var garamondBaseDesc: CTFontDescriptor?
    private var garamondExtDesc: CTFontDescriptor?
    private var plexDesc: CTFontDescriptor?

    private var cachedCapKey: String = ""
    private var cachedCapTex: MTLTexture?
    private var cachedCapSize: CGSize = .zero

    private var cachedNowKey: String = ""
    private var cachedNowTex: MTLTexture?
    private var cachedNowSize: CGSize = .zero

    private var cachedMarkKey: String = ""
    private var cachedMarkTex: MTLTexture?
    private var cachedMarkSize: CGSize = .zero

    // Publico palette
    private let inkColor = NSColor(srgbRed: 0.9412, green: 0.9373, blue: 0.9216, alpha: 1.0)    // #f0efeb
    private let greyColor = NSColor(srgbRed: 0.5804, green: 0.5882, blue: 0.5725, alpha: 1.0)   // #949692

    init(device: MTLDevice, bundle: Bundle) {
        self.device = device
        self.bundle = bundle
        loadBundledFonts()
    }

    private func loadBundledFonts() {
        func descriptor(for rel: String) -> CTFontDescriptor? {
            guard let url = bundle.resourceURL?.appendingPathComponent(rel),
                  FileManager.default.fileExists(atPath: url.path),
                  let descs = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
                  let first = descs.first else {
                return nil
            }
            return first
        }
        garamondBaseDesc = descriptor(for: "fonts/garamond.ttf")
        garamondExtDesc = descriptor(for: "fonts/garamond-ext.ttf")
        plexDesc = descriptor(for: "fonts/plex-mono.ttf")
    }

    private func makeGaramond(size: CGFloat, weight: Double = 400.0, liningTabular: Bool = false) -> CTFont {
        guard let base = garamondBaseDesc else {
            return CTFontCreateWithName("Georgia" as CFString, size, nil)
        }
        var attrs: [CFString: Any] = [:]
        // Variable font 'wght' axis tag = 0x77676874
        let wghtTag = NSNumber(value: 0x77676874 as UInt32)
        attrs[kCTFontVariationAttribute] = [wghtTag: NSNumber(value: weight)]
        if let ext = garamondExtDesc {
            attrs[kCTFontCascadeListAttribute] = [ext]
        }
        if liningTabular {
            let features: [[CFString: Any]] = [
                [kCTFontFeatureTypeIdentifierKey: kNumberCaseType, kCTFontFeatureSelectorIdentifierKey: kUpperCaseNumbersSelector],
                [kCTFontFeatureTypeIdentifierKey: kNumberSpacingType, kCTFontFeatureSelectorIdentifierKey: kMonospacedNumbersSelector]
            ]
            attrs[kCTFontFeatureSettingsAttribute] = features
        }
        let merged = CTFontDescriptorCreateCopyWithAttributes(base, attrs as CFDictionary)
        return CTFontCreateWithFontDescriptor(merged, size, nil)
    }

    private func makePlex(size: CGFloat) -> CTFont {
        if let desc = plexDesc {
            return CTFontCreateWithFontDescriptor(desc, size, nil)
        }
        return CTFontCreateWithName("Menlo-Regular" as CFString, size, nil)
    }

    /// Publico's exact --open tracking formula: max(0, 1px - 0.008em)
    private func openTracking(for sizePt: CGFloat) -> CGFloat {
        return max(0.0, 1.0 - 0.008 * sizePt)
    }

    func captionTexture(title: String, fact: String, vw: CGFloat, vh: CGFloat, scale: CGFloat) -> (MTLTexture, CGSize)? {
        let cacheKey = "\(title)|\(fact)|\(Int(vw))x\(Int(vh))@\(Int(scale))"
        if cacheKey == cachedCapKey, let tex = cachedCapTex {
            return (tex, cachedCapSize)
        }

        // Exact museum.css scaling tokens (20px root; 1300px breakpoint)
        let compact = vw <= 1300
        let t0: CGFloat = (compact ? 4.0 : 5.6) * 20.0
        let t1: CGFloat = (compact ? 2.8 : 4.0) * 20.0
        let t3: CGFloat = (compact ? 1.4 : 2.0) * 20.0

        let titleSize: CGFloat
        if title.count > 34 {
            titleSize = min(t3, vh * 0.055)
        } else if title.count > 15 {
            titleSize = min(t1, vh * 0.092)
        } else {
            titleSize = min(t0, vh * 0.156)
        }

        let maxW = min(vw * 0.90, vw - 2.0 * gutter(vw))
        guard let (tex, size) = renderWallVoice(
            fact: fact,
            headline: title.uppercased(with: Locale(identifier: "en_GB")),
            headlineSize: titleSize,
            maxWidth: maxW,
            scale: scale,
            liningTabular: false,
            tracking: openTracking(for: titleSize)
        ) else { return nil }

        cachedCapKey = cacheKey
        cachedCapTex = tex
        cachedCapSize = size
        return (tex, size)
    }

    func nowStampTexture(dateText: String, timeText: String, vw: CGFloat, vh: CGFloat, scale: CGFloat) -> (MTLTexture, CGSize)? {
        let cacheKey = "\(dateText)|\(timeText)|\(Int(vw))x\(Int(vh))@\(Int(scale))"
        if cacheKey == cachedNowKey, let tex = cachedNowTex {
            return (tex, cachedNowSize)
        }

        let compact = vw <= 1300
        let t1: CGFloat = (compact ? 2.8 : 4.0) * 20.0
        let timeSize = min(t1, vh * 0.092)
        let maxW = min(vw * 0.60, vw - 2.0 * gutter(vw))

        guard let (tex, size) = renderWallVoice(
            fact: dateText,
            headline: timeText,
            headlineSize: timeSize,
            maxWidth: maxW,
            scale: scale,
            liningTabular: true,
            tracking: 0.0
        ) else { return nil }

        cachedNowKey = cacheKey
        cachedNowTex = tex
        cachedNowSize = size
        return (tex, size)
    }

    func markTexture(scale: CGFloat) -> (MTLTexture, CGSize)? {
        let cacheKey = "PUBLICO@\(Int(scale))"
        if cacheKey == cachedMarkKey, let tex = cachedMarkTex {
            return (tex, cachedMarkSize)
        }
        // Uppercase Garamond 500 matching the site masthead (1.4rem = 28pt, .06em tracking)
        let font = makeGaramond(size: 28.0, weight: 500.0, liningTabular: false)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: inkColor.withAlphaComponent(0.52),
            .kern: 28.0 * 0.06
        ]
        let attrStr = NSAttributedString(string: "PUBLICO", attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        let bounds = CTLineGetBoundsWithOptions(line, [.useOpticalBounds])
        let wPt = ceil(bounds.width) + 8
        let hPt = ceil(bounds.height) + 10
        let wPx = max(2, Int(ceil(wPt * scale)))
        let hPx = max(2, Int(ceil(hPt * scale)))

        guard let tex = renderToTexture(wPx: wPx, hPx: hPx, scale: scale, draw: { ctx in
            ctx.textPosition = CGPoint(x: 4, y: 4 - bounds.minY)
            CTLineDraw(line, ctx)
        }) else { return nil }

        cachedMarkKey = cacheKey
        cachedMarkTex = tex
        cachedMarkSize = CGSize(width: wPt, height: hPt)
        return (tex, cachedMarkSize)
    }

    func gutter(_ vw: CGFloat) -> CGFloat {
        return max(16.0, min(36.0, vw * 0.02))
    }

    func clearCache() {
        cachedCapKey = ""; cachedCapTex = nil
        cachedNowKey = ""; cachedNowTex = nil
        cachedMarkKey = ""; cachedMarkTex = nil
    }

    private func renderWallVoice(
        fact: String,
        headline: String,
        headlineSize: CGFloat,
        maxWidth: CGFloat,
        scale: CGFloat,
        liningTabular: Bool,
        tracking: CGFloat
    ) -> (MTLTexture, CGSize)? {
        let factFont = makeGaramond(size: 20.0, weight: 400.0, liningTabular: false)
        let headFont = makeGaramond(size: headlineSize, weight: 500.0, liningTabular: liningTabular)

        let headPara = NSMutableParagraphStyle()
        headPara.lineHeightMultiple = 0.92
        headPara.lineBreakMode = .byWordWrapping

        let factAttr = NSAttributedString(string: fact, attributes: [
            .font: factFont,
            .foregroundColor: greyColor
        ])
        let headAttr = NSAttributedString(string: headline, attributes: [
            .font: headFont,
            .foregroundColor: inkColor,
            .kern: tracking,
            .paragraphStyle: headPara
        ])

        let factSetter = CTFramesetterCreateWithAttributedString(factAttr)
        let headSetter = CTFramesetterCreateWithAttributedString(headAttr)

        let factBox = CTFramesetterSuggestFrameSizeWithConstraints(
            factSetter, CFRange(), nil, CGSize(width: maxWidth, height: 80), nil
        )
        let headBox = CTFramesetterSuggestFrameSizeWithConstraints(
            headSetter, CFRange(), nil, CGSize(width: maxWidth, height: headlineSize * 3.2), nil
        )

        let gapPt: CGFloat = 8.0
        let padPt: CGFloat = 6.0
        let totalW = ceil(max(factBox.width, headBox.width)) + padPt * 2
        let totalH = ceil(factBox.height + gapPt + headBox.height) + padPt * 2
        let wPx = max(2, Int(ceil(totalW * scale)))
        let hPx = max(2, Int(ceil(totalH * scale)))

        guard let tex = renderToTexture(wPx: wPx, hPx: hPx, scale: scale, draw: { ctx in
            // CoreGraphics origin is bottom-left: headline sits at bottom, fact sits above it
            let headRect = CGRect(x: padPt, y: padPt, width: totalW - padPt * 2, height: ceil(headBox.height) + 4)
            let headFrame = CTFramesetterCreateFrame(headSetter, CFRange(), CGPath(rect: headRect, transform: nil), nil)
            CTFrameDraw(headFrame, ctx)

            let factRect = CGRect(x: padPt, y: padPt + ceil(headBox.height) + gapPt, width: totalW - padPt * 2, height: ceil(factBox.height) + 4)
            let factFrame = CTFramesetterCreateFrame(factSetter, CFRange(), CGPath(rect: factRect, transform: nil), nil)
            CTFrameDraw(factFrame, ctx)
        }) else { return nil }

        return (tex, CGSize(width: totalW, height: totalH))
    }

    private func renderToTexture(wPx: Int, hPx: Int, scale: CGFloat, draw: (CGContext) -> Void) -> MTLTexture? {
        let bytesPerRow = wPx * 4
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        var data = Data(count: hPx * bytesPerRow)

        let ok = data.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: wPx,
                    height: hPx,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  ) else { return false }
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.setAllowsFontSmoothing(true)
            ctx.setShouldSmoothFonts(true)
            ctx.scaleBy(x: scale, y: scale)
            draw(ctx)
            return true
        }
        guard ok else { return nil }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm_srgb,
            width: wPx,
            height: hPx,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        data.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, wPx, hPx), mipmapLevel: 0, withBytes: base, bytesPerRow: bytesPerRow)
            }
        }
        return tex
    }
}
