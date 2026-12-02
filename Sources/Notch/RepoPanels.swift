import AppKit
import Combine
import SwiftUI

/// The repo panels on the desktop: borderless windows at the desktop's level (above the wallpaper
/// and its icons, below every app window), on every Space, staying put in Mission Control. Drag
/// one by its background to move it, and by its corner grip to resize it; both are remembered.
@MainActor final class RepoPanels {
    private var windows: [RepoPanelKind: NSPanel] = [:]
    private var pointers: [RepoPanelKind: PanelPointer] = [:]
    private var settingsWatch: AnyCancellable?
    private var screens: (any NSObjectProtocol)?
    /// A drag under way: where the pointer and the window were when it began (screen points).
    private var dragStart: (pointer: NSPoint, origin: NSPoint)?
    /// A resize under way: where the pointer was and the window's frame when it began.
    private var resizeStart: (pointer: NSPoint, frame: NSRect)?

    /// Above Finder's desktop icons, below everything else.
    static let level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)

    func start() {
        settingsWatch = SettingsStore.shared.$value.dropFirst().sink { [weak self] new in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.sync(new) } }
        }
        screens = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                         object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync(SettingsStore.shared.value) }
        }
        sync(SettingsStore.shared.value)
    }

    /// The panels you've switched on, where you left them.
    func sync(_ settings: NotchSettings) {
        let on = settings.repoPanels && !settings.repoFolder.isEmpty
        let wanted = on ? Set(settings.repoPanelKinds.compactMap(RepoPanelKind.init(rawValue:))) : []
        for (kind, window) in windows where !wanted.contains(kind) {
            window.orderOut(nil)
            windows[kind] = nil
            pointers[kind] = nil
        }
        for kind in RepoPanelKind.allCases where wanted.contains(kind) {
            let window = windows[kind] ?? make(kind)
            windows[kind] = window
            guard resizeStart == nil, dragStart == nil else { continue }   // you're moving it: leave it be
            let size = Self.size(for: kind, saved: settings.repoPanelSizes[kind.rawValue])
            let origin = Self.origin(for: kind, size: size, saved: settings.repoPanelOrigins[kind.rawValue],
                                     screens: NSScreen.screens.map(\.visibleFrame), main: NSScreen.main?.visibleFrame ?? .zero)
            let frame = NSRect(origin: origin, size: size)
            if window.frame != frame { window.setFrame(frame, display: true) }
            if !window.isVisible { window.orderFrontRegardless() }
        }
    }

    private func make(_ kind: RepoPanelKind) -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: kind.size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = Self.level
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.acceptsMouseMovedEvents = true
        panel.isMovable = true
        let pointer = PanelPointer()
        pointers[kind] = pointer
        let host = NSHostingView(rootView: RepoPanelView(kind: kind, watch: .shared, store: .shared, pointer: pointer, drag: {
            [weak self] start, now, ended in
            MainActor.assumeIsolated { self?.drag(kind, from: start, to: now, ended: ended) }
        }, resize: { [weak self] start, now, ended in
            MainActor.assumeIsolated { self?.resize(kind, from: start, to: now, ended: ended) }
        }))
        host.sizingOptions = []          // the window's size is yours (and ours), not the content's
        panel.contentView = host
        return panel
    }

    /// Resizes a panel from its bottom-right corner, its top-left staying put, within the
    /// panel's smallest and largest sizes; remembered when you let go.
    func resize(_ kind: RepoPanelKind, from start: CGPoint, to now: CGPoint, ended: Bool) {
        guard let window = windows[kind] else { return }
        func screen(_ point: CGPoint) -> NSPoint { NSPoint(x: window.frame.minX + point.x, y: window.frame.maxY - point.y) }
        if resizeStart == nil { resizeStart = (screen(start), window.frame) }
        guard let begin = resizeStart else { return }
        let pointer = screen(now)
        let width = min(max(begin.frame.width + pointer.x - begin.pointer.x, kind.minSize.width), kind.maxSize.width)
        let height = min(max(begin.frame.height - (pointer.y - begin.pointer.y), kind.minSize.height), kind.maxSize.height)
        window.setFrame(NSRect(x: begin.frame.minX, y: begin.frame.maxY - height, width: width, height: height), display: true)
        if ended {
            resizeStart = nil
            SettingsStore.shared.value.repoPanelSizes[kind.rawValue] = [window.frame.width, window.frame.height]
            Self.save(kind, frame: window.frame)
        }
    }

    /// A panel's size: the one you gave it (kept within its limits), or its usual one.
    static func size(for kind: RepoPanelKind, saved: [Double]?) -> CGSize {
        guard let saved, saved.count == 2 else { return kind.size }
        return CGSize(width: min(max(saved[0], kind.minSize.width), kind.maxSize.width),
                      height: min(max(saved[1], kind.minSize.height), kind.maxSize.height))
    }

    /// Moves a panel with the pointer. Worked out in screen points (the window moves under the
    /// pointer, so its own coordinates would chase themselves); remembered when you let go.
    func drag(_ kind: RepoPanelKind, from start: CGPoint, to now: CGPoint, ended: Bool) {
        guard let window = windows[kind] else { return }
        func screen(_ point: CGPoint) -> NSPoint { NSPoint(x: window.frame.minX + point.x, y: window.frame.maxY - point.y) }
        if dragStart == nil { dragStart = (screen(start), window.frame.origin) }
        guard let begin = dragStart else { return }
        let pointer = screen(now)
        window.setFrameOrigin(NSPoint(x: begin.origin.x + pointer.x - begin.pointer.x, y: begin.origin.y + pointer.y - begin.pointer.y))
        if ended {
            dragStart = nil
            Self.save(kind, frame: window.frame)
        }
    }

    /// Remembers a panel's spot: its top-left corner, so it stays put whatever its height.
    private static func save(_ kind: RepoPanelKind, frame: NSRect) {
        SettingsStore.shared.value.repoPanelOrigins[kind.rawValue] = [frame.minX, frame.maxY]
    }

    /// Where a panel goes: its saved top-left when that's still on a screen, otherwise a column
    /// down the right of the main screen (the list, Needs you under it, the two small ones side
    /// by side under that).
    static func origin(for kind: RepoPanelKind, size: CGSize? = nil, saved: [Double]?, screens: [NSRect], main: NSRect) -> NSPoint {
        let size = size ?? kind.size
        if let saved, saved.count == 2 {
            let frame = NSRect(x: saved[0], y: saved[1] - size.height, width: size.width, height: size.height)
            if screens.contains(where: { $0.intersects(frame.insetBy(dx: 40, dy: 40)) }) { return frame.origin }
        }
        let margin: CGFloat = 24, gap: CGFloat = 18
        let column = RepoPanelKind.trees.size.width
        let left = main.maxX - margin - column
        var top = main.maxY - margin
        switch kind {
        case .trees: break
        case .needs: top -= RepoPanelKind.trees.size.height + gap
        case .overview, .repo: top -= RepoPanelKind.trees.size.height + RepoPanelKind.needs.size.height + 2 * gap
        }
        let x = kind == .repo ? left + RepoPanelKind.overview.size.width + (column - 2 * RepoPanelKind.overview.size.width) : left
        return NSPoint(x: x, y: top - size.height)
    }
}
