import AVFoundation
import SwiftUI

struct ContentView: View {
    @State private var camera = CameraModel()
    @State private var showHUD = true
    @State private var copied = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch camera.status {
            case .running:
                CameraPreview(session: camera.session)
                    .ignoresSafeArea()
            case .starting:
                ProgressView().tint(.white)
            case .denied:
                message("Camera access is off", "Turn it on in Settings › Privacy & Security › Camera › SpectroCam.")
            case .unavailable:
                message("No camera", "Run SpectroCam on your iPhone. The Simulator has no camera.")
            }

            if camera.status == .running && showHUD {
                DetectionBrackets(stats: camera.stats, live: camera.guide == .ready)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                hud
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { showHUD.toggle() }
        .task { await camera.start() }
    }

    // MARK: - HUD

    private var hud: some View {
        VStack(spacing: 0) {
            statusBar
            Spacer()
            if let angle = arrowAngle {
                Image(systemName: "arrow.right")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.white)
                    .rotationEffect(.radians(angle))
                    .frame(width: 64, height: 64)
                    .background(.ultraThinMaterial, in: Circle())
                    .transition(.opacity)
            }
            Spacer()
            ResultPanel(camera: camera, copied: copied) {
                UIPasteboard.general.string = camera.debugText()
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    copied = false
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
        .animation(.easeInOut(duration: 0.2), value: arrowAngle)
    }

    private var statusBar: some View {
        let info = Self.info(for: camera.guide)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Circle()
                    .fill(info.color)
                    .frame(width: 7, height: 7)
                Text(info.title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(camera.readout)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.55))
            }
            Group {
                if !info.detail.isEmpty {
                    Text(info.detail)
                }
                if camera.hasStrayLight && camera.guide != .noLight {
                    Text("Room light is getting in around the phone")
                }
            }
            .font(.footnote)
            .foregroundStyle(.white.opacity(0.6))
            .padding(.leading, 15)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .top) {
            LinearGradient(colors: [.black.opacity(0.75), .black.opacity(0)], startPoint: .top, endPoint: .bottom)
                .padding(.horizontal, -12)
                .padding(.top, -80)
                .ignoresSafeArea()
        }
        .animation(.easeInOut(duration: 0.2), value: camera.guide)
    }

    private var arrowAngle: Double? {
        switch camera.guide {
        case .move(let a), .seekRainbow(let a): a
        default: nil
        }
    }

    private static func info(for guide: CameraModel.Guide) -> (title: String, detail: String, color: Color) {
        switch guide {
        case .noLight: ("Waiting for light", "Shine the light into the slit", .gray)
        case .adjusting: ("Adjusting exposure", "", .yellow)
        case .tooDim: ("Signal too weak", "Bring the light closer to the slit", .orange)
        case .move: ("Spectrum cut off", "Slide the phone toward the arrow", .yellow)
        case .seekRainbow: ("Only the reflection is visible", "Slide the phone toward the arrow", .yellow)
        case .holdStill: ("Steadying", "", .yellow)
        case .ready: ("Live", "", .green)
        }
    }

    private func message(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 8) {
            Text(title).font(.title3.weight(.semibold))
            Text(detail).multilineTextAlignment(.center).foregroundStyle(.secondary)
        }
        .padding(32)
    }
}

// MARK: - Result panel

struct ResultPanel: View {
    let camera: CameraModel
    let copied: Bool
    let copyDebug: () -> Void

