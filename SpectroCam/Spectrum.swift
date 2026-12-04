import Foundation

/// The wavelength grid, a rough model of the phone camera's color response, and the reference
/// lights a measured spectrum is compared with.
///
/// The references are passed through the same camera model, so both sides of a comparison share
/// its distortions.
enum Spectrum {
    static let lo = 400.0, hi = 700.0, step = 5.0
    static let count = Int((hi - lo) / step) + 1

    static func wavelength(ofBin i: Int) -> Double { lo + Double(i) * step }

    // MARK: - Camera color model

    private static func gauss(_ x: Double, _ c: Double, _ s: Double) -> Double {
        exp(-0.5 * pow((x - c) / s, 2))
    }

    /// Rough phone camera response with daylight white balance (red falls off fast past ~630 nm,
    /// as the camera's infrared filter cuts in).
    static func cameraRGB(_ l: Double) -> (r: Double, g: Double, b: Double) {
        (gauss(l, 600, 26) + 0.08 * gauss(l, 420, 15), gauss(l, 540, 45), gauss(l, 455, 30))
    }

    /// Hue in degrees, with magenta/red folded below 0 so it falls steadily from violet (~250) to red (~0).
    static func hue(_ r: Double, _ g: Double, _ b: Double) -> Double {
        let mx = max(r, g, b), mn = min(r, g, b), d = mx - mn
        guard d > 0 else { return 0 }
        var h: Double
        if mx == r { h = (g - b) / d } else if mx == g { h = 2 + (b - r) / d } else { h = 4 + (r - g) / d }
        h *= 60
        if h < 0 { h += 360 }
        if h >= 300 { h -= 360 }
        return h
    }

    /// (hue, wavelength) for 420...700 nm; hue falls as wavelength rises.
    /// Stops where hue stops falling (deep red), since hue can't tell wavelengths apart past there.
    private static let hueTable: [(h: Double, l: Double)] = {
        var t: [(h: Double, l: Double)] = []
        for l in stride(from: 420.0, through: 700, by: 1) {
            let c = cameraRGB(l)
            let h = hue(c.r, c.g, c.b)
            if let last = t.last, h >= last.h { break }
            t.append((h, l))
        }
        return t
    }()

    static func wavelength(forHue h: Double) -> Double {
        let t = hueTable
        if h >= t[0].h { return t[0].l }
        if h <= t[t.count - 1].h { return t[t.count - 1].l }
        var a = 0, b = t.count - 1
        while b - a > 1 {
            let m = (a + b) / 2
            if t[m].h > h { a = m } else { b = m }
        }
        let f = (t[a].h - h) / max(t[a].h - t[b].h, 1e-9)
        return t[a].l + f * (t[b].l - t[a].l)
    }

    static func bin(forWavelength l: Double) -> Int {
        min(count - 1, max(0, Int(((l - lo) / step).rounded())))
    }

    // MARK: - Shaping

    static func blur(_ v: [Double], sigmaNm: Double = 10) -> [Double] {
        let s = sigmaNm / step
        let k = Int(ceil(s * 3))
        let w = (-k...k).map { exp(-0.5 * pow(Double($0) / s, 2)) }
        return v.indices.map { i in
            var sum = 0.0, ws = 0.0
            for j in -k...k where v.indices.contains(i + j) {
                sum += v[i + j] * w[j + k]
                ws += w[j + k]
            }
            return sum / ws
        }
    }

    static func normalized(_ v: [Double]) -> [Double] {
        let m = v.max() ?? 0
        return m > 0 ? v.map { $0 / m } : v
    }

    // MARK: - References

    struct Reference: Identifiable {
        let id: String
        let name: String
        let hint: String
        /// What the camera would make of it, same shape as a measured spectrum.
        let curve: [Double]
    }

    static func planck(_ l: Double, _ t: Double) -> Double {
        let x = 1.4388e7 / (l * t)
        return pow(l / 500, -5) / (exp(x) - 1)
    }

