import Foundation
import CoreGraphics

// MARK: - Catalogue JSON Model

struct SheetCell: Codable {
    let sheet: Int
    let x: Double
    let y: Double
    let w: Double
    let h: Double
}

struct WallWork: Codable {
    let i: Int
    let hour: Int
    let key: String
    let title: String
    let sub: String
    let who: String
    let date: String
    let year: Int
    let place: String
    let kind: String
    let license: String
    let ratio: Double
    let imgW: Int
    let imgH: Int
    let tone: String
    let src: String
    let thumb: String
    let cell: SheetCell
}

struct WallCatalogue: Codable {
    let version: Int
    let count: Int
    let perHour: Int
    let cell: Int
    let sheets: [String]
    let works: [WallWork]
}

struct Box {
    let x: Double
    let y: Double
    let w: Double
    let h: Double
}

struct FriezeLayout {
    let boxes: [Box]
    let w: Double
    let h: Double
    let down: Bool
}

struct CameraView {
    var cx: Double
    var cy: Double
    var worldWidth: Double
}

enum CyclePhase {
    case settling
    case holding
    case steppingBack
    case drifting
}

struct FramePlan {
    let workIndex: Int
    let nextWorkIndex: Int
    let view: CameraView
    let hush: Double
    let captionOpacity: Double
    let nowStampOpacity: Double
    let bottomShadeOpacity: Double
    let phase: CyclePhase
    let isStaticHold: Bool
    let timeText: String
    let dateText: String
}

// MARK: - Exact Publico Frieze & van Wijk-Nuij Flight (ported verbatim from src/lib/frieze.ts)

enum WallMath {
    static let cycleSeconds: Double = 36.0
    static let tGlide: Double = 7.0
    static let tHold: Double = 23.0
    static let tBack: Double = 29.0

