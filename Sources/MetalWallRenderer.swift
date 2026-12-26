import Foundation
import Metal
import QuartzCore
import simd

// MARK: - Metal Renderer (Hardware Trilinear Mipmapping + Smooth 10-Stop Bottom Shade)

final class MetalWallRenderer {
    struct QuadUniforms {
        var rect: SIMD4<Float>      // x, y, w, h in points (top-left origin)
        var uvRect: SIMD4<Float>    // u0, v0, uw, vh
        var viewport: SIMD2<Float>  // vw, vh in points
        var alpha: Float
        var premultiplied: Float    // 1.0 for premultiplied CoreText overlays, 0.0 for straight/opaque images
        var solidColor: SIMD4<Float>
        var useSolid: Float
        var pad0: Float = 0
        var pad1: Float = 0
        var pad2: Float = 0
    }

    struct ShadeUniforms {
        var opacity: Float
        var pad0: Float = 0
        var pad1: Float = 0
        var pad2: Float = 0
    }

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private let quadPipeline: MTLRenderPipelineState
    private let shadePipeline: MTLRenderPipelineState
    private let sampler: MTLSamplerState

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct QuadUniforms {
        float4 rect;
        float4 uvRect;
        float2 viewport;
        float alpha;
        float premultiplied;
        float4 solidColor;
        float useSolid;
        float pad0;
        float pad1;
        float pad2;
    };

    struct ShadeUniforms {
        float opacity;
        float pad0;
        float pad1;
        float pad2;
    };

    struct QuadOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex QuadOut quadVertex(uint vid [[vertex_id]], constant QuadUniforms& u [[buffer(0)]]) {
        const float2 corners[4] = {
            float2(0.0, 0.0),
            float2(1.0, 0.0),
            float2(0.0, 1.0),
            float2(1.0, 1.0)
        };
        float2 c = corners[vid];
        float2 px = u.rect.xy + c * u.rect.zw;
        float2 ndc = float2((px.x / u.viewport.x) * 2.0 - 1.0, 1.0 - (px.y / u.viewport.y) * 2.0);
        QuadOut out;
        out.position = float4(ndc, 0.0, 1.0);
        out.uv = u.uvRect.xy + c * u.uvRect.zw;
        return out;
    }

    fragment float4 quadFragment(
        QuadOut in [[stage_in]],
        constant QuadUniforms& u [[buffer(0)]],
        texture2d<float> tex [[texture(0)]],
        sampler samp [[sampler(0)]]
    ) {
        if (u.useSolid > 0.5) {
            float a = u.solidColor.a * u.alpha;
            return float4(u.solidColor.rgb * a, a);
        }
        float4 c = tex.sample(samp, in.uv);
        if (u.premultiplied > 0.5) {
            return c * u.alpha;
        } else {
            float a = c.a * u.alpha;
            return float4(c.rgb * a, a);
        }
    }

