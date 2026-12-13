import AppKit
import SwiftUI

/// Owns the notch panel for one display: hover hot zone, open/close, click-through.
@MainActor
final class NotchWindowController {
    let screen: NSScreen
    let viewModel: NotchViewModel
    let panel: NotchPanel

    /// Hover enter/leave, used by the manager to pause the island countdown.
    var onHoverChange: ((Bool) -> Void)?
    /// Called after the notch returns from `.open`, so held islands can be shown.
    var onClosed: (() -> Void)?

    private var monitors: [Any] = []
    private var openTask: Task<Void, Never>?
    private var closeTask: Task<Void, Never>?
    /// Leaving the panel only closes it after the pointer has been inside since it opened,
    /// so opening from the menu bar doesn't immediately close again.
    private var pointerEnteredSinceOpen = false
    /// Set when the notch closes (or an island goes away) under the pointer: it must leave
    /// the hot zone before hovering opens the notch again, so it doesn't pop open by itself.
    private var awaitingPointerExit = false

    private static let canvasPadding = CGSize(width: 60, height: 40)
    private static let minimumHotZoneWidth: CGFloat = 160
    private static let closeDelay: Duration = .milliseconds(300)

    init(screen: NSScreen) {
        self.screen = screen
        viewModel = NotchViewModel(closedSize: screen.closedNotchSize)

        // The panel is sized for the largest state and stays put; SwiftUI animates inside it.
        let open = NotchViewModel.maximumOpenSize
        let canvas = CGSize(width: open.width + Self.canvasPadding.width,
                            height: open.height + Self.canvasPadding.height)
        let origin = CGPoint(x: screen.frame.midX - canvas.width / 2, y: screen.frame.maxY - canvas.height)
        panel = NotchPanel(contentRect: NSRect(origin: origin, size: canvas))

        let root = NotchView(
            model: viewModel,
            onTap: { [weak self] in
                guard let self else { return }
                if self.viewModel.state == .island, let tap = self.viewModel.island?.onTap {
                    tap()
                } else {
                    self.open()
                }
            },
            onClose: { [weak self] in self?.close() }
        )
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: canvas)
        panel.contentView = host
        panel.orderFrontRegardless()

        installMouseMonitors()
    }

    func teardown() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        cancelOpen()
        cancelClose()
        panel.orderOut(nil)
        panel.close()
    }

    // MARK: - State

    func show(liveActivity: LiveActivity?) {
        viewModel.liveActivity = liveActivity
        refreshPointer()
    }

    func show(island: Island?) {
        viewModel.island = island
        if viewModel.state != .open {
            setClosedState(island == nil ? .closed : .island)
        }
        refreshPointer()
    }

    func open() {
        cancelOpen()
        cancelClose()
        viewModel.state = .open
        pointerEnteredSinceOpen = interactiveRect.contains(NSEvent.mouseLocation)
        refreshPointer()
    }

    func close() {
        cancelOpen()
        cancelClose()
        guard viewModel.state == .open else { return }
        setClosedState(viewModel.island == nil ? .closed : .island)
        refreshPointer()
        onClosed?()
    }

    /// Moves to `.closed` or `.island`. Ending up closed with the pointer already on the
    /// notch (the close button, an island that went away) waits for it to leave first.
    private func setClosedState(_ state: NotchState) {
        let wasClosed = viewModel.state == .closed
        viewModel.state = state
        if state == .closed, !wasClosed, interactiveRect.contains(NSEvent.mouseLocation) {
            awaitingPointerExit = true
        }
    }

    func toggle() {
        viewModel.state == .open ? close() : open()
    }

    // MARK: - Geometry (screen coordinates)

    /// The surface, plus one point above the top edge: `CGRect.contains` excludes `maxY`,
    /// and a pointer pushed against the top of the screen can report exactly that.
    private func surfaceRect(_ size: CGSize) -> CGRect {
        CGRect(x: screen.frame.midX - size.width / 2, y: screen.frame.maxY - size.height,
               width: size.width, height: size.height + 1)
    }

    /// Area that reacts to the pointer in the current state.
    private var interactiveRect: CGRect {
        switch viewModel.state {
        case .closed:
            let closed = viewModel.closedSurfaceSize
            return surfaceRect(CGSize(width: max(closed.width, Self.minimumHotZoneWidth), height: closed.height))
        case .island:
            return surfaceRect(viewModel.islandSize)
        case .open:
            return surfaceRect(viewModel.openSize).insetBy(dx: -8, dy: -8)
        }
    }

    // MARK: - Pointer

    private func installMouseMonitors() {
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseUp, .scrollWheel]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: moves, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPointer() }
        }) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: moves, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.refreshPointer() }
            return event
        }) {
            monitors.append(local)
        }
        // Clicks in other apps close the open notch.
        if let clicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.clickedOutside() }
        }) {
            monitors.append(clicks)
        }
    }

    private func refreshPointer() {
        let inside = interactiveRect.contains(NSEvent.mouseLocation)
        // Only capture clicks over the notch surface; everything else falls through to the menu bar.
        // Runs on every mouse move: only touch the window when it actually changes.
        if panel.ignoresMouseEvents == inside {
            panel.ignoresMouseEvents = !inside
        }

        if inside != viewModel.isHovering {
            viewModel.isHovering = inside
            onHoverChange?(inside)
        }

        switch viewModel.state {
        case .closed:
            if !inside { awaitingPointerExit = false }
            inside && !awaitingPointerExit ? scheduleOpen() : cancelOpen()
        case .island:
            cancelOpen()
        case .open:
            if inside {
                pointerEnteredSinceOpen = true
                cancelClose()
            } else if pointerEnteredSinceOpen {
                scheduleClose()
            }
        }
    }

    private func clickedOutside() {
        guard viewModel.state == .open, !interactiveRect.contains(NSEvent.mouseLocation) else { return }
        close()
    }

    private func scheduleOpen() {
        guard openTask == nil else { return }
        openTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(AppSettings.shared.openDelay))
            guard let self, !Task.isCancelled else { return }
            self.openTask = nil
            if self.interactiveRect.contains(NSEvent.mouseLocation) { self.open() }
        }
    }

    private func cancelOpen() {
        openTask?.cancel()
        openTask = nil
    }

    /// Like `scheduleOpen`, keeps the pending task: restarting it on every mouse move would
    /// hold the notch open for as long as the pointer keeps moving outside it.
    private func scheduleClose() {
        guard closeTask == nil else { return }
        closeTask = Task { [weak self] in
            try? await Task.sleep(for: Self.closeDelay)
            guard let self, !Task.isCancelled else { return }
            self.closeTask = nil
            if !self.interactiveRect.contains(NSEvent.mouseLocation) { self.close() }
        }
    }

    private func cancelClose() {
        closeTask?.cancel()
        closeTask = nil
    }
}