    @inline(__always)
    static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
        return max(lo, min(hi, v))
    }

    @inline(__always)
    static func mix(_ a: Double, _ b: Double, _ t: Double) -> Double {
        return a + (b - a) * t
    }

    @inline(__always)
    static func smoothstep(_ v: Double, _ a: Double, _ b: Double) -> Double {
        let t = clamp((v - a) / (b - a), 0.0, 1.0)
        return t * t * (3.0 - 2.0 * t)
    }

    @inline(__always)
    static func easeInOutCubic(_ t: Double) -> Double {
        let u = clamp(t, 0.0, 1.0)
        return u < 0.5 ? 4.0 * u * u * u : 1.0 - pow(-2.0 * u + 2.0, 3.0) / 2.0
    }

    @inline(__always)
    static func easeInOutSine(_ t: Double) -> Double {
        let u = clamp(t, 0.0, 1.0)
        return -(cos(.pi * u) - 1.0) / 2.0
    }

    private struct Lane {
        let from: Int
        let to: Int
        let breadth: Double
    }

    private static func lanes(shape: [Double], length: Double, breadth: Double, gap: Double) -> [Lane] {
        var out: [Lane] = []
        var from = 0
        var sum = 0.0
        for i in 0..<shape.count {
            sum += shape[i]
            let n = Double(i - from + 1)
            let fit = (length - gap * (n - 1.0)) / sum
            if fit <= breadth {
                out.append(Lane(from: from, to: i + 1, breadth: fit))
                from = i + 1
                sum = 0.0
            }
        }
        if from < shape.count {
            out.append(Lane(from: from, to: shape.count, breadth: breadth))
        }
        return out
    }

    static func frieze(ratios: [Double], aspect: Double, gap: Double = 14.0, size: Double = 1000.0) -> FriezeLayout {
        let down = aspect < 1.0
        let length = size
        let goal = down ? size / aspect : size * aspect
        let shape = ratios.map { down ? $0 : 1.0 / $0 }

        func extent(_ b: Double) -> Double {
            let ls = lanes(shape: shape, length: length, breadth: b, gap: gap)
            var t = -gap
            for l in ls { t += l.breadth + gap }
            return t
        }

        var best = length
        var miss = Double.infinity
        var b = length / 200.0
        while b < length {
            let d = abs(extent(b) - goal)
            if d < miss {
                miss = d
                best = b
            }
            b *= 1.004
        }

        var boxes: [Box] = []
        boxes.reserveCapacity(ratios.count)
        var across = 0.0
        for l in lanes(shape: shape, length: length, breadth: best, gap: gap) {
            var along = 0.0
            for i in l.from..<l.to {
                let run = shape[i] * l.breadth
                if down {
                    boxes.append(Box(x: along, y: across, w: run, h: l.breadth))
                } else {
                    boxes.append(Box(x: across, y: along, w: l.breadth, h: run))
                }
                along += run + gap
            }
            across += l.breadth + gap
        }
        across = max(0.0, across - gap)
        return FriezeLayout(
            boxes: boxes,
            w: down ? length : across,
            h: down ? across : length,
            down: down
        )
    }

    static func flight(from a: CameraView, to b: CameraView, t: Double) -> CameraView {
        if t <= 0.0 { return a }
        if t >= 1.0 { return b }
        let rho = 1.3
        let dx = b.cx - a.cx
        let dy = b.cy - a.cy
        let d2 = dx * dx + dy * dy
        let d = sqrt(d2)
        if d < 1e-6 * max(a.worldWidth, b.worldWidth) {
            let S = log(b.worldWidth / a.worldWidth) / rho
            return CameraView(
                cx: a.cx + t * dx,
                cy: a.cy + t * dy,
                worldWidth: a.worldWidth * exp(rho * t * S)
            )
        }
        func k(_ w: Double, _ s: Double) -> Double {
            let q = (b.worldWidth * b.worldWidth - a.worldWidth * a.worldWidth + s * pow(rho, 4.0) * d2)
                / (2.0 * w * rho * rho * d)
            return log(sqrt(q * q + 1.0) - q)
        }
        let r0 = k(a.worldWidth, 1.0)
        let r1 = k(b.worldWidth, -1.0)
        let S = (r1 - r0) / rho
        let s = t * S
        let u = (a.worldWidth / (rho * rho * d)) * (cosh(r0) * tanh(rho * s + r0) - sinh(r0))
        return CameraView(
            cx: a.cx + u * dx,
            cy: a.cy + u * dy,
            worldWidth: (a.worldWidth * cosh(r0)) / cosh(rho * s + r0)
        )
    }

    // MARK: - Deterministic Date-Seeded Hourly Permutation (FNV-1a + Mulberry32)

    static func fnv1a(_ str: String) -> UInt32 {
        var h: UInt32 = 2166136261
        for byte in str.utf8 {
            h ^= UInt32(byte)
            h = h &* 16777619
        }
        return h
    }

    static func hourPermutation(dateKey: String, hour: Int) -> [Int] {
        var a = fnv1a("publico-wall|\(dateKey)|h\(hour)")
        func nextRandom() -> Double {
            a = a &+ 0x6D2B79F5
            var t = (a ^ (a >> 15)) &* (1 | a)
            t = (t &+ ((t ^ (t >> 7)) &* (61 | t))) ^ t
            return Double(t ^ (t >> 14)) / 4294967296.0
        }
        var p = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]
        for i in stride(from: p.count - 1, through: 1, by: -1) {
            let j = Int(floor(nextRandom() * Double(i + 1)))
            p.swapAt(i, j)
        }
        return p
    }
}

// MARK: - Wall Choreography Engine

final class WallChoreographer {
    let catalogue: WallCatalogue
    private(set) var layout: FriezeLayout
    private(set) var viewWidth: Double = 1440
    private(set) var viewHeight: Double = 900
    private(set) var scaleFactor: Double = 2.0
    private(set) var zAll: Double = 1.0

    private var permCache: [String: [Int]] = [:]
    private let calendar = Calendar.current
    private let monthNames = [
        "January", "February", "March", "April", "May", "June",
        "July", "August", "September", "October", "November", "December"
    ]

    init(catalogue: WallCatalogue) {
        self.catalogue = catalogue
        self.layout = WallMath.frieze(ratios: catalogue.works.map(\.ratio), aspect: 16.0 / 10.0)
        hang(width: 1440, height: 900, scale: 2.0)
    }

    func hang(width: Double, height: Double, scale: Double) {
        viewWidth = max(200, width)
        viewHeight = max(200, height)
        scaleFactor = max(1.0, min(3.0, scale))
        let padX = viewWidth * 0.04
        let padY = viewHeight * 0.06
        let rw = max(160, viewWidth - 2.0 * padX)
        let rh = max(160, viewHeight - 2.0 * padY)
        layout = WallMath.frieze(ratios: catalogue.works.map(\.ratio), aspect: rw / rh, gap: 14.0, size: 1000.0)
        zAll = min(rw / layout.w, rh / layout.h)
    }

