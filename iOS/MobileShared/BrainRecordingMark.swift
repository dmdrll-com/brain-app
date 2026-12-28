import BrainCore
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(watchOS)
import WatchKit
#endif

struct BrainRecordingMark: View {
    let isRecording: Bool
    var maximumDiameter: CGFloat = .greatestFiniteMagnitude
    @AppStorage("brain.recording.mark.scale") private var calibration = 1.0

    #if os(iOS)
    @State private var nativeDiameter: CGFloat = 91
    #endif

    private var scale: Double {
        calibration.isFinite && (0.5...1.7).contains(calibration) ? calibration : 1
    }

    private var diameter: CGFloat {
        #if os(iOS)
        return min(nativeDiameter * scale, maximumDiameter)
        #elseif os(watchOS)
        let screen = WKInterfaceDevice.current()
        return min(15 / 25.4 * 326 / screen.screenScale * scale, maximumDiameter)
        #else
        return min(76 * scale, maximumDiameter)
        #endif
    }

    var body: some View {
        #if os(watchOS)
        // Keep the watch button in the SwiftUI view tree, including dimmed
        // snapshots. Avoid the offscreen Canvas surface during capture.
        let size = diameter
        Circle()
            .fill(Color.white)
            .overlay {
                if isRecording {
                    let dot = size * (0.32 / 0.9)
                    Circle().fill(Color.black).frame(width: dot, height: dot)
                } else {
                    let height = size * 0.5
                    let width = height * BrainBrand.glyphAspectRatio
                    let glyph = CGRect(x: 0, y: 0, width: width, height: height)
                    Path(BrainBrand.glyphPath(in: glyph))
                        .fill(Color.black)
                        .frame(width: width, height: height)
                        .scaleEffect(x: 1, y: -1)
                }
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        #else
        Canvas { context, size in
            // The shared artwork uses a circle inset to 90% of its canvas.
            let inset = (size.width - size.width / 0.9) / 2
            let bounds = CGRect(origin: .zero, size: size).insetBy(dx: inset, dy: inset)
            context.withCGContext { graphics in
                graphics.translateBy(x: 0, y: size.height)
                graphics.scaleBy(x: 1, y: -1)
                BrainBrand.drawMark(in: graphics, rect: bounds, recording: isRecording)
            }
        }
        .frame(width: diameter, height: diameter)
        #if os(iOS)
        .background { RecordingScreenProbe(diameter: $nativeDiameter).allowsHitTesting(false) }
        #endif
        .accessibilityHidden(true)
        #endif
    }
}

struct BrainRecordingFooter: View {
    let startedAt: ContinuousClock.Instant?
    let showSettings: () -> Void

    var body: some View {
        BrainRecordingTimer(startedAt: startedAt)
            .frame(minHeight: 44)
            .overlay(alignment: .leading) {
                Button(action: showSettings) {
                    Image(systemName: "gearshape")
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings")
                .accessibilityIdentifier("brain.settings")
                .padding(.leading, 12)
            }
    }
}

#if os(iOS)
private struct RecordingScreenProbe: UIViewRepresentable {
    @Binding var diameter: CGFloat

    func makeUIView(context: Context) -> ScreenView { ScreenView() }

    func updateUIView(_ view: ScreenView, context: Context) {
        view.onDiameter = { value in
            if diameter != value { diameter = value }
        }
        view.reportDiameter()
    }

    final class ScreenView: UIView {
        var onDiameter: ((CGFloat) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reportDiameter()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            reportDiameter()
        }

        func reportDiameter() {
            guard let scene = window?.windowScene else { return }
            let screen = scene.screen
            let width = min(screen.nativeBounds.width, screen.nativeBounds.height)
            let height = max(screen.nativeBounds.width, screen.nativeBounds.height)
            var system = utsname()
            uname(&system)
            let model: String = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ??
                withUnsafeBytes(of: &system.machine) { bytes in
                    String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
                }
            let density: CGFloat?
            if screen !== UIScreen.main || scene.session.role != .windowApplication || ProcessInfo.processInfo.isiOSAppOnMac {
                density = nil
            } else if ["iPhone13,1", "iPhone14,4"].contains(model) {
                density = 476
            } else if width == 1536 && height == 2048 && model.hasPrefix("iPad") {
                let minis = ["iPad4,4", "iPad4,5", "iPad4,6", "iPad4,7", "iPad4,8", "iPad4,9",
                             "iPad5,1", "iPad5,2", "iPad11,1", "iPad11,2"]
                density = minis.contains(model) ? 326 : 264
            } else {
                switch (width, height) {
                case (750, 1334), (828, 1792), (1488, 2266), (1536, 2048):
                    // 1536×2048 is shared by regular iPads and older iPad minis.
                    density = width == 1536 ? nil : 326
                case (1080, 2340): density = 476
                case (1125, 2436), (1242, 2688), (1284, 2778): density = 458
                case (1170, 2532), (1179, 2556), (1206, 2622), (1260, 2736),
                     (1290, 2796), (1320, 2868): density = 460
                case (1620, 2160), (1640, 2360), (1668, 2224), (1668, 2388),
                     (1668, 2420), (2048, 2732), (2064, 2752): density = 264
                default: density = nil
                }
            }
            let value = density.map { 15 / 25.4 * $0 / screen.nativeScale } ?? 91
            Task { @MainActor [weak self] in self?.onDiameter?(value) }
        }
    }
}
#endif

struct BrainRecordingTimer: View {
    let startedAt: ContinuousClock.Instant?

    static func formattedElapsed(_ elapsedSeconds: Int64) -> String {
        let seconds = max(0, elapsedSeconds)
        let hours = seconds / 3600
        let minutes = seconds / 60 % 60
        if hours > 0 {
            return String(format: "%lld:%02lld:%02lld", hours, minutes, seconds % 60)
        }
        return String(format: "%02lld:%02lld", minutes, seconds % 60)
    }

    var body: some View {
        Group {
            if let startedAt {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let seconds = startedAt.duration(to: .now).components.seconds
                    label(Self.formattedElapsed(seconds))
                }
            } else {
                label("00:00").hidden()
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func label(_ elapsed: String) -> some View {
        Text(elapsed)
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .accessibilityLabel(Text("Recording time"))
            .accessibilityValue(Text(elapsed))
            .allowsHitTesting(false)
    }
}