    // Full-screen smooth bottom shade matching museum.css .wall-shade:after (cosine-eased 4vh..58vh)
    vertex QuadOut shadeVertex(uint vid [[vertex_id]]) {
        const float2 corners[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        QuadOut out;
        out.position = float4(corners[vid], 0.0, 1.0);
        // uv.y = 0 at bottom of screen, 1 at top of screen
        out.uv = float2((corners[vid].x + 1.0) * 0.5, (corners[vid].y + 1.0) * 0.5);
        return out;
    }

    fragment float4 shadeFragment(QuadOut in [[stage_in]], constant ShadeUniforms& s [[buffer(0)]]) {
        float y = in.uv.y; // 0 at bottom, 1 at top
        float t = clamp((y - 0.04) / 0.54, 0.0, 1.0);
        float ease = 0.5 * (1.0 + cos(3.14159265 * t)); // 1.0 at bottom -> 0.0 at 58vh
        float a = ease * s.opacity;
        // #0b0c0c in linear sRGB (~0.0033)
        float3 paper = float3(0.003347, 0.003677, 0.003677);
        return float4(paper * a, a);
    }
    """

    init?(device: MTLDevice, commandQueue: MTLCommandQueue) {
        self.device = device
        self.commandQueue = commandQueue

        guard let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
              let qVert = library.makeFunction(name: "quadVertex"),
              let qFrag = library.makeFunction(name: "quadFragment"),
              let sVert = library.makeFunction(name: "shadeVertex"),
              let sFrag = library.makeFunction(name: "shadeFragment") else {
            return nil
        }

        let qDesc = MTLRenderPipelineDescriptor()
        qDesc.vertexFunction = qVert
        qDesc.fragmentFunction = qFrag
        qDesc.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
        qDesc.colorAttachments[0].isBlendingEnabled = true
        qDesc.colorAttachments[0].sourceRGBBlendFactor = .one
        qDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        qDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        qDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

        let sDesc = MTLRenderPipelineDescriptor()
        sDesc.vertexFunction = sVert
        sDesc.fragmentFunction = sFrag
        sDesc.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
        sDesc.colorAttachments[0].isBlendingEnabled = true
        sDesc.colorAttachments[0].sourceRGBBlendFactor = .one
        sDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        sDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        sDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

        guard let qp = try? device.makeRenderPipelineState(descriptor: qDesc),
              let sp = try? device.makeRenderPipelineState(descriptor: sDesc) else {
            return nil
        }
        self.quadPipeline = qp
        self.shadePipeline = sp

        let sampDesc = MTLSamplerDescriptor()
        sampDesc.minFilter = .linear
        sampDesc.magFilter = .linear
        sampDesc.mipFilter = .linear
        sampDesc.maxAnisotropy = 4
        sampDesc.sAddressMode = .clampToEdge
        sampDesc.tAddressMode = .clampToEdge
        guard let samp = device.makeSamplerState(descriptor: sampDesc) else { return nil }
        self.sampler = samp
    }

    func renderBlack(into drawable: CAMetalDrawable) {
        let pass = makeClearPass(texture: drawable.texture)
        guard let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }

    func render(
        into drawable: CAMetalDrawable,
        plan: FramePlan,
        choreographer: WallChoreographer,
        cache: TextureCache,
        overlay: OverlayRenderer,
        now: Double,
        introAlpha: Double,
        isPreview: Bool
    ) {
        guard let cmd = encodeFrame(
            into: drawable.texture,
            plan: plan,
            choreographer: choreographer,
            cache: cache,
            overlay: overlay,
            now: now,
            introAlpha: introAlpha,
            isPreview: isPreview
        ) else { return }
        cmd.present(drawable)
        cmd.commit()
    }

    func renderOffscreen(
        into targetTexture: MTLTexture,
        plan: FramePlan,
        choreographer: WallChoreographer,
        cache: TextureCache,
        overlay: OverlayRenderer,
        now: Double,
        introAlpha: Double,
        isPreview: Bool
    ) {
        guard let cmd = encodeFrame(
            into: targetTexture,
            plan: plan,
            choreographer: choreographer,
            cache: cache,
            overlay: overlay,
            now: now,
            introAlpha: introAlpha,
            isPreview: isPreview
        ) else { return }
        cmd.commit()
        cmd.waitUntilCompleted()
    }

    private func encodeFrame(
        into targetTexture: MTLTexture,
        plan: FramePlan,
        choreographer: WallChoreographer,
        cache: TextureCache,
        overlay: OverlayRenderer,
        now: Double,
        introAlpha: Double,
        isPreview: Bool
    ) -> MTLCommandBuffer? {
        let pass = makeClearPass(texture: targetTexture)
        guard let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return nil }

        let vw = choreographer.viewWidth
        let vh = choreographer.viewHeight
        let dpr = choreographer.scaleFactor
        let z = vw / plan.view.worldWidth
        let cx = plan.view.cx
        let cy = plan.view.cy
        let hw = vw / 2.0 / z
        let hh = vh / 2.0 / z

        let works = choreographer.catalogue.works
        let boxes = choreographer.layout.boxes
        let focusWork = works[plan.workIndex]
        let nextWork = works[plan.nextWorkIndex]

        if !isPreview {
            _ = cache.requestFull(work: focusWork, now: now)
            _ = cache.requestFull(work: nextWork, now: now)
            cache.prune(now: now, keepKeys: [focusWork.key, nextWork.key])
        }

        enc.setRenderPipelineState(quadPipeline)
        enc.setFragmentSamplerState(sampler, index: 0)

        let vp = SIMD2<Float>(Float(vw), Float(vh))
        let isHolding = plan.phase == .holding

        for i in 0..<works.count {
            let box = boxes[i]
            if box.x > cx + hw || box.x + box.w < cx - hw || box.y > cy + hh || box.y + box.h < cy - hh {
                continue
            }
            let w = works[i]
            let isFocus = (i == plan.workIndex)
            // Linear sRGB hush: 0.014 linear ~= 0.13 perceptual sRGB (matches wall.js dark-room hush)
            let alpha = Float((isFocus ? 1.0 : WallMath.mix(1.0, 0.014, plan.hush)) * introAlpha)
            if alpha < 0.002 { continue }

            var px = (box.x - cx) * z + vw / 2.0
            var py = (box.y - cy) * z + vh / 2.0
            var pw = box.w * z
            var ph = box.h * z
            if isFocus && isHolding {
                px = (px * dpr).rounded() / dpr
                py = (py * dpr).rounded() / dpr
                pw = (pw * dpr).rounded() / dpr
                ph = (ph * dpr).rounded() / dpr
            }

            let longPx = max(pw, ph) * dpr
            let sheetTex = cache.sheetTexture(index: w.cell.sheet)

            var best: (MTLTexture, Double)? = nil
            var base: (MTLTexture, Double)? = nil

            if !isPreview {
                let needThumb = isFocus || longPx > 110.0
                let needFull = isFocus || longPx > 600.0
                let thumb = needThumb ? cache.requestThumb(work: w, now: now) : cache.cachedThumb(key: w.key)
                let full = needFull ? cache.requestFull(work: w, now: now) : cache.cachedFull(key: w.key)

                if let f = full, (isFocus || longPx > 520.0) {
                    best = f
                    base = thumb
                } else if let t = thumb {
                    best = t
                }
            }

            let rect = SIMD4<Float>(Float(px), Float(py), Float(pw), Float(ph))

            if let (tex, loadedAt) = best {
                let fade = Float(WallMath.clamp((now - loadedAt) / 0.28, 0.0, 1.0))
                if fade < 1.0 {
                    if let (bTex, _) = base {
                        drawQuad(enc: enc, rect: rect, uv: SIMD4<Float>(0, 0, 1, 1), vp: vp, alpha: alpha, premultiplied: false, texture: bTex)
                    } else if let st = sheetTex {
                        let uv = sheetUV(cell: w.cell, tex: st)
                        drawQuad(enc: enc, rect: rect, uv: uv, vp: vp, alpha: alpha, premultiplied: false, texture: st)
                    }
                }
                drawQuad(enc: enc, rect: rect, uv: SIMD4<Float>(0, 0, 1, 1), vp: vp, alpha: alpha * fade, premultiplied: false, texture: tex)
            } else if let st = sheetTex {
                let uv = sheetUV(cell: w.cell, tex: st)
                drawQuad(enc: enc, rect: rect, uv: uv, vp: vp, alpha: alpha, premultiplied: false, texture: st)
            } else {
                drawSolid(enc: enc, rect: rect, vp: vp, color: parseHex(w.tone), alpha: alpha * 0.55)
            }
        }

        // Smooth 10-stop bottom shade only when zoomed out behind the date/time
        let shadeAlpha = Float(plan.bottomShadeOpacity * introAlpha)
        if !isPreview && shadeAlpha > 0.005 {
            enc.setRenderPipelineState(shadePipeline)
            var su = ShadeUniforms(opacity: shadeAlpha)
            enc.setFragmentBytes(&su, length: MemoryLayout<ShadeUniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.setRenderPipelineState(quadPipeline)
        }

        // CoreText overlays (skipped in tiny System Settings preview tile)
        if !isPreview {
            let gutterPt = overlay.gutter(CGFloat(vw))
            let bottomBase: CGFloat = 54.0

            let capA = Float(plan.captionOpacity * introAlpha)
            if capA > 0.005,
               let (tex, sz) = overlay.captionTexture(title: focusWork.title, fact: focusWork.sub, vw: CGFloat(vw), vh: CGFloat(vh), scale: CGFloat(dpr)) {
                let rect = SIMD4<Float>(
                    Float(gutterPt - 6.0),
                    Float(CGFloat(vh) - bottomBase - sz.height + 6.0),
                    Float(sz.width),
                    Float(sz.height)
                )
                drawQuad(enc: enc, rect: rect, uv: SIMD4<Float>(0, 0, 1, 1), vp: vp, alpha: capA, premultiplied: true, texture: tex)
            }

            let nowA = Float(plan.nowStampOpacity * introAlpha)
            if nowA > 0.005,
               let (tex, sz) = overlay.nowStampTexture(dateText: plan.dateText, timeText: plan.timeText, vw: CGFloat(vw), vh: CGFloat(vh), scale: CGFloat(dpr)) {
                let rect = SIMD4<Float>(
                    Float(gutterPt - 6.0),
                    Float(CGFloat(vh) - bottomBase - sz.height + 6.0),
                    Float(sz.width),
                    Float(sz.height)
                )
                drawQuad(enc: enc, rect: rect, uv: SIMD4<Float>(0, 0, 1, 1), vp: vp, alpha: nowA, premultiplied: true, texture: tex)
            }

            if let (tex, sz) = overlay.markTexture(scale: CGFloat(dpr)) {
                // Align baseline flush with the bottom line of the work title / clock (bottomBase = 54pt)
                let rect = SIMD4<Float>(
                    Float(CGFloat(vw) - gutterPt - sz.width + 4.0),
                    Float(CGFloat(vh) - bottomBase - sz.height - 2.0),
                    Float(sz.width),
                    Float(sz.height)
                )
                drawQuad(enc: enc, rect: rect, uv: SIMD4<Float>(0, 0, 1, 1), vp: vp, alpha: Float(introAlpha), premultiplied: true, texture: tex)
            }
        }

        enc.endEncoding()
        return cmd
    }

    private func makeClearPass(texture: MTLTexture) -> MTLRenderPassDescriptor {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        // #0b0c0c in linear sRGB
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.003347, green: 0.003677, blue: 0.003677, alpha: 1.0)
        return pass
    }

    private func sheetUV(cell: SheetCell, tex: MTLTexture) -> SIMD4<Float> {
        let tw = Float(tex.width)
        let th = Float(tex.height)
        return SIMD4<Float>(Float(cell.x) / tw, Float(cell.y) / th, Float(cell.w) / tw, Float(cell.h) / th)
    }

    private func drawQuad(
        enc: MTLRenderCommandEncoder,
        rect: SIMD4<Float>,
        uv: SIMD4<Float>,
        vp: SIMD2<Float>,
        alpha: Float,
        premultiplied: Bool,
        texture: MTLTexture
    ) {
        var u = QuadUniforms(
            rect: rect,
            uvRect: uv,
            viewport: vp,
            alpha: alpha,
            premultiplied: premultiplied ? 1.0 : 0.0,
            solidColor: SIMD4<Float>(0, 0, 0, 1),
            useSolid: 0.0
        )
        enc.setVertexBytes(&u, length: MemoryLayout<QuadUniforms>.stride, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<QuadUniforms>.stride, index: 0)
        enc.setFragmentTexture(texture, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private func drawSolid(enc: MTLRenderCommandEncoder, rect: SIMD4<Float>, vp: SIMD2<Float>, color: SIMD4<Float>, alpha: Float) {
        var u = QuadUniforms(
            rect: rect,
            uvRect: SIMD4<Float>(0, 0, 1, 1),
            viewport: vp,
            alpha: alpha,
            premultiplied: 0.0,
            solidColor: color,
            useSolid: 1.0
        )
        enc.setVertexBytes(&u, length: MemoryLayout<QuadUniforms>.stride, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<QuadUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private func parseHex(_ hex: String) -> SIMD4<Float> {
        let s = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard s.count == 6, let val = UInt32(s, radix: 16) else {
            return SIMD4<Float>(0.15, 0.15, 0.14, 1.0)
        }
        let r = Float((val >> 16) & 0xFF) / 255.0
        let g = Float((val >> 8) & 0xFF) / 255.0
        let b = Float(val & 0xFF) / 255.0
        // Approximate sRGB -> linear
        return SIMD4<Float>(pow(r, 2.2), pow(g, 2.2), pow(b, 2.2), 1.0)
    }
}
