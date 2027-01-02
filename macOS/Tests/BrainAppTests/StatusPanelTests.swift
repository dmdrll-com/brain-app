import AppKit
@testable import BrainApp
import BrainAppSupport
@testable import BrainCore
import SwiftUI
import Testing

@MainActor
struct StatusPanelTests {
    @Test func menuKeepsOnlyNotesSettingsAndQuit() throws {
        let button = BrainActionsMenu.Button()
        let menu = try #require(button.menu)
        #expect(!button.isBordered)
        #expect(button.focusRingType == .none)
        #expect(menu.items.dropFirst().filter { !$0.isSeparatorItem }.map(\.title)
            == ["Notes", "Settings…", "Quit Brain"])
        for item in menu.items.dropFirst() where !item.isSeparatorItem {
            #expect(item.image == nil)
            #if compiler(>=6.4)
            if #available(macOS 27, *) { #expect(item.preferredImageVisibility == .hidden) }
            #endif
        }
        var selected: [String] = []
        button.actions = BrainActionsMenu(settings: { selected.append("settings") },
                                         inbox: { selected.append("notes") })
        menu.performActionForItem(at: 1)
        menu.performActionForItem(at: 2)
        #expect(selected == ["notes", "settings"])
    }

    @Test(arguments: [48, 84, 216])
    func timerAndCaptionsStayClearOfControl(diameter: Int) throws {
        for active in [false, true] {
            let controls = RecordingControls {
                if active { Color.white.frame(height: 24) }
            } control: {
                Color.white.frame(width: CGFloat(diameter), height: CGFloat(diameter))
            } captions: {
                if active { Color.white.frame(height: 80) }
            }
            let image = try #require(ImageRenderer(content: controls.frame(width: 400, height: 610)).cgImage)
            let pixels = NSBitmapImageRep(cgImage: image)
            #expect(image.width == 400 && image.height == 610)
            let top = 305 - diameter / 2
            let bottom = top + diameter
            let occupied = (0..<image.height).filter {
                (pixels.colorAt(x: 200, y: $0)?.alphaComponent ?? 0) > 0.5
            }
            var expected = Array(top..<bottom)
            if active {
                expected = Array((top - 40)..<(top - 16)) + expected + Array((bottom + 16)..<(bottom + 96))
            }
            #expect(occupied == expected)
        }
    }

    @Test func settingsLinkUsesBundleMetadata() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).bundle")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "test.brain.panel", "CFBundleVersion": "987", "CFBundleShortVersionString": "1.2.3"]
        try PropertyListEncoder().encode(info).write(to: root.appendingPathComponent("Info.plist"))
        let bundle = try #require(Bundle(url: root))
        #expect(BrainVersionLink.title(bundle: bundle) == "brain.dmdrll.com · 1.2.3 (987)")
        #expect(BrainVersionLink.site.absoluteString == "https://brain.dmdrll.com/")
    }

    // Exercise Brain's status item, not a separate mock panel. No recording or call monitoring.
    @Test func statusItemReopensAnchoredPanelWithoutStartingCapture() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if !app.isRunning { app.finishLaunching() }
        let suite = "Brain.Panel.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let notes = root.appendingPathComponent("Inbox", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        let folder = TranscriptsFolderController(defaults: defaults, defaultFolderURL: notes)
        try folder.select(notes)
        try folder.completeSetup()
        let workflow = MeetingWorkflowController(applicationSupportRoot: root, transcriptsFolderURL: notes,
            useDefaultVaultRoot: false, productMetrics: ProductMetrics(url: root.appendingPathComponent("metrics.json"), environment: "testing"),
            permissionsReady: { false }, monitorMeet: false, automationDefaults: defaults)
        let panel = RecordingPanel()
        let status = BrainMenuBarController(meeting: workflow, panel: panel, showReview: {})
        let popover = panel.popover
        defer {
            panel.close()
            NSStatusBar.system.removeStatusItem(status.item)
        }
        panel.install(BrainMenuView(meeting: workflow, launchAtLogin: LaunchAtLoginController(),
            notesFolder: folder, settingsWindow: AppWindowPresenter(),
            localConnection: MeetLocalConnectionController(workflow: workflow, extensionID: "", namespace: suite, enabled: false),
            inbox: InboxController(inboxURL: notes, defaults: defaults, stateRoot: root),
            closePanel: { [weak panel] in panel?.close() }))
        let button = try #require(status.item.button)
        #expect(button.image != nil)
        #expect(!popover.animates)
        #expect(popover.behavior == .transient)
        #expect(popover.contentSize == NSSize(width: 400, height: 610))
        #expect(!popover.isShown)
        func settle(_ condition: () -> Bool) async throws {
            for _ in 0..<60 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        // AppKit initially supplies a zero-height proxy until the status item has a screen.
        try await settle {
            button.window?.isVisible == true && button.window?.screen != nil && (button.window?.frame.height ?? 0) > 0
        }
        for _ in 0..<3 {
            button.performClick(nil)
            try await settle { popover.isShown }
            try #require(popover.isShown)
            let view = try #require(popover.contentViewController?.view)
            view.layoutSubtreeIfNeeded()
            let window = try #require(view.window)
            // AppKit may reposition the menu item between presentations.
            let anchorWindow = try #require(button.window)
            let anchor = anchorWindow.convertToScreen(button.convert(button.bounds, to: nil))
            #expect(window.isVisible)
            #expect(window.frame.minX <= anchor.midX && anchor.midX <= window.frame.maxX)
            #expect(window.frame.midY < anchor.minY)
            #expect(view.bounds.size == NSSize(width: 400, height: 610))
            #expect(popover.positioningRect == button.bounds)
            #expect(app.activationPolicy() == .accessory)
            status.present()
            #expect(popover.isShown)
            button.performClick(nil)
            try await settle { !popover.isShown }
            #expect(!popover.isShown)
        }
        status.present()
        try await settle { popover.isShown }
        #expect(popover.isShown)
        panel.close()
        try await settle { !popover.isShown }
        #expect(!popover.isShown)
        #expect(workflow.phase == .idle)
        #expect(app.activationPolicy() == .accessory)
    }
}

@Test @MainActor func screenObserverHandlesBackgroundDefaultsNotifications() async {
    let observer = RecordingScreenObserver.ScreenView(frame: .zero)
    var count = 0
    observer.changed = { _ in
        MainActor.assertIsolated()
        count += 1
    }
    await Task.detached {
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: UserDefaults.standard)
    }.value
    await withCheckedContinuation { done in
        DispatchQueue.main.async { done.resume() }
    }
    withExtendedLifetime(observer) { #expect(count > 0) }
}