    /// What the phone records along the streak for a light with this true spectrum:
    /// power × the camera's summed color response, blurred like the real streak.
    private static func throughCamera(_ spd: (Double) -> Double) -> [Double] {
        let raw = (0..<count).map { i -> Double in
            let l = wavelength(ofBin: i)
            let c = cameraRGB(l)
            return spd(l) * (c.r + c.g + c.b)
        }
        return normalized(blur(raw, sigmaNm: 8))
    }

    static let references: [Reference] = [
        Reference(id: "inc", name: "Incandescent", hint: "Smooth, rising toward red",
                  curve: throughCamera { planck($0, 2800) }),
        Reference(id: "cool", name: "Cool white LED", hint: "Strong blue spike, gap, broad yellow",
                  curve: throughCamera { gauss($0, 450, 10) + 0.55 * gauss($0, 560, 50) }),
        Reference(id: "warm", name: "Warm white LED", hint: "Small blue spike, broad orange",
                  curve: throughCamera { 0.45 * gauss($0, 450, 10) + gauss($0, 600, 55) }),
        Reference(id: "na", name: "Sodium", hint: "One yellow-orange line at 589 nm",
                  curve: throughCamera { gauss($0, 589, 3) + 0.05 * gauss($0, 568, 3) + 0.05 * gauss($0, 615, 3) }),
        Reference(id: "fl", name: "Fluorescent", hint: "Mercury lines plus red and green phosphor lines; contains mercury",
                  curve: throughCamera {
                      0.15 * gauss($0, 405, 3) + 0.5 * gauss($0, 436, 3) + 0.35 * gauss($0, 487, 4)
                          + gauss($0, 545, 4) + 0.1 * gauss($0, 578, 3) + 0.3 * gauss($0, 587, 5)
                          + 0.9 * gauss($0, 611, 4) + 0.15 * gauss($0, 631, 4)
                  }),
        Reference(id: "hg", name: "Mercury", hint: "Separate violet, blue, green, yellow lines",
                  curve: throughCamera {
                      0.4 * gauss($0, 405, 3) + gauss($0, 436, 3) + 0.1 * gauss($0, 492, 3)
                          + gauss($0, 546, 3) + 0.6 * gauss($0, 578, 4)
                  }),
    ]

    // MARK: - Reading the shape

    /// Wavelengths of clear peaks (at least 15 % of the top, standing 12 % above the dips beside them).
    static func peaks(_ v: [Double]) -> [Double] {
        let c = normalized(blur(v, sigmaNm: 5))
        var out: [(l: Double, h: Double)] = []
        for i in 1..<(c.count - 1) where c[i] >= 0.15 && c[i] >= c[i - 1] && c[i] > c[i + 1] {
            var left = c[i], j = i
            while j > 0 && c[j - 1] <= c[j] + 1e-9 { j -= 1; left = min(left, c[j]) }
            var right = c[i], k = i
            while k < c.count - 1 && c[k + 1] <= c[k] + 1e-9 { k += 1; right = min(right, c[k]) }
            if c[i] - max(left, right) >= 0.12 || (j == 0 && k == c.count - 1) {
                out.append((wavelength(ofBin: i), c[i]))
            }
        }
        return out.sorted { $0.h > $1.h }.prefix(6).map(\.l).sorted()
    }

    /// "Lines at …" when the light is mostly separate bright lines, else "Continuous, brightest near …".
    static func describe(_ v: [Double]) -> String {
        let c = normalized(blur(v, sigmaNm: 5))
        guard let first = c.firstIndex(where: { $0 > 0.1 }), let last = c.lastIndex(where: { $0 > 0.1 }) else { return "" }
        let dark = c[first...last].filter { $0 < 0.1 }.count
        let lines = peaks(v)
        let span = last - first + 1
        if lines.count >= 2 && Double(dark) / Double(span) > 0.3 {
            return "Lines at " + lines.map { String(Int($0)) }.joined(separator: " · ") + " nm"
        }
        if span <= 6, let p = lines.first { return "One line near \(Int(p)) nm" }
        let top = c.indices.max { c[$0] < c[$1] } ?? 0
        return "Continuous, \(Int(wavelength(ofBin: first)))–\(Int(wavelength(ofBin: last))) nm, brightest near \(Int(wavelength(ofBin: top))) nm"
    }