    private func permutation(dateKey: String, hour: Int) -> [Int] {
        let key = "\(dateKey)|\(hour)"
        if let cached = permCache[key] { return cached }
        let p = WallMath.hourPermutation(dateKey: dateKey, hour: hour)
        if permCache.count > 128 { permCache.removeAll(keepingCapacity: true) }
        permCache[key] = p
        return p
    }

    private func nearView(for index: Int) -> CameraView {
        let w = catalogue.works[index]
        let box = layout.boxes[index]
        let topRoom = WallMath.clamp(viewHeight * 0.06, 36.0, 70.0)
        let bottomRoom = viewWidth < 700.0 ? 230.0 : WallMath.clamp(viewHeight * 0.27, 190.0, 290.0)
        let availW = viewWidth * (viewWidth < 700.0 ? 0.94 : 0.80)
        let availH = max(160.0, viewHeight - topRoom - bottomRoom)
        let zFit = min(availW / box.w, availH / box.h)
        // Strict no-upscale guard: never draw wider or taller than native image pixels
        let zMaxNoUpscale = min(Double(w.imgW) / (box.w * scaleFactor), Double(w.imgH) / (box.h * scaleFactor))
        let z = min(zFit, zMaxNoUpscale)
        let yOffsetPx = (bottomRoom - topRoom) / 2.0
        return CameraView(
            cx: box.x + box.w / 2.0,
            cy: box.y + box.h / 2.0 + yOffsetPx / z,
            worldWidth: viewWidth / z
        )
    }

    private func wallAllView() -> CameraView {
        CameraView(cx: layout.w / 2.0, cy: layout.h / 2.0, worldWidth: viewWidth / zAll)
    }

    private func wideView(for index: Int, fullWall: Bool) -> CameraView {
        if fullWall { return wallAllView() }
        let box = layout.boxes[index]
        let zMid = zAll * 2.35
        let hw = viewWidth / 2.0 / zMid
        let hh = viewHeight / 2.0 / zMid
        let cx = WallMath.clamp(box.x + box.w / 2.0, min(layout.w / 2.0, hw * 0.92), max(layout.w / 2.0, layout.w - hw * 0.92))
        let cy = WallMath.clamp(box.y + box.h / 2.0, min(layout.h / 2.0, hh * 0.92), max(layout.h / 2.0, layout.h - hh * 0.92))
        return CameraView(cx: cx, cy: cy, worldWidth: viewWidth / zMid)
    }

    private func driftMidpoint(for index: Int, fullWall: Bool) -> CameraView {
        let v = wideView(for: index, fullWall: fullWall)
        if fullWall { return v }
        let box = layout.boxes[index]
        let leadX = layout.down ? 0.0 : -box.w * 0.65
        let leadY = layout.down ? -box.h * 0.65 : 0.0
        let z = viewWidth / v.worldWidth
        let hw = viewWidth / 2.0 / z
        let hh = viewHeight / 2.0 / z
        return CameraView(
            cx: WallMath.clamp(v.cx + leadX, min(layout.w / 2.0, hw * 0.92), max(layout.w / 2.0, layout.w - hw * 0.92)),
            cy: WallMath.clamp(v.cy + leadY, min(layout.h / 2.0, hh * 0.92), max(layout.h / 2.0, layout.h - hh * 0.92)),
            worldWidth: v.worldWidth
        )
    }

