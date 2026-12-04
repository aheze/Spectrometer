@preconcurrency import AVFoundation
import Observation
import UIKit

/// Live back-camera feed that runs itself: it finds the rainbow, sets its own exposure so the
/// spectrum isn't blown out, keeps focus on it, and says whether the view is ready or which way to move.
@MainActor
@Observable
final class CameraModel {
    enum Status { case starting, running, denied, unavailable }

    enum Guide: Equatable {
        case noLight, adjusting, tooDim, holdStill, ready
        /// Part of the rainbow is cut off; slide the phone toward this angle (radians, screen coordinates).
        case move(Double)
        /// Only the white reflection is visible; the rainbow should be this way.
        case seekRainbow(Double)

        var name: String {
            switch self {
            case .noLight: "noLight"
            case .adjusting: "adjust"
            case .tooDim: "tooDim"
            case .holdStill: "hold"
            case .ready: "READY"
            case .move(let a): "move\(Int((a * 180 / .pi).rounded()))"
            case .seekRainbow(let a): "seek\(Int((a * 180 / .pi).rounded()))"
            }
        }
    }

    var status: Status = .starting
    var guide: Guide = .noLight
    var stats = FrameStats()
    var readout = "auto"
    /// Smoothed live spectrum (Spectrum.count bins, max = 1) and how it compares with each reference.
    var spectrum: [Double] = []
    var matches: [Spectrum.Match] = []
    var filament: Spectrum.FilamentFit?
    var ledSpike = 0.0

    @ObservationIgnored private var lastSpectrumTime = -10.0

    let session = AVCaptureSession()

    @ObservationIgnored private let analyzer = FrameAnalyzer()
    @ObservationIgnored private var device: AVCaptureDevice?
    @ObservationIgnored private let queue = DispatchQueue(label: "SpectroCam.camera")
    @ObservationIgnored private let videoQueue = DispatchQueue(label: "SpectroCam.video")

    // Exposure control. E = duration (s) × ISO.
    @ObservationIgnored private var isManual = false
    @ObservationIgnored private var exposureE = 0.0
    @ObservationIgnored private var duration = 0.0
    @ObservationIgnored private var isoValue = 0.0
    @ObservationIgnored private var lastExposureChange = -10.0
    @ObservationIgnored private var noSignalSince: Double?
    @ObservationIgnored private var minDuration = 1.0 / 8000
    @ObservationIgnored private var maxDuration = 1.0 / 8
    @ObservationIgnored private var minISO = 50.0
    @ObservationIgnored private var maxISO = 1600.0
    private var minE: Double { minDuration * minISO }
    private var maxE: Double { maxDuration * maxISO }
    private var atMaxExposure: Bool { isManual && exposureE >= maxE * 0.98 }
    private var atMinExposure: Bool { isManual && exposureE <= minE * 1.02 }

    // Guidance.
    @ObservationIgnored private var pending: Guide = .noLight
    @ObservationIgnored private var pendingSince = 0.0
    @ObservationIgnored private var centers: [(t: Double, x: Double, y: Double)] = []
    @ObservationIgnored private var focusPoint = CGPoint(x: -1, y: -1)
    @ObservationIgnored private var history: [LogEntry] = []

    private struct LogEntry {
        var stats: FrameStats
        var manual: Bool
        var duration: Double
        var iso: Double
        var focusing: Bool
        var lens: Float
        var guide: String
    }

    // MARK: - Start