    private var spectrum: [Double] { camera.spectrum }
    private var matches: [Spectrum.Match] { camera.matches }
    private var best: Spectrum.Match? { matches.first }
    private var confident: Bool {
        guard let best else { return false }
        let runnerUp = matches.dropFirst().first?.score ?? 0
        return best.score >= 0.7 && best.score - runnerUp >= 0.08
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            VStack(spacing: 4) {
                SpectrumChart(spectrum: spectrum, reference: best?.curve)
                    .frame(height: 104)
                axisLabels
            }
            if !matches.isEmpty {
                // Fixed order so rows don't jump around as scores change.
                VStack(spacing: 6) {
                    ForEach(Spectrum.references) { ref in
                        ScoreRow(name: ref.name,
                                 score: matches.first { $0.id == ref.id }?.score ?? 0,
                                 isBest: ref.id == best?.id && confident)
                    }
                }
            }
        }
        .padding(16)
        .background(Color(white: 0.06).opacity(0.88), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(.white.opacity(0.08), lineWidth: 1)
        )
    }

    /// The two tests that split a filament from an LED, in words.
    private var tests: String? {
        // Only meaningful for a continuous band, not a line spectrum.
        guard let f = camera.filament, !spectrum.isEmpty,
              Spectrum.describe(spectrum).hasPrefix("Continuous") else { return nil }
        // Real filaments run about 2,000–4,000 K; a "fit" outside that, or with a blue spike, is an LED's shape.
        let hasSpike = camera.ledSpike >= 0.05
        let fits = f.score >= 0.85 && f.kelvin <= 4000 && !hasSpike
        let fit = fits ? "Fits a \(Int(f.kelvin)) K filament" : "Doesn't fit a filament"
        let spike = hasSpike ? "LED blue spike at 450 nm" : "no LED blue spike"
        return fit + " · " + spike
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(confident ? "Best match" : "Spectrum")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.5))
                if let best, confident {
                    Text(best.reference.name)
                        .font(.title3.weight(.semibold))
                } else {
                    Text(spectrum.isEmpty ? "No spectrum found" : "Unclear")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.7))
                }
                if !spectrum.isEmpty {
                    Text(Spectrum.describe(spectrum))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.55))
                }
                if let tests {
                    Text(tests)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.55))
                }
                if let best, confident {
                    Text(best.reference.hint)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.4))
                }
            }
            Spacer()
            if let best, confident {
                Text("\(Int((best.score * 100).rounded()))%")
                    .font(.title3.monospacedDigit().weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
            Button(action: copyDebug) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: 30, height: 30)
                    .background(.white.opacity(0.08), in: Circle())
            }
            .accessibilityLabel("Copy debug info")
        }
    }

    private var axisLabels: some View {
        HStack {
            ForEach([400, 500, 600, 700], id: \.self) { l in
                Text(l == 700 ? "700 nm" : "\(l)")
                if l != 700 { Spacer() }
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.white.opacity(0.4))
    }
}

struct ScoreRow: View {
    let name: String
    let score: Double
    let isBest: Bool

    var body: some View {
        HStack(spacing: 10) {
            Text(name)
                .font(.caption)
                .foregroundStyle(.white.opacity(isBest ? 0.95 : 0.6))
                .frame(width: 104, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.08))
                    Capsule()
                        .fill(isBest ? Color.white : Color.white.opacity(0.35))
                        .frame(width: max(3, geo.size.width * score))
                }
            }
            .frame(height: 4)
            Text("\(Int((score * 100).rounded()))")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white.opacity(0.5))
                .frame(width: 24, alignment: .trailing)
        }
        .animation(.easeOut(duration: 0.3), value: score)
    }
}

// MARK: - Chart

struct SpectrumChart: View {
    let spectrum: [Double]
    let reference: [Double]?
    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height

            // Grid every 50 nm.
            for l in stride(from: 450.0, through: 650, by: 50) {
                let x = xPos(l, w)
                var p = Path()
                p.move(to: CGPoint(x: x, y: 0))
                p.addLine(to: CGPoint(x: x, y: h))
                ctx.stroke(p, with: .color(.white.opacity(0.06)), lineWidth: 1)
            }
            var base = Path()
            base.move(to: CGPoint(x: 0, y: h - 0.5))
            base.addLine(to: CGPoint(x: w, y: h - 0.5))
            ctx.stroke(base, with: .color(.white.opacity(0.18)), lineWidth: 1)

            // Faint color strip so the axis reads as wavelength at a glance.
            ctx.fill(Path(CGRect(x: 0, y: h - 3, width: w, height: 3)),
                     with: .linearGradient(Self.rainbow, startPoint: .zero, endPoint: CGPoint(x: w, y: 0)))