    func plan(at date: Date, breathe: Bool) -> FramePlan {
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond], from: date)
        let yr = comps.year ?? 2026
        let mo = comps.month ?? 1
        let dy = comps.day ?? 1
        let hr = comps.hour ?? 0
        let mi = comps.minute ?? 0
        let sc = Double(comps.second ?? 0) + Double(comps.nanosecond ?? 0) / 1_000_000_000.0

        let dateKey = String(format: "%04d-%02d-%02d", yr, mo, dy)
        let secInHour = Double(mi * 60) + sc
        let cycleIdx = Int(floor(secInHour / WallMath.cycleSeconds))
        let localSec = secInHour - Double(cycleIdx) * WallMath.cycleSeconds

        let perHour = catalogue.perHour
        let perm = permutation(dateKey: dateKey, hour: hr)
        let slot = cycleIdx % perHour
        let workIdx = min(catalogue.works.count - 1, hr * perHour + perm[slot])

        // Next work (seamlessly crosses hour boundary and midnight)
        let nextCycle = cycleIdx + 1
        var nextHr = hr
        var nextDateKey = dateKey
        var nextSlot = nextCycle % perHour
        if Double(nextCycle) * WallMath.cycleSeconds >= 3600.0 {
            nextHr = (hr + 1) % 24
            if nextHr == 0, let nextDate = calendar.date(byAdding: .day, value: 1, to: date) {
                let nc = calendar.dateComponents([.year, .month, .day], from: nextDate)
                nextDateKey = String(format: "%04d-%02d-%02d", nc.year ?? yr, nc.month ?? mo, nc.day ?? dy)
            }
            nextSlot = 0
        }
        let nextPerm = permutation(dateKey: nextDateKey, hour: nextHr)
        let nextWorkIdx = min(catalogue.works.count - 1, nextHr * perHour + nextPerm[nextSlot])

        let stepOutFull = (cycleIdx % 5) == 4
        let prevWasFull = ((cycleIdx - 1 + 100) % 5) == 4

        let startView = driftMidpoint(for: workIdx, fullWall: prevWasFull)
        let holdView = nearView(for: workIdx)
        let afterView = wideView(for: workIdx, fullWall: stepOutFull)
        let nextStartView = driftMidpoint(for: nextWorkIdx, fullWall: stepOutFull)

        let view: CameraView
        let hush: Double
        let capAlpha: Double
        let nowAlpha: Double
        let phase: CyclePhase
        var isStaticHold = false

        if localSec < WallMath.tGlide {
            let t = WallMath.easeInOutCubic(localSec / WallMath.tGlide)
            view = WallMath.flight(from: startView, to: holdView, t: t)
            hush = WallMath.smoothstep(t, 0.35, 0.96)
            nowAlpha = 1.0 - WallMath.smoothstep(localSec, 0.5, 1.1)
            capAlpha = WallMath.smoothstep(localSec, WallMath.tGlide - 0.65, WallMath.tGlide + 0.15)
            phase = .settling
        } else if localSec < WallMath.tHold {
            let u = (localSec - WallMath.tGlide) / (WallMath.tHold - WallMath.tGlide)
            let breath = breathe ? (1.0 + 0.012 * sin(u * .pi)) : 1.0
            view = CameraView(cx: holdView.cx, cy: holdView.cy, worldWidth: holdView.worldWidth * breath)
            hush = 1.0
            let fadeIn = WallMath.smoothstep(localSec, WallMath.tGlide - 0.65, WallMath.tGlide + 0.35)
            let fadeOut = 1.0 - WallMath.smoothstep(localSec, WallMath.tHold - 1.35, WallMath.tHold - 0.85)
            capAlpha = min(fadeIn, fadeOut)
            nowAlpha = 0.0
            phase = .holding
            isStaticHold = !breathe && localSec > (WallMath.tGlide + 0.6) && localSec < (WallMath.tHold - 1.5)
        } else if localSec < WallMath.tBack {
            let t = WallMath.easeInOutCubic((localSec - WallMath.tHold) / (WallMath.tBack - WallMath.tHold))
            view = WallMath.flight(from: holdView, to: afterView, t: t)
            hush = 1.0 - WallMath.smoothstep(t, 0.04, 0.65)
            capAlpha = 0.0
            nowAlpha = WallMath.smoothstep(t, 0.50, 0.85)
            phase = .steppingBack
        } else {
            let t = WallMath.easeInOutSine((localSec - WallMath.tBack) / (WallMath.cycleSeconds - WallMath.tBack))
            view = CameraView(
                cx: WallMath.mix(afterView.cx, nextStartView.cx, t),
                cy: WallMath.mix(afterView.cy, nextStartView.cy, t),
                worldWidth: WallMath.mix(afterView.worldWidth, nextStartView.worldWidth, t)
            )
            hush = 0.0
            capAlpha = 0.0
            nowAlpha = 1.0
            phase = .drifting
        }

        let timeText = String(format: "%02d:%02d", hr, mi)
        let monthName = monthNames[max(0, min(11, mo - 1))]
        let dateText = "\(dy) \(monthName) \(yr)"

        return FramePlan(
            workIndex: workIdx,
            nextWorkIndex: nextWorkIdx,
            view: view,
            hush: hush,
            captionOpacity: capAlpha,
            nowStampOpacity: nowAlpha,
            bottomShadeOpacity: nowAlpha,
            phase: phase,
            isStaticHold: isStaticHold,
            timeText: timeText,
            dateText: dateText
        )
    }
}
