import AppKit
import Combine
import MenuBarCore
import SwiftUI
import UniformTypeIdentifiers

/// Owns the NSStatusItem and a floating, non-activating panel.
///
/// MenuBarExtra's window style hides the moment the app loses focus, which
/// makes dragging a file from Finder into it impossible — the panel here
/// stays open until the icon is clicked again, Esc is pressed or the close
/// button is used. The status icon itself is a drop target too: dropping
/// audio on it opens the panel straight in the attribution prompt.
@MainActor
final class StatusController: NSObject {
    private let monitor = ServerMonitor()
    private let ingest = IngestFlowModel()
    private let iconSelection = MenuBarIconSelection()
    private var statusItem: NSStatusItem!
    private var panel: FloatingPanel?
    private var subscriptions: Set<AnyCancellable> = []

    override init() {
        super.init()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            iconSelection.$icon
                .sink { [weak button] icon in
                    button?.image = icon.menuBarImage() ?? NSImage(
                        systemSymbolName: "waveform.circle", accessibilityDescription: "Limitlesser")
                }
                .store(in: &subscriptions)
            button.imagePosition = .imageLeading
            let drop = StatusDropView(frame: button.bounds)
            drop.autoresizingMask = [.width, .height]
            drop.onClick = { [weak self] in self?.togglePanel() }
            drop.onAudioFiles = { [weak self] urls in self?.handleIconDrop(urls) }
            button.addSubview(drop)
        }
        ingest.uploader = { [monitor] file, userID, language in
            await monitor.ingestOne(file: file, userID: userID, languageHint: language)
        }
        monitor.start()
        monitor.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateButton() }
            .store(in: &subscriptions)
        updateButton()
    }

    private func updateButton() {
        guard let button = statusItem.button else { return }
        let running = monitor.stats?.jobs.running.count ?? 0
        switch monitor.connection {
        case .unreachable, .forbidden:
            button.title = " !"
            button.toolTip = "Server unreachable"
        case .connecting, .live:
            button.toolTip = "Limitlesser"
            button.title = running > 0 ? " \(running)" : ""
        }
    }

    // MARK: - Panel

    private func togglePanel() {
        if let panel, panel.isVisible {
            panel.orderOut(nil)
        } else {
            showPanel()
        }
    }

    private func showPanel() {
        let panel = ensurePanel()
        positionPanel(panel)
        panel.makeKeyAndOrderFront(nil)
        Task { await monitor.refresh() }
    }

    private func ensurePanel() -> FloatingPanel {
        if let panel { return panel }
        let view = MenuView(monitor: monitor, ingest: ingest, iconSelection: iconSelection) { [weak self] in
            self?.panel?.orderOut(nil)
        }
        let hosting = NSHostingController(rootView: view)
        let panel = FloatingPanel(contentViewController: hosting)
        self.panel = panel
        return panel
    }

    private func positionPanel(_ panel: NSPanel) {
        panel.layoutIfNeeded()
        guard let button = statusItem.button, let buttonWindow = button.window,
            let screen = buttonWindow.screen
        else { return }
        let anchor = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let size = panel.frame.size
        var x = anchor.midX - size.width / 2
        x = min(max(x, screen.visibleFrame.minX + 8), screen.visibleFrame.maxX - size.width - 8)
        panel.setFrameTopLeftPoint(NSPoint(x: x, y: anchor.minY - 6))
    }

    // MARK: - Drop on the menu bar icon

    private func handleIconDrop(_ urls: [URL]) {
        Task { [weak self] in
            guard let self else { return }
            if await self.ingest.begin(urls: urls, monitor: self.monitor) {
                self.showPanel()
            }
        }
    }
}

/// Borderless panel that floats above normal windows, can take keystrokes
/// (URL field, Esc) without activating the app, and never hides just
/// because another app has focus.
final class FloatingPanel: NSPanel {
    convenience init(contentViewController: NSViewController) {
        self.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        self.contentViewController = contentViewController
        isFloatingPanel = true
        level = .statusBar
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        becomesKeyOnlyIfNeeded = true
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
    }

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }
}

/// Invisible overlay on the status button: forwards clicks and accepts
/// audio-file drags (NSStatusBarButton itself exposes no dragging API).
final class StatusDropView: NSView {
    var onClick: () -> Void = {}
    var onAudioFiles: ([URL]) -> Void = { _ in }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func mouseDown(with event: NSEvent) {
        onClick()
    }

    private func audioURLs(_ sender: NSDraggingInfo) -> [URL] {
        let urls =
            sender.draggingPasteboard.readObjects(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter {
            IngestFlowModel.audioExtensions.contains($0.pathExtension.lowercased())
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let ok = !audioURLs(sender).isEmpty
        (superview as? NSStatusBarButton)?.highlight(ok)
        return ok ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        (superview as? NSStatusBarButton)?.highlight(false)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        (superview as? NSStatusBarButton)?.highlight(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = audioURLs(sender)
        guard !urls.isEmpty else { return false }
        onAudioFiles(urls)
        return true
    }
}
