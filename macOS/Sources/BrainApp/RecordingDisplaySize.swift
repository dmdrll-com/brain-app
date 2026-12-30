import AppKit
import Combine
import SwiftUI

/// Logical points divided by display millimeters, independent of Retina backing pixels.
struct RecordingCircleSize {
    static let millimeters = 15.0
    static let visibleFraction = 0.9 // mark() insets the white circle by 5% on each edge.
    static let fallbackPointsPerMillimeter = 72.0 / 25.4

    // Reserve the timer and both caption rows even before recording starts.
    static func panelSize(canvas: CGFloat) -> NSSize {
        let side = max(144, canvas + 72) + 16
        return NSSize(width: max(368, side), height: side + 164)
    }

    static func canvas(pointsWide: Double, millimetersWide: Double) -> Double {
        let density = pointsWide / millimetersWide
        let usable = density.isFinite && density > 0 && millimetersWide > 0
        return millimeters * (usable ? density : fallbackPointsPerMillimeter) / visibleFraction
    }
}

@MainActor
final class RecordingDisplaySize: ObservableObject {
    @Published private(set) var canvas = RecordingCircleSize.canvas(pointsWide: 0, millimetersWide: 0)
    private var screen: NSScreen?
    private let defaults: UserDefaults
    private static let key = "recordingDisplayMillimeters.v1"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func update(screen: NSScreen?) {
        self.screen = screen
        guard let screen, let id = displayID else { return }
        let reported = CGDisplayScreenSize(id)
        let saved = identity.flatMap { defaults.dictionary(forKey: Self.key)?[$0] as? [Double] }
        let calibratedSize: CGSize?
        if let saved, saved.count == 2, saved.allSatisfy({ $0.isFinite && $0 > 0 }) {
            calibratedSize = CGSize(width: saved[0], height: saved[1])
        } else { calibratedSize = nil }
        let natural = calibratedSize ?? reported
        let rotated = Int(CGDisplayRotation(id).rounded()) % 180 != 0
        let width = rotated ? natural.height : natural.width
        canvas = RecordingCircleSize.canvas(pointsWide: screen.frame.width, millimetersWide: width)
    }

    private var displayID: CGDirectDisplayID? {
        (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    private var identity: String? {
        guard let id = displayID, let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }
}

/// Observe the owning window, including popover windows, rather than NSScreen.main.
struct RecordingScreenObserver: NSViewRepresentable {
    let changed: @MainActor (NSScreen?) -> Void

    func makeNSView(context: Context) -> ScreenView {
        let view = ScreenView()
        view.changed = changed
        return view
    }

    func updateNSView(_ view: ScreenView, context: Context) { view.changed = changed }

    final class ScreenView: NSView {
        var changed: (@MainActor (NSScreen?) -> Void)?

        override init(frame: NSRect) {
            super.init(frame: frame)
            for name in [NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification,
                         NSApplication.didChangeScreenParametersNotification, UserDefaults.didChangeNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: name, object: nil)
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        deinit { NotificationCenter.default.removeObserver(self) }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }

        @objc private func refresh() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.changed?(self.window?.screen)
            }
        }
    }
}