            if let reference, !spectrum.isEmpty {
                ctx.stroke(curve(reference, w, h, close: false),
                           with: .color(.white.opacity(0.45)),
                           style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }

            guard !spectrum.isEmpty else { return }
            let smooth = Spectrum.normalized(Spectrum.blur(spectrum, sigmaNm: 5))
            for l in Spectrum.peaks(spectrum) {
                let i = Spectrum.bin(forWavelength: l)
                let y = h - 3 - min(max(smooth[i], 0), 1) * (h - h * 0.14 - 3)
                ctx.draw(Text("\(Int(l))").font(.system(size: 9, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.7)),
                         at: CGPoint(x: xPos(l, w), y: max(6, y - 8)))
            }
            ctx.fill(curve(spectrum, w, h, close: true),
                     with: .linearGradient(Self.rainbow, startPoint: .zero, endPoint: CGPoint(x: w, y: 0)))
            ctx.stroke(curve(spectrum, w, h, close: false), with: .color(.white.opacity(0.9)), lineWidth: 1.5)
        }
        .animation(nil, value: spectrum)
    }

    private func xPos(_ l: Double, _ w: Double) -> Double {
        (l - Spectrum.lo) / (Spectrum.hi - Spectrum.lo) * w
    }

    private func curve(_ v: [Double], _ w: Double, _ h: Double, close: Bool) -> Path {
        var p = Path()
        let top = h * 0.14, usable = h - top - 3
        for (i, y) in v.enumerated() {
            let pt = CGPoint(x: xPos(Spectrum.wavelength(ofBin: i), w), y: h - 3 - min(max(y, 0), 1) * usable)
            i == 0 ? p.move(to: pt) : p.addLine(to: pt)
        }
        if close {
            p.addLine(to: CGPoint(x: w, y: h - 3))
            p.addLine(to: CGPoint(x: 0, y: h - 3))
            p.closeSubpath()
        }
        return p
    }

    /// Approximate visible colors, 400–700 nm, muted so the plot doesn't shout.
    static let rainbow: Gradient = {
        let stops: [(Double, Double, Double, Double)] = [
            (400, 0.45, 0.20, 0.70), (440, 0.25, 0.30, 0.95), (480, 0.10, 0.65, 0.95),
            (510, 0.15, 0.80, 0.45), (550, 0.60, 0.90, 0.20), (580, 0.98, 0.85, 0.15),
            (610, 1.00, 0.50, 0.12), (650, 0.90, 0.18, 0.15), (700, 0.55, 0.08, 0.10),
        ]
        return Gradient(stops: stops.map {
            .init(color: Color(red: $0.1, green: $0.2, blue: $0.3).opacity(0.75),
                  location: ($0.0 - 400) / 300)
        })
    }()
}

// MARK: - Corner brackets around the detected spectrum

struct DetectionBrackets: View {
    let stats: FrameStats
    let live: Bool

    var body: some View {
        GeometryReader { geo in
            if stats.colored >= 2, stats.width > 0 {
                let video = AVMakeRect(aspectRatio: CGSize(width: stats.width, height: stats.height),
                                       insideRect: CGRect(origin: .zero, size: geo.size))
                let rect = CGRect(x: video.minX + stats.minX * video.width - 6,
                                  y: video.minY + stats.minY * video.height - 6,
                                  width: (stats.maxX - stats.minX) * video.width + 12,
                                  height: (stats.maxY - stats.minY) * video.height + 12)
                Brackets(rect: rect)
                    .stroke(.white.opacity(live ? 0.9 : 0.5), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    .animation(.easeOut(duration: 0.15), value: rect)
            }
        }
    }
}

struct Brackets: Shape {
    var rect: CGRect

    var animatableData: AnimatablePair<AnimatablePair<Double, Double>, AnimatablePair<Double, Double>> {
        get { .init(.init(rect.minX, rect.minY), .init(rect.width, rect.height)) }
        set { rect = CGRect(x: newValue.first.first, y: newValue.first.second,
                            width: newValue.second.first, height: newValue.second.second) }
    }

    func path(in _: CGRect) -> Path {
        let l = min(18, rect.width / 3, rect.height / 3)
        var p = Path()
        let corners: [(CGPoint, Double, Double)] = [
            (CGPoint(x: rect.minX, y: rect.minY), 1, 1), (CGPoint(x: rect.maxX, y: rect.minY), -1, 1),
            (CGPoint(x: rect.minX, y: rect.maxY), 1, -1), (CGPoint(x: rect.maxX, y: rect.maxY), -1, -1),
        ]
        for (c, dx, dy) in corners {
            p.move(to: CGPoint(x: c.x + dx * l, y: c.y))
            p.addLine(to: c)
            p.addLine(to: CGPoint(x: c.x, y: c.y + dy * l))
        }
        return p
    }
}

// MARK: - Preview layer

final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}
