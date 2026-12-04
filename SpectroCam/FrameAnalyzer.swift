@preconcurrency import AVFoundation
import QuartzCore

/// What one analyzed camera frame contains. Positions are normalized 0...1 in the portrait frame,
/// which matches the on-screen preview.
struct FrameStats: Sendable {
    var time = 0.0
    var width = 0, height = 0
    var gridW = 0, gridH = 0

    /// Median and maximum of the per-cell brightest channel (0...255).
    var bg = 0, peak = 0
    var hasSignal = false

    /// Cells that are clearly colored (part of the spectrum) or bright but white (zero-order reflection, or blown out).
    var colored = 0, white = 0
    /// Colored cells with a channel at 250+.
    var clipped = 0
    /// 98th percentile brightness of the colored cells.
    var p98 = 0

    /// Brightness-weighted center and 2–98 % extent of the colored cells.
    var cx = 0.5, cy = 0.5
    var minX = 0.0, maxX = 0.0, minY = 0.0, maxY = 0.0
    /// Colored cells touching each frame edge.
    var edgeL = 0, edgeR = 0, edgeT = 0, edgeB = 0
    /// Center of the white cells, if any.
    var wx = 0.5, wy = 0.5

    /// Direction from the blue end to the red end, degrees in screen coordinates (y down).
    var axisDeg: Double?
    var axisFresh = false

    var analysisMs = 0.0
    /// Coarse text picture of the frame, for debugging.
    var grid = ""
    /// Brightest R, G, B along the dispersion axis (blue end first), hex bytes.
    var profile = ""

    /// Brightness of the smooth glow (80th pct of the local background) — stray light lighting the box.
    var glow = 0
    /// Strongest rise of any cell above its surroundings.
    var maxResidual = 0
    /// Spread of hues in the rainbow (deg) and how well a straight color order explains them (0...1).
    var hueSpread = 0.0
    var axisFit = 0.0
    /// Separate colored groups seen, and how saturated the chosen one is (a real spectrum is very saturated).
    var groups = 0
    /// nm per pixel along the streak, and whether this frame measured it (vs. a saved value).
    var dispersion = 0.0
    var calibrated = false
    var meanChroma = 0.0
    /// Brightness summed by estimated wavelength (Spectrum.count bins, 400–700 nm).
    var spectrum: [Double] = []
}