    func start() async {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .video) else { status = .denied; return }
        default:
            status = .denied
            return
        }

        guard
            let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
            let input = try? AVCaptureDeviceInput(device: dev)
        else {
            status = .unavailable
            return
        }
        device = dev

        analyzer.knownAxis = UserDefaults.standard.object(forKey: "axisDeg.v2") as? Double
        analyzer.knownDispersion = UserDefaults.standard.object(forKey: "dispersion.v1") as? Double
        analyzer.onStats = { [weak self] s in
            Task { @MainActor in self?.handle(s) }
        }

        let session = session
        let analyzer = analyzer
        let videoQueue = videoQueue
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async {
                session.beginConfiguration()
                session.sessionPreset = .high
                if session.canAddInput(input) { session.addInput(input) }
                let output = AVCaptureVideoDataOutput()
                output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(analyzer, queue: videoQueue)
                if session.canAddOutput(output) { session.addOutput(output) }
                // Portrait buffers, so analysis coordinates match the preview.
                if let c = output.connection(with: .video), c.isVideoRotationAngleSupported(90) {
                    c.videoRotationAngle = 90
                }
                session.commitConfiguration()
                session.startRunning()
                done.resume()
            }
        }

        let format = dev.activeFormat
        minDuration = max(format.minExposureDuration.seconds, 1.0 / 16000)
        maxDuration = min(format.maxExposureDuration.seconds, 1.0 / 8)
        minISO = Double(format.minISO)
        maxISO = Double(format.maxISO)

        if (try? dev.lockForConfiguration()) != nil {
            if dev.isWhiteBalanceModeSupported(.locked) {
                // Fixed daylight balance: colors mean the same thing for every light source.
                var gains = dev.deviceWhiteBalanceGains(for: .init(temperature: 5500, tint: 0))
                let maxGain = dev.maxWhiteBalanceGain
                gains.redGain = min(max(gains.redGain, 1), maxGain)
                gains.greenGain = min(max(gains.greenGain, 1), maxGain)
                gains.blueGain = min(max(gains.blueGain, 1), maxGain)
                dev.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
            }
            if format.isVideoHDRSupported {
                dev.automaticallyAdjustsVideoHDREnabled = false
                dev.isVideoHDREnabled = false
            }
            if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
            if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            dev.unlockForConfiguration()
        }

        status = .running
        UIApplication.shared.isIdleTimerDisabled = true
    }

    // MARK: - Per frame

    private func handle(_ s: FrameStats) {
        stats = s
        controlExposure(s)
        updateFocus(s)
        if s.colored >= 2 {
            centers.append((s.time, s.cx, s.cy))
        }
        centers.removeAll { s.time - $0.t > 0.6 }
        commit(candidate(s), at: s.time)
        updateSpectrum(s)
        if s.axisFresh, let a = s.axisDeg { UserDefaults.standard.set(a, forKey: "axisDeg.v2") }
        if s.calibrated { UserDefaults.standard.set(abs(s.dispersion), forKey: "dispersion.v1") }

        readout = isManual ? "\(Self.shutter(duration)) · ISO \(Int(isoValue.rounded()))" : "auto exposure"
        history.append(LogEntry(stats: s, manual: isManual, duration: duration, iso: isoValue,
                            focusing: device?.isAdjustingFocus ?? false,
                            lens: device?.lensPosition ?? 0, guide: guide.name))
        if history.count > 160 { history.removeFirst(history.count - 160) }
    }

    private var seesLight: Bool { stats.hasSignal && stats.colored + stats.white >= 2 }

    /// Room light getting into the box. Only a hint: the rainbow can still be read above it.
    var hasStrayLight: Bool { stats.glow >= 25 && Double(stats.glow) > 0.2 * Double(max(stats.p98, 1)) }

    private func candidate(_ s: FrameStats) -> Guide {
        guard seesLight else { return .noLight }

        if s.colored < 2 {
            // Only white: a blown-out rainbow (exposure is coming down) or just the mirror reflection.
            if atMinExposure, let a = s.axisDeg { return .seekRainbow(a * .pi / 180) }
            return .adjusting
        }

        // Only a cut at the red or blue end matters; the rainbow running off the frame
        // along the slit's length loses no colors.
        let cut = max(3, s.colored / 12)
        var dx = 0.0, dy = 0.0
        for (count, nx, ny) in [(s.edgeL, -1.0, 0.0), (s.edgeR, 1.0, 0.0), (s.edgeT, 0.0, -1.0), (s.edgeB, 0.0, 1.0)]
        where count >= cut {
            if let a = s.axisDeg {
                let along = abs(nx * cos(a * .pi / 180) + ny * sin(a * .pi / 180))
                if along < 0.6 { continue }
            }
            dx += nx
            dy += ny
        }
        if dx != 0 || dy != 0 { return .move(atan2(dy, dx)) }

        if atMaxExposure && s.p98 < 90 { return .tooDim }
        let exposureOK = (110...252).contains(s.p98) && s.clipped <= max(2, s.colored / 15)
        if !exposureOK { return .adjusting }

        if !isStill { return .holdStill }
        return .ready
    }

    private var isStill: Bool {
        guard centers.count >= 3 else { return false }
        let mx = centers.map(\.x).reduce(0, +) / Double(centers.count)
        let my = centers.map(\.y).reduce(0, +) / Double(centers.count)
        return centers.allSatisfy { hypot($0.x - mx, $0.y - my) < 0.04 }
    }

    /// Debounce so the message doesn't flicker; "ready" must hold a little longer.
    private func commit(_ c: Guide, at t: Double) {
        if c != pending {
            pending = c
            pendingSince = t
        }
        let hold = c == .ready ? 0.4 : 0.3
        if c != guide, t - pendingSince >= hold {
            guide = c
            if c == .ready { UINotificationFeedbackGenerator().notificationOccurred(.success) }
        }
    }

    // MARK: - Spectrum

    private func updateSpectrum(_ s: FrameStats) {
        // Only trust frames where exposure is under control, so clipped colors don't skew it.
        // A real spectrum is a compact, very saturated streak; a photo or random scene isn't.
        let usable = s.colored >= 6 && s.meanChroma >= 0.55 && s.p98 >= 60
            && guide != .adjusting && guide != .noLight
        if usable, s.spectrum.contains(where: { $0 > 0 }) {
            let fresh = Spectrum.normalized(s.spectrum)
            spectrum = spectrum.count == fresh.count
                ? Spectrum.normalized(zip(spectrum, fresh).map { 0.7 * $0 + 0.3 * $1 })
                : fresh
            refreshJudgement()
            lastSpectrumTime = s.time
        } else if s.time - lastSpectrumTime > 2, !spectrum.isEmpty {
            spectrum = []
            refreshJudgement()
        }
    }

    private func refreshJudgement() {
        guard !spectrum.isEmpty else {
            matches = []
            filament = nil
            ledSpike = 0
            return
        }
        matches = Spectrum.match(spectrum)
        filament = Spectrum.filamentFit(spectrum)
        ledSpike = Spectrum.ledSpike(spectrum)
    }

    // MARK: - Exposure

    private func controlExposure(_ s: FrameStats) {
        guard let dev = device else { return }
        guard seesLight else {
            if noSignalSince == nil { noSignalSince = s.time }
            if isManual, let since = noSignalSince, s.time - since > 1.5 { goAuto() }
            return
        }
        noSignalSince = nil

        var first = false
        if !isManual {
            // Take over from auto exposure, starting from what it chose.
            exposureE = min(max(dev.exposureDuration.seconds * Double(dev.iso), minE), maxE)
            isManual = true
            first = true
        }
        guard first || s.time - lastExposureChange >= 0.3 else { return }

        // Aim the brightest colored part at about 200/255.
        let measured: Double
        if s.colored < 2 {
            measured = 600
        } else if s.clipped > max(1, s.colored / 40) {
            measured = 400
        } else {
            measured = Double(max(s.p98, 1))
        }
        let factor = min(max(pow(200 / measured, 0.8), 0.35), 2.5)
        if !first && abs(log(factor)) < 0.1 { return }
        exposureE = min(max(exposureE * factor, minE), maxE)
        applyExposure()
        lastExposureChange = s.time
    }

    private func applyExposure() {
        guard let dev = device else { return }
        // Lowest ISO first (least noise), then the longest allowed shutter, then raise ISO.
        var iso = minISO
        var d = exposureE / iso
        if d > maxDuration {
            d = maxDuration
            iso = min(max(exposureE / d, minISO), maxISO)
        }
        d = min(max(d, minDuration), maxDuration)
        duration = d
        isoValue = iso
        guard dev.isExposureModeSupported(.custom), (try? dev.lockForConfiguration()) != nil else { return }
        dev.setExposureModeCustom(duration: CMTime(seconds: d, preferredTimescale: 1_000_000),
                                  iso: Float(iso), completionHandler: nil)
        dev.unlockForConfiguration()
    }

    private func goAuto() {
        isManual = false
        guard let dev = device, (try? dev.lockForConfiguration()) != nil else { return }
        if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
        dev.unlockForConfiguration()
    }

    // MARK: - Focus

    private func updateFocus(_ s: FrameStats) {
        guard s.colored >= 2, let dev = device, dev.isFocusPointOfInterestSupported else { return }
        // Portrait frame point → sensor (landscape) point.
        let p = CGPoint(x: s.cy, y: 1 - s.cx)
        guard hypot(p.x - focusPoint.x, p.y - focusPoint.y) > 0.08,
              (try? dev.lockForConfiguration()) != nil else { return }
        dev.focusPointOfInterest = p
        if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
        dev.unlockForConfiguration()
        focusPoint = p
    }

    // MARK: - Debug

    /// The last ~10 s of analysis as text, to paste into a chat.
    func debugText() -> String {
        guard let lastT = history.last?.stats.time else { return "SpectroCam debug: no frames yet" }
        let s = stats
        var out = "SpectroCam debug \(Date().formatted(date: .abbreviated, time: .standard))\n"
        out += "frame \(s.width)x\(s.height) grid \(s.gridW)x\(s.gridH) (8px cells) guide=\(guide.name)\n"
        out += "limits shutter \(Self.shutter(minDuration))..\(Self.shutter(maxDuration)) ISO \(Int(minISO))..\(Int(maxISO)); WB locked 5500K\n"
        out += "axis(blue→red)=\(s.axisDeg.map { String(format: "%.0f°", $0) } ?? "unknown")\n"
        out += "cols: t sig colored white clipped p98 bg peak glow maxRes hueSD fit groups chroma | center | box x0-x1,y0-y1 | edges LRTB | white ctr | exp | af lens | ms | guide\n"

        let recent = history.filter { lastT - $0.stats.time <= 10 }
        for (k, e) in recent.enumerated() where k % 2 == 0 || k == recent.count - 1 {
            let f = e.stats
            out += String(format: "%6.2f %d c%3d w%3d k%2d p%3d bg%3d pk%3d gl%3d mr%3d h%3.0f f%.2f g%2d ch%.2f | %.2f,%.2f | %.2f-%.2f,%.2f-%.2f | %d%d%d%d | %.2f,%.2f | ",
                          f.time, f.hasSignal ? 1 : 0, f.colored, f.white, f.clipped, f.p98, f.bg, f.peak,
                          f.glow, f.maxResidual, f.hueSpread, f.axisFit, f.groups, f.meanChroma,
                          f.cx, f.cy, f.minX, f.maxX, f.minY, f.maxY,
                          min(f.edgeL, 9), min(f.edgeR, 9), min(f.edgeT, 9), min(f.edgeB, 9), f.wx, f.wy)
            out += e.manual ? "\(Self.shutter(e.duration)) iso\(Int(e.iso))" : "auto"
            out += String(format: " | %@ %.2f | %.0f | ", e.focusing ? "F" : "-", e.lens, f.analysisMs) + e.guide + "\n"
        }

        out += "\nGRID (cells standing out from surroundings) legend: ' ' dark, '.' dim, ':' glow, ROYGCBV hue (lowercase dim), w/W white, # clipped color, @ clipped white\n"
        for back in [5.0, 2.5, 0.0] {
            guard let e = history.min(by: { abs(lastT - back - $0.stats.time) < abs(lastT - back - $1.stats.time) })
            else { continue }
            out += String(format: "--- t=%.2f (%@) ---\n", e.stats.time, e.guide)
            out += e.stats.grid
        }
        if !spectrum.isEmpty {
            out += "\nSPECTRUM 400–700 nm, 5 nm bins (smoothed, x100)\n"
            out += spectrum.map { String(Int(($0 * 100).rounded())) }.joined(separator: " ") + "\n"
            out += "MATCHES " + matches.map { "\($0.reference.name) \(Int(($0.score * 100).rounded()))%" }
                .joined(separator: ", ") + "\n"
            if let f = filament { out += "FILAMENT FIT \(Int(f.kelvin)) K score \(Int((f.score * 100).rounded()))%; LED spike \(String(format: "%.2f", ledSpike))\n" }
        }
        if !s.profile.isEmpty { out += "\nSTREAK PROFILE (along the streak, max per 1/48, linear light)\n" + s.profile + "\n" }
        return out
    }

    private static func shutter(_ d: Double) -> String {
        d >= 1 ? String(format: "%.1fs", d) : "1/\(Int((1 / d).rounded()))s"
    }
}