    // MARK: - Matching

    struct Match: Identifiable {
        var id: String { reference.id }
        let reference: Reference
        /// Shape agreement, 0...1.
        let score: Double
        /// The reference curve as fitted (shifted, and for incandescent at the best temperature).
        let curve: [Double]
    }

    /// How far (in bins) a reference may slide to fit; the wavelength scale is only approximate.
    private static let shifts = -4...4

    /// Blackbody curves through the camera, every 100 K. Used for incandescent at any filament temperature.
    private static let filamentCurves: [(t: Double, curve: [Double])] =
        stride(from: 1800.0, through: 7000, by: 100).map { t in (t, throughCamera { planck($0, t) }) }

    private static func shifted(_ v: [Double], by shift: Int) -> [Double] {
        (0..<count).map { i in
            let j = i - shift
            return j >= 0 && j < count ? v[j] : 0
        }
    }

    /// Overall shape, plus where it rises and falls (so a smooth curve and one with a blue spike
    /// and a gap don't look alike), plus the blue spike itself.
    private static func shapeScore(_ m: [Double], _ r: [Double]) -> Double {
        0.5 * cosine(m, r) + 0.5 * max(0, cosine(slope(m), slope(r))) - 0.8 * abs(blueBump(m) - blueBump(r))
    }

    static func match(_ measured: [Double]) -> [Match] {
        let m = normalized(blur(measured, sigmaNm: 8))
        guard m.contains(where: { $0 > 0 }) else { return [] }
        return references.map { ref in
            let candidates = ref.id == "inc"
                ? filamentCurves.filter { (2200...3600).contains($0.t) }.map(\.curve)
                : [ref.curve]
            var best = (score: -1.0, curve: ref.curve)
            for c in candidates {
                for shift in shifts {
                    let score = shapeScore(m, shifted(c, by: shift))
                    if score > best.score { best = (score, shifted(c, by: shift)) }
                }
            }
            return Match(reference: ref, score: min(max(best.score, 0), 1), curve: best.curve)
        }
        .sorted { $0.score > $1.score }
    }

    // MARK: - Filament temperature and LED check

    struct FilamentFit {
        let kelvin: Double
        /// How well the best blackbody fits, 0...1 (same scale as the matches).
        let score: Double
    }

    /// Best-fitting hot-body temperature. A real filament fits well; an LED's blue spike and cyan gap don't.
    static func filamentFit(_ measured: [Double]) -> FilamentFit? {
        let m = normalized(blur(measured, sigmaNm: 8))
        guard m.contains(where: { $0 > 0 }) else { return nil }
        var best = FilamentFit(kelvin: 0, score: -1)
        for (t, c) in filamentCurves {
            for shift in shifts {
                let s = shapeScore(m, shifted(c, by: shift))
                if s > best.score { best = FilamentFit(kelvin: t, score: s) }
            }
        }
        return FilamentFit(kelvin: best.kelvin, score: min(max(best.score, 0), 1))
    }

    /// Height of a 450 nm spike above the 480–500 nm dip (0 when there is none). LEDs show one.
    static func ledSpike(_ measured: [Double]) -> Double {
        max(0, blueBump(normalized(blur(measured, sigmaNm: 8))))
    }

    /// How much the blue end stands above the cyan dip: high for LEDs, below zero for incandescent.
    static func blueBump(_ v: [Double]) -> Double {
        let blue = (440...460).map { v[bin(forWavelength: Double($0))] }.max() ?? 0
        let dip = (480...500).map { v[bin(forWavelength: Double($0))] }.min() ?? 0
        return max(-0.3, min(0.6, blue - dip))
    }

    private static func slope(_ v: [Double]) -> [Double] {
        zip(v.dropFirst(), v).map { $0 - $1 }
    }

    private static func cosine(_ a: [Double], _ b: [Double]) -> Double {
        var dot = 0.0, aa = 0.0, bb = 0.0
        for (x, y) in zip(a, b) {
            dot += x * y; aa += x * x; bb += y * y
        }
        return aa > 0 && bb > 0 ? dot / (aa * bb).squareRoot() : 0
    }
}