/// Runs on the camera's video queue. Splits each frame into 8×8 px cells, keeps the brightest pixel
/// of each cell (so thin emission lines are not averaged away), then finds the rainbow in that grid.
final class FrameAnalyzer: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    var onStats: (@Sendable (FrameStats) -> Void)?
    /// Last known dispersion direction; kept between runs because line sources can't reveal it.
    var knownAxis: Double?
    /// Last measured nm per pixel; lets a single-line source (sodium) be placed on the axis.
    var knownDispersion: Double?

    private let cell = 8
    private var last = 0.0
    private let t0 = CACurrentMediaTime()

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let now = CACurrentMediaTime()
        guard now - last >= 0.09, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        last = now
        var s = analyze(pb)
        s.time = now - t0
        s.analysisMs = (CACurrentMediaTime() - now) * 1000
        onStats?(s)
    }

    private func analyze(_ pb: CVPixelBuffer) -> FrameStats {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        var s = FrameStats()
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        s.width = w
        s.height = h
        guard let raw = CVPixelBufferGetBaseAddress(pb) else { return s }
        let base = raw.assumingMemoryBound(to: UInt8.self)
        let gw = w / cell, gh = h / cell, n = gw * gh
        s.gridW = gw
        s.gridH = gh
        guard n > 0 else { return s }

        // 1. Brightest pixel per cell (every 2nd pixel and row).
        var R = [UInt8](repeating: 0, count: n), G = R, B = R, M = R
        var hist = [Int](repeating: 0, count: 256)
        for gy in 0..<gh {
            for gx in 0..<gw {
                var best = 0, br = 0, bgn = 0, bb = 0
                var y = gy * cell
                while y < gy * cell + cell {
                    let row = base + y * bpr + gx * cell * 4
                    var x = 0
                    while x < cell {
                        let p = row + x * 4
                        let b = Int(p[0]), g = Int(p[1]), r = Int(p[2])
                        let m = max(r, max(g, b))
                        if m > best { best = m; br = r; bgn = g; bb = b }
                        x += 2
                    }
                    y += 2
                }
                let i = gy * gw + gx
                R[i] = UInt8(br); G[i] = UInt8(bgn); B[i] = UInt8(bb); M[i] = UInt8(best)
                hist[best] += 1
            }
        }

        s.bg = percentile(hist, n, 0.5)
        s.peak = percentile(hist, n, 1.0)

        // 2. Local background over ~100 px (6 cells each way). The slit's spectrum is a thin, sharp
        //    streak; the soft rainbows from light reaching the CD other ways, and glow on the
        //    cardboard, change slowly and cancel out.
        let r = 6
        var integral = [Int](repeating: 0, count: (gw + 1) * (gh + 1))
        for y in 0..<gh {
            var rowSum = 0
            for x in 0..<gw {
                rowSum += Int(M[y * gw + x])
                integral[(y + 1) * (gw + 1) + x + 1] = integral[y * (gw + 1) + x + 1] + rowSum
            }
        }
        var residual = [Int](repeating: 0, count: n)
        var chroma = [Double](repeating: 0, count: n)
        var lhist = [Int](repeating: 0, count: 256)
        var maxResidual = 0, maxColorResidual = 0
        for y in 0..<gh {
            let y0 = max(0, y - r), y1 = min(gh, y + r + 1)
            for x in 0..<gw {
                let x0 = max(0, x - r), x1 = min(gw, x + r + 1)
                let sum = integral[y1 * (gw + 1) + x1] - integral[y0 * (gw + 1) + x1]
                    - integral[y1 * (gw + 1) + x0] + integral[y0 * (gw + 1) + x0]
                let i = y * gw + x
                let mean = sum / ((y1 - y0) * (x1 - x0))
                lhist[min(mean, 255)] += 1
                let d = Int(M[i]) - mean
                residual[i] = d
                let m = Int(M[i])
                if m > 0 {
                    chroma[i] = Double(m - min(Int(R[i]), min(Int(G[i]), Int(B[i])))) / Double(m)
                }
                if d > maxResidual { maxResidual = d }
                if chroma[i] >= 0.4, d > maxColorResidual { maxColorResidual = d }
            }
        }
        s.glow = percentile(lhist, n, 0.8)
        s.maxResidual = maxResidual
        s.hasSignal = maxResidual >= 30
        let thresh = max(15, maxColorResidual / 5)

        // 3. Strongly colored cells that stand out, grouped (1-cell gaps allowed). The strongest
        //    group is taken as the spectrum; everything else is ignored.
        var candidate = [Bool](repeating: false, count: n)
        for i in 0..<n where residual[i] >= thresh {
            if chroma[i] >= 0.4 {
                candidate[i] = true
            } else if chroma[i] < 0.3 {
                s.white += 1
                s.wx += Double(i % gw)
                s.wy += Double(i / gw)
            }
        }
        if s.white > 0 {
            s.wx = (s.wx / Double(s.white) + 0.5) / Double(gw)
            s.wy = (s.wy / Double(s.white) + 0.5) / Double(gh)
        } else {
            s.wx = 0.5
            s.wy = 0.5
        }
        var seen = [Bool](repeating: false, count: n)
        var best: [Int] = [], bestScore = 0
        for start in 0..<n where candidate[start] && !seen[start] {
            seen[start] = true
            var comp = [start], k = 0, score = 0
            while k < comp.count {
                let i = comp[k]
                k += 1
                score += residual[i]
                let x = i % gw, y = i / gw
                for ny in max(0, y - 2)...min(gh - 1, y + 2) {
                    for nx in max(0, x - 2)...min(gw - 1, x + 2) {
                        let j = ny * gw + nx
                        if candidate[j] && !seen[j] {
                            seen[j] = true
                            comp.append(j)
                        }
                    }
                }
            }
            s.groups += 1
            if score > bestScore {
                bestScore = score
                best = comp
            }
        }
        let coloredIdx = best.count >= 3 ? best : []
        s.colored = coloredIdx.count
        if !coloredIdx.isEmpty {
            s.meanChroma = coloredIdx.reduce(0.0) { $0 + chroma[$1] } / Double(coloredIdx.count)
        }

        // 4. Rainbow position, extent, brightness and color order.
        if !coloredIdx.isEmpty {
            var chist = [Int](repeating: 0, count: 256)
            var sw = 0.0, sx = 0.0, sy = 0.0
            var xs: [Int] = [], ys: [Int] = []
            xs.reserveCapacity(coloredIdx.count)
            ys.reserveCapacity(coloredIdx.count)
            var hues: [(x: Double, y: Double, h: Double, w: Double)] = []
            let margin = 2
            for i in coloredIdx {
                let m = Int(M[i]), gx = i % gw, gy = i / gw
                chist[m] += 1
                if Int(R[i]) >= 250 || Int(G[i]) >= 250 || Int(B[i]) >= 250 { s.clipped += 1 }
                let wt = Double(residual[i])
                sw += wt; sx += wt * Double(gx); sy += wt * Double(gy)
                xs.append(gx); ys.append(gy)
                if gx < margin { s.edgeL += 1 }
                if gx >= gw - margin { s.edgeR += 1 }
                if gy < margin { s.edgeT += 1 }
                if gy >= gh - margin { s.edgeB += 1 }
                var hue = Self.hue(Int(R[i]), Int(G[i]), Int(B[i]))
                if hue >= 300 { hue -= 360 }  // magenta-ish counts as red
                hues.append((Double(gx), Double(gy), hue, wt))
            }
            s.p98 = percentile(chist, coloredIdx.count, 0.98)
            s.cx = (sx / sw + 0.5) / Double(gw)
            s.cy = (sy / sw + 0.5) / Double(gh)
            xs.sort(); ys.sort()
            let lo = Int(Double(xs.count - 1) * 0.02), hi = Int(Double(xs.count - 1) * 0.98)
            s.minX = Double(xs[lo]) / Double(gw)
            s.maxX = Double(xs[hi] + 1) / Double(gw)
            s.minY = Double(ys[lo]) / Double(gh)
            s.maxY = Double(ys[hi] + 1) / Double(gh)

            // Dispersion direction: fit hue as a plane over position; red is where hue falls.
            if hues.count >= 6 {
                let mx = sx / sw, my = sy / sw
                var mh = 0.0
                for c in hues { mh += c.w * c.h }
                mh /= sw
                var sxx = 0.0, syy = 0.0, sxy = 0.0, sxh = 0.0, syh = 0.0, shh = 0.0
                for c in hues {
                    let dx = c.x - mx, dy = c.y - my, dh = c.h - mh
                    sxx += c.w * dx * dx; syy += c.w * dy * dy; sxy += c.w * dx * dy
                    sxh += c.w * dx * dh; syh += c.w * dy * dh; shh += c.w * dh * dh
                }
                let det = sxx * syy - sxy * sxy
                let hueSD = (shh / sw).squareRoot()
                s.hueSpread = hueSD
                if det > 0, hueSD >= 20 {
                    let a = (syy * sxh - sxy * syh) / det
                    let b = (sxx * syh - sxy * sxh) / det
                    let explained = (a * sxh + b * syh) / shh
                    s.axisFit = explained
                    if explained >= 0.3 {
                        knownAxis = atan2(-b, -a) * 180 / .pi
                        s.axisFresh = true
                    }
                }
            }

            // 5. Read the spectrum along the streak, pixel by pixel, like a real spectrometer.
            let px = Double(cell)
            let cxp = (sx / sw + 0.5) * px, cyp = (sy / sw + 0.5) * px
            var vxx = 0.0, vyy = 0.0, vxy = 0.0
            for c in hues {
                let dx = (c.x + 0.5) * px - cxp, dy = (c.y + 0.5) * px - cyp
                vxx += c.w * dx * dx; vyy += c.w * dy * dy; vxy += c.w * dx * dy
            }
            vxx /= sw; vyy /= sw; vxy /= sw
            let half = (vxx + vyy) / 2, root = ((vxx - vyy) * (vxx - vyy) / 4 + vxy * vxy).squareRoot()
            let major = half + root, minor = max(half - root, 4)
            var angle = 0.5 * atan2(2 * vxy, vxx - vyy)
            // A single line (sodium) is a short dash across the dispersion: use the saved direction.
            let broad = major / minor > 4 && s.hueSpread >= 20
            if !broad, let k = knownAxis { angle = k * .pi / 180 }
            let halfLen = min(2.2 * major.squareRoot() + 120, 700)
            let halfWid = min(40, max(6, 2 * minor.squareRoot()))
            let profile = sampleStreak(base: base, bpr: bpr, w: w, h: h, cx: cxp, cy: cyp,
                                       angle: angle, halfLen: halfLen, halfWid: halfWid)
            let cal = calibrate(profile)
            if cal.ok {
                knownDispersion = abs(cal.slope)
                s.calibrated = true
            }
            s.dispersion = cal.slope
            s.spectrum = resample(profile, offset: cal.offset, slope: s.dispersion)
            s.profile = describe(profile, cal: cal)
        }
        s.axisDeg = knownAxis

        s.grid = makeGrid(M: M, R: R, G: G, B: B, residual: residual, gw: gw, gh: gh, thresh: thresh)
        return s
    }

    // MARK: - Helpers

    private func percentile(_ hist: [Int], _ total: Int, _ q: Double) -> Int {
        if q >= 1 { return hist.lastIndex(where: { $0 > 0 }) ?? 0 }
        let target = Int(Double(total) * q)
        var acc = 0
        for v in 0..<256 {
            acc += hist[v]
            if acc > target { return v }
        }
        return 255
    }

    static func hue(_ r: Int, _ g: Int, _ b: Int) -> Double {
        let mx = max(r, g, b), mn = min(r, g, b)
        let d = Double(mx - mn)
        guard d > 0 else { return 0 }
        var h: Double
        if mx == r { h = Double(g - b) / d } else if mx == g { h = 2 + Double(b - r) / d } else { h = 4 + Double(r - g) / d }
        h *= 60
        return h < 0 ? h + 360 : h
    }

    /// One character per 4×4 cells (32 px), showing cells that stand out from their surroundings.
    /// Background: ' ' dark, '.' dim, ':' glowing. R O Y G C B V hue (lowercase = dim),
    /// w/W white, # clipped color, @ clipped white.
    private func makeGrid(M: [UInt8], R: [UInt8], G: [UInt8], B: [UInt8], residual: [Int],
                          gw: Int, gh: Int, thresh: Int) -> String {
        let block = 4
        var out = ""
        out.reserveCapacity((gw / block + 1) * (gh / block + 1))
        var by = 0
        while by < gh {
            var bx = 0
            while bx < gw {
                var best = Int.min, bi = 0
                for y in by..<min(by + block, gh) {
                    for x in bx..<min(bx + block, gw) {
                        let i = y * gw + x
                        if residual[i] > best { best = residual[i]; bi = i }
                    }
                }
                let m = Int(M[bi])
                let mn = min(Int(R[bi]), min(Int(G[bi]), Int(B[bi])))
                let ch: Character
                if best < thresh {
                    ch = m >= 40 ? ":" : m >= 15 ? "." : " "
                } else if Double(m - mn) >= 0.3 * Double(m) {
                    if m >= 250 {
                        ch = "#"
                    } else {
                        let hue = Self.hue(Int(R[bi]), Int(G[bi]), Int(B[bi]))
                        let letter: Character = hue < 15 || hue >= 330 ? "R" : hue < 40 ? "O" : hue < 70 ? "Y"
                            : hue < 160 ? "G" : hue < 200 ? "C" : hue < 250 ? "B" : "V"
                        ch = m < 128 ? Character(letter.lowercased()) : letter
                    }
                } else {
                    ch = m >= 250 ? "@" : m < 128 ? "w" : "W"
                }
                out.append(ch)
                bx += block
            }
            out.append("\n")
            by += block
        }
        return out
    }

    // MARK: - Streak sampling

    /// sRGB → linear light, so dim parts aren't exaggerated by the camera's tone curve.
    private static let linear: [Double] = (0..<256).map { pow(Double($0) / 255, 2.2) }

    struct StreakProfile {
        var r: [Double] = [], g: [Double] = [], b: [Double] = []
        var clipped: [Bool] = []
        var halfLen = 0.0
    }

    /// Average color across the streak at every pixel along it, minus the background just beside it.
    private func sampleStreak(base: UnsafeMutablePointer<UInt8>, bpr: Int, w: Int, h: Int,
                              cx: Double, cy: Double, angle: Double, halfLen: Double, halfWid: Double) -> StreakProfile {
        let ux = cos(angle), uy = sin(angle), vx = -uy, vy = ux
        let n = Int(2 * halfLen)
        var p = StreakProfile()
        p.halfLen = halfLen
        p.r = [Double](repeating: 0, count: n); p.g = p.r; p.b = p.r
        p.clipped = [Bool](repeating: false, count: n)
        let lin = Self.linear
        func pixel(_ x: Double, _ y: Double) -> (Double, Double, Double, Bool)? {
            let xi = Int(x), yi = Int(y)
            guard xi >= 0, yi >= 0, xi < w, yi < h else { return nil }
            let q = base + yi * bpr + xi * 4
            return (lin[Int(q[2])], lin[Int(q[1])], lin[Int(q[0])], q[0] >= 250 || q[1] >= 250 || q[2] >= 250)
        }
        for k in 0..<n {
            let t = Double(k) - halfLen
            let ox = cx + t * ux, oy = cy + t * uy
            var sr = 0.0, sg = 0.0, sb = 0.0, c = 0.0
            var q = -halfWid
            while q <= halfWid {
                if let px = pixel(ox + q * vx, oy + q * vy) {
                    sr += px.0; sg += px.1; sb += px.2; c += 1
                    if px.3 { p.clipped[k] = true }
                }
                q += 2
            }
            var br = 0.0, bg = 0.0, bb = 0.0, bc = 0.0
            for side in [-1.0, 1.0] {
                var d = halfWid + 10
                while d <= halfWid + 22 {
                    if let px = pixel(ox + side * d * vx, oy + side * d * vy) {
                        br += px.0; bg += px.1; bb += px.2; bc += 1
                    }
                    d += 4
                }
            }
            guard c > 0 else { continue }
            let bgR = bc > 0 ? br / bc : 0, bgG = bc > 0 ? bg / bc : 0, bgB = bc > 0 ? bb / bc : 0
            p.r[k] = max(0, sr / c - bgR)
            p.g[k] = max(0, sg / c - bgG)
            p.b[k] = max(0, sb / c - bgB)
        }
        return p
    }

    struct Calibration {
        var ok = false
        /// wavelength = offset + slope × (pixel index along the profile)
        var offset = 550.0
        var slope = 1.3
        var points = 0
        var span = 0.0
        var r2 = 0.0
    }

    /// Fits wavelength vs. position from the hues along the streak's middle (cyan to yellow, where
    /// hue pins wavelength down best). For a single line it can't, and falls back to the saved slope.
    private func calibrate(_ p: StreakProfile) -> Calibration {
        var cal = Calibration()
        let n = p.r.count
        guard n > 0 else { return cal }
        let total = (0..<n).map { p.r[$0] + p.g[$0] + p.b[$0] }
        let peak = total.max() ?? 0
        guard peak > 0 else { return cal }
        var sw = 0.0, sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0, syy = 0.0
        var lmin = 1e9, lmax = -1e9
        var brightest = 0
        for k in 0..<n {
            if total[k] > total[brightest] { brightest = k }
            guard total[k] > 0.15 * peak, !p.clipped[k] else { continue }
            let mx = max(p.r[k], p.g[k], p.b[k]), mn = min(p.r[k], p.g[k], p.b[k])
            guard mx > 0, (mx - mn) / mx >= 0.5 else { continue }
            let hue = Spectrum.hue(p.r[k], p.g[k], p.b[k])
            guard (35...235).contains(hue) else { continue }
            let l = Spectrum.wavelength(forHue: hue)
            let wt = total[k]
            let x = Double(k)
            sw += wt; sx += wt * x; sy += wt * l
            sxx += wt * x * x; sxy += wt * x * l; syy += wt * l * l
            lmin = min(lmin, l); lmax = max(lmax, l)
            cal.points += 1
        }
        if cal.points >= 15 {
            let vx = sxx / sw - pow(sx / sw, 2), vy = syy / sw - pow(sy / sw, 2)
            let cxy = sxy / sw - (sx / sw) * (sy / sw)
            if vx > 0, vy > 0 {
                let slope = cxy / vx
                cal.r2 = cxy * cxy / (vx * vy)
                cal.span = lmax - lmin
                if cal.r2 >= 0.6, cal.span >= 60, (0.3...5).contains(abs(slope)) {
                    cal.ok = true
                    cal.slope = slope
                    cal.offset = sy / sw - slope * sx / sw
                    return cal
                }
            }
        }
        // Single line or too little color: place the brightest point by its hue, use the saved slope.
        let k = brightest
        let l = Spectrum.wavelength(forHue: Spectrum.hue(p.r[k], p.g[k], p.b[k]))
        cal.slope = knownDispersion ?? 1.3
        cal.offset = l - cal.slope * Double(k)
        return cal
    }

    /// Profile → brightness at each spectrum bin (400–700 nm), by linear interpolation.
    private func resample(_ p: StreakProfile, offset: Double, slope: Double) -> [Double] {
        let n = p.r.count
        guard n > 1 else { return [] }
        let total = (0..<n).map { p.r[$0] + p.g[$0] + p.b[$0] }
        return (0..<Spectrum.count).map { i in
            let x = (Spectrum.wavelength(ofBin: i) - offset) / slope
            guard x >= 0, x <= Double(n - 1) else { return 0 }
            let k = Int(x), f = x - Double(k)
            return k + 1 < n ? total[k] * (1 - f) + total[k + 1] * f : total[k]
        }
    }

    private func describe(_ p: StreakProfile, cal: Calibration) -> String {
        let n = p.r.count
        guard n > 0 else { return "" }
        let bins = 48
        func down(_ a: [Double]) -> String {
            let m = max(p.r.max() ?? 0, p.g.max() ?? 0, p.b.max() ?? 0, 1e-9)
            return (0..<bins).map { j -> String in
                let lo = j * n / bins, hi = max(lo + 1, (j + 1) * n / bins)
                let v = a[lo..<min(hi, n)].max() ?? 0
                return String(format: "%02x", Int(v / m * 255))
            }.joined(separator: " ")
        }
        let clipped = p.clipped.filter { $0 }.count
        return String(format: "streak %d px; fit %@ points %d span %.0fnm r2 %.2f slope %.2fnm/px; clipped %d px\n",
                      n, cal.ok ? "OK" : "fallback", cal.points, cal.span, cal.r2, cal.slope, clipped)
            + "R " + down(p.r) + "\nG " + down(p.g) + "\nB " + down(p.b)
    }
}
