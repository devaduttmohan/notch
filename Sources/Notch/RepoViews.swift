import AppKit
import SwiftUI

// The repo panels, as drawn in the "Repo status widget designs" canvas (C · Desk widgets): a dark
// card, six counts in a fixed order (ahead, behind, conflicts, + staged, ! modified, ? untracked)
// with zeros as faint dots so the columns line up. Drawn at the mockup's sizes and scaled to
// widget size. Click a branch for your branches; hover (or click) a tree for Pull, Push and
// Submodules.

enum RepoPanelKind: String, CaseIterable, Identifiable {
    case trees, needs, overview, repo
    var id: Self { self }

    var title: String {
        [.trees: "Trees", .needs: "Needs you", .overview: "Overview", .repo: "One repo"][self]!
    }
    var detail: String {
        [.trees: "Your repos in your order, with their six counts.",
         .needs: "The two of your repos that need you most: conflicts, then behind, then ahead.",
         .overview: "How many trees have changes, and a tile for each.",
         .repo: "One tree up close: its branch, changes, commits to push and stashes."][self]!
    }
    /// The mockup's size, before scaling.
    var designSize: CGSize {
        switch self {
        case .trees: CGSize(width: 418, height: 418)
        case .needs: CGSize(width: 418, height: 196)
        case .overview, .repo: CGSize(width: 196, height: 196)
        }
    }
    static let scale: CGFloat = 0.86
    /// Its usual size on screen.
    var size: CGSize { CGSize(width: designSize.width * Self.scale, height: designSize.height * Self.scale) }
    /// How small and how big you can make it (screen points).
    var minSize: CGSize {
        switch self {
        case .trees: CGSize(width: 300, height: 200)
        case .needs: CGSize(width: 300, height: 150)
        case .overview, .repo: CGSize(width: 150, height: 150)
        }
    }
    var maxSize: CGSize {
        switch self {
        case .trees: CGSize(width: 900, height: 1100)
        case .needs: CGSize(width: 900, height: 700)
        case .overview: CGSize(width: 700, height: 700)
        case .repo: CGSize(width: 480, height: 360)
        }
    }
}

/// How the panels look: the design's dark card, or like macOS's own widgets (light or dark
/// with the system, system colours, SF Rounded numbers).
enum RepoPanelStyle: String, Codable, CaseIterable, Identifiable {
    case design, macOS
    var id: Self { self }
    var name: String { self == .design ? "Design" : "macOS widget" }
}

/// The panels' colours and type, for a look.
struct RepoInk {
    var card: Color
    var text: Color
    var folder: Color
    var conflictDot: Color
    var conflictText: Color
    var changedDot: Color
    var staged: Color
    var modified: Color
    var secondary: Color
    var divider: Color
    var zero: Color
    var tile: Color
    var control: Color           // the round buttons' and the branch chip's fill
    var scheme: ColorScheme?     // the design is always dark; nil follows the system
    var mono: Bool               // monospaced numbers and branches (the design), or SF with even digits

    var counts: Font { mono ? .system(size: 12, weight: .semibold, design: .monospaced) : .system(size: 12, weight: .semibold).monospacedDigit() }
    func number(_ size: CGFloat) -> Font {
        mono ? .system(size: size, weight: .bold, design: .monospaced) : .system(size: size, weight: .bold, design: .rounded).monospacedDigit()
    }
    func branch(_ size: CGFloat) -> Font { mono ? .system(size: size, design: .monospaced) : .system(size: size) }

    func dot(_ state: GitTree.State) -> Color {
        switch state {
        case .conflict: conflictDot
        case .changed: changedDot
        case .clean: tile
        }
    }

    static func of(_ style: RepoPanelStyle) -> RepoInk { style == .design ? design : macOS }

    /// The canvas's colours.
    static let design = RepoInk(
        card: Color(red: 0x36 / 255, green: 0x3A / 255, blue: 0x43 / 255), text: .white,
        folder: Color(red: 0x5C / 255, green: 0xB5 / 255, blue: 0xBD / 255),
        conflictDot: Color(red: 0xFA / 255, green: 0x76 / 255, blue: 0x59 / 255),
        conflictText: Color(red: 0xFF / 255, green: 0xB4 / 255, blue: 0xA1 / 255),
        changedDot: Color(red: 0xFB / 255, green: 0xAB / 255, blue: 0x24 / 255),
        staged: Color(red: 0xA8 / 255, green: 0xD2 / 255, blue: 0x91 / 255),
        modified: Color(red: 0xFC / 255, green: 0xBD / 255, blue: 0x4F / 255),
        secondary: Color.white.opacity(0.7), divider: Color.white.opacity(0.1), zero: Color.white.opacity(0.3),
        tile: Color.white.opacity(0.15), control: Color.white.opacity(0.14), scheme: .dark, mono: true)

    /// Like Apple's widgets: a plain card that's white in light mode and near-black in dark, and
    /// the system's own colours (which shift with the mode).
    static let macOS = RepoInk(
        card: Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.13, alpha: 1) : .white
        }),
        text: .primary, folder: Color(nsColor: .systemBlue),
        conflictDot: Color(nsColor: .systemRed), conflictText: Color(nsColor: .systemRed),
        changedDot: Color(nsColor: .systemOrange), staged: Color(nsColor: .systemGreen), modified: Color(nsColor: .systemOrange),
        secondary: .secondary, divider: Color.primary.opacity(0.08), zero: Color.primary.opacity(0.25),
        tile: Color.primary.opacity(0.1), control: Color.primary.opacity(0.08), scheme: nil, mono: false)
}

private struct RepoInkKey: EnvironmentKey { static let defaultValue = RepoInk.design }
extension EnvironmentValues {
    var repoInk: RepoInk {
        get { self[RepoInkKey.self] }
        set { self[RepoInkKey.self] = newValue }
    }
}

/// Where the pointer is over a panel, in the design's coordinates (nil: not over it). Hover
/// comes from an always-on tracking area: Notch is never the active app, and SwiftUI's own
/// hover needs that.
@MainActor final class PanelPointer: ObservableObject {
    @Published var location: CGPoint?
    nonisolated static let space = "repoPanel"
}

/// One panel: its design, on the card, scaled to widget size, draggable by its background.
struct RepoPanelView: View {
    let kind: RepoPanelKind
    @ObservedObject var watch: RepoWatch
    @ObservedObject var store: SettingsStore
    @ObservedObject var pointer: PanelPointer
    /// The card being dragged: where the drag began and where it is now (window points, from the
    /// top left), and whether it's over.
    var drag: (CGPoint, CGPoint, Bool) -> Void = { _, _, _ in }
    /// The corner grip being dragged: the same, to resize.
    var resize: (CGPoint, CGPoint, Bool) -> Void = { _, _, _ in }
    @Environment(\.colorScheme) private var system

    var body: some View {
        let ink = RepoInk.of(store.value.repoPanelStyle)
        let scale = RepoPanelKind.scale
        GeometryReader { geometry in
            // Laid out in the design's units at whatever size the window is, then scaled to it:
            // a bigger panel shows more, it doesn't zoom.
            let design = CGSize(width: geometry.size.width / scale, height: geometry.size.height / scale)
            content
                .frame(width: design.width, height: design.height, alignment: .topLeading)
                .coordinateSpace(name: PanelPointer.space)
                .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(ink.card))
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .foregroundStyle(ink.text)
                .environment(\.repoInk, ink)
                .environment(\.colorScheme, ink.scheme ?? system)
                .scaleEffect(scale, anchor: .topLeading)
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { drag($0.startLocation, $0.location, false) }
            .onEnded { drag($0.startLocation, $0.location, true) })
        .overlay(PointerTracker(pointer: pointer, scale: scale))
        .overlay(alignment: .bottomTrailing) {
            ResizeGrip(color: ink.secondary, shown: pointer.location != nil)
                .highPriorityGesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { resize($0.startLocation, $0.location, false) }
                    .onEnded { resize($0.startLocation, $0.location, true) })
        }
    }

    @ViewBuilder private var content: some View {
        let folderName = (watch.folder as NSString).lastPathComponent
        let trees = visible
        if watch.scanned == nil {
            RepoPlaceholder(text: "Reading \(folderName)…")
        } else if watch.trees.isEmpty {
            RepoPlaceholder(text: "No git repos in \(folderName)")
        } else if trees.isEmpty {
            RepoPlaceholder(text: "None of your chosen repos is here any more")
        } else {
            switch kind {
            case .trees: TreesPanel(watch: watch, pointer: pointer, trees: trees, folder: folderName)
            case .needs: NeedsPanel(watch: watch, pointer: pointer, trees: trees)
            case .overview: OverviewPanel(trees: trees, folder: folderName)
            case .repo: RepoPanel(watch: watch, pointer: pointer, tree: pinned(in: trees))
            }
        }
    }

    /// The trees you've chosen to show (Customise › Repo panels › Repos), in your order.
    private var visible: [GitTree] { RepoWatch.shown(watch.trees, chosen: store.value.repoShown) }

    /// The tree you picked, or the first in your list.
    private func pinned(in trees: [GitTree]) -> GitTree {
        let pick = (store.value.repoPinned as NSString).expandingTildeInPath
        return trees.first { $0.path == pick } ?? trees[0]
    }
}

private struct RepoPlaceholder: View {
    let text: String
    @Environment(\.repoInk) private var ink
    var body: some View {
        Text(text)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(ink.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Large: every tree

private struct TreesPanel: View {
    @ObservedObject var watch: RepoWatch
    let pointer: PanelPointer
    let trees: [GitTree]
    let folder: String
    @Environment(\.repoInk) private var ink

    var body: some View {
        let clean = trees.filter { $0.state == .clean }.count
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                HStack(spacing: 8) {
                    FolderGlyph(size: 16)
                    Text(folder).font(.system(size: 15, weight: .bold)).lineLimit(1)
                }
                Spacer()
                Text("\(trees.count) tree\(trees.count == 1 ? "" : "s")").font(.system(size: 12)).foregroundStyle(ink.secondary)
            }
            .frame(height: 24)
            HStack {
                Spacer()
                CountsHeader().frame(width: 192)
            }
            .frame(height: 16)
            .padding(.top, 10)
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    ForEach(trees) { tree in
                        TreeRow(tree: tree, watch: watch, pointer: pointer)
                            .transition(.opacity.combined(with: .blurReplace))
                    }
                }
                .animation(Motion.animation(Motion.contentSwap), value: trees.map(\.id))
            }
            .scrollIndicators(.automatic)
            .padding(.top, 4)
            .frame(maxHeight: .infinity, alignment: .top)
            HStack {
                Text("\(trees.count - clean) changed")
                Spacer()
                Text("\(clean) clean")
            }
            .padding(.top, 8)
            .font(.system(size: 12))
            .foregroundStyle(ink.secondary)
        }
        .padding(18)
    }
}

/// The six columns' heads: ↑ ↓ ⚠ + ! ?
private struct CountsHeader: View {
    @Environment(\.repoInk) private var ink
    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(["arrow.up", "arrow.down", "exclamationmark.triangle", "+", "!", "?"].enumerated()), id: \.offset) { index, mark in
                Group {
                    if index < 3 { Image(systemName: mark).font(.system(size: 10, weight: .bold)) }
                    else { Text(mark).font(ink.counts) }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .help(["Ahead", "Behind", "Conflicts", "Staged", "Modified", "Untracked"][index])
            }
        }
        .foregroundStyle(ink.secondary)
    }
}

/// A tree's six counts; zeros as faint dots, ahead and behind blank with no upstream.
private struct Counts: View {
    let tree: GitTree
    @Environment(\.repoInk) private var ink
    var body: some View {
        let upstream = tree.upstream != nil
        let cells: [(Int?, Color)] = [
            (upstream ? tree.ahead : nil, ink.text), (upstream ? tree.behind : nil, ink.text),
            (tree.conflicts, ink.conflictText), (tree.staged, ink.staged),
            (tree.modified, ink.modified), (tree.untracked, ink.secondary),
        ]
        HStack(spacing: 0) {
            ForEach(cells.indices, id: \.self) { index in
                Group {
                    if let value = cells[index].0 {
                        if value == 0 { Circle().fill(ink.zero).frame(width: 3, height: 3) }
                        else { Text(RepoCount.short(value)).font(ink.counts).foregroundStyle(cells[index].1) }
                    } else {
                        Color.clear.frame(width: 3, height: 3)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }
}

enum RepoCount {
    /// 8520 → "8.5k", 12000 → "12k".
    static func short(_ value: Int) -> String {
        guard value >= 1000 else { return "\(value)" }
        let k = Double(value) / 1000
        return k < 10 ? String(format: "%.1fk", k).replacingOccurrences(of: ".0k", with: "k") : "\(Int(k))k"
    }
}

/// A row of the large panel: dot, name, branch (a menu), and the counts, or the buttons while
/// you're on it.
private struct TreeRow: View {
    let tree: GitTree
    @ObservedObject var watch: RepoWatch
    @ObservedObject var pointer: PanelPointer
    @Environment(\.repoInk) private var ink
    private let frame = State(initialValue: CGRect.zero)
    private let picked = State(initialValue: false)

    var body: some View {
        let hovering = pointer.location.map { frame.wrappedValue.contains($0) } ?? false
        let showActions = hovering || picked.wrappedValue || watch.busy[tree.path] != nil
        HStack(spacing: 8) {
            StateDot(tree: tree, busy: watch.busy[tree.path] != nil)
            VStack(alignment: .leading, spacing: 0) {
                Text(tree.name).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                BranchMenu(tree: tree, watch: watch, size: 11)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ZStack(alignment: .trailing) {
                Counts(tree: tree).opacity(showActions ? 0 : 1).blur(radius: showActions ? 3 : 0)
                RepoButtons(tree: tree, watch: watch, size: 22).opacity(showActions ? 1 : 0).blur(radius: showActions ? 0 : 3)
                    .allowsHitTesting(showActions)
            }
            .frame(width: 192)
        }
        .frame(height: 42)
        .overlay(alignment: .top) { ink.divider.frame(height: 1) }
        .contentShape(Rectangle())
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(PanelPointer.space)) }) { frame.wrappedValue = $0 }
        .onChange(of: hovering) { _, now in if !now { picked.wrappedValue = false } }
        .onTapGesture { picked.wrappedValue.toggle() }
        .animation(Motion.animation(Motion.contentSwap), value: showActions)
    }
}

/// The status dot; a turning ring while a button's command runs.
private struct StateDot: View {
    let tree: GitTree
    let busy: Bool
    @Environment(\.repoInk) private var ink
    var body: some View {
        ZStack {
            if busy {
                TurningRing(color: ink.changedDot, lineWidth: 1.6).frame(width: 9, height: 9).transition(.scale.combined(with: .opacity))
            } else if tree.state != .clean {
                Circle().fill(ink.dot(tree.state)).frame(width: 7, height: 7).transition(.scale.combined(with: .opacity))
            }
        }
        .frame(width: 9, height: 9)
        .help(tree.operation.map { "\($0.capitalized) in progress" } ?? tree.error ?? "")
        .animation(Motion.animation(Motion.contentSwap), value: busy)
    }
}

// MARK: - The branch menu and the buttons

/// The branch, as a menu of your branches (most recent first). Switching runs `git switch`;
/// one checked out in another worktree is shown but can't be picked there.
struct BranchMenu: View {
    let tree: GitTree
    @ObservedObject var watch: RepoWatch
    var size: CGFloat
    var chip = false
    @Environment(\.repoInk) private var ink

    var body: some View {
        Menu {
            let others = tree.branches.filter { $0.name != tree.branch }
            if others.isEmpty { Text("No other branches") }
            ForEach(others.prefix(30), id: \.name) { branch in
                Button(branch.elsewhere.map { "\(branch.name)   (in \($0))" } ?? branch.name) {
                    watch.perform(.checkout(branch.name), on: tree)
                }
                .disabled(branch.elsewhere != nil)
            }
            if let branch = tree.branch {
                Divider()
                Button("Copy “\(branch)”") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(branch, forType: .string)
                }
            }
        } label: {
            HStack(spacing: 5) {
                if chip { Image(systemName: "arrow.triangle.branch").font(.system(size: 10, weight: .bold)) }
                Text(tree.branchLabel).font(ink.branch(size)).lineLimit(1).truncationMode(.middle)
            }
            .foregroundStyle(chip ? ink.text.opacity(0.8) : ink.secondary)
            .padding(.horizontal, chip ? 8 : 0)
            .padding(.vertical, chip ? 3 : 0)
            .background { if chip { RoundedRectangle(cornerRadius: 6, style: .continuous).fill(ink.control) } }
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(watch.busy[tree.path] != nil)
        .help("Switch branch")
    }
}

/// Pull, Push (asks once more: "Push 3?") and Submodules (your `git sup`). Ones with nothing to
/// do are dimmed, not hidden.
struct RepoButtons: View {
    let tree: GitTree
    @ObservedObject var watch: RepoWatch
    var size: CGFloat = 22
    private let confirming = State(initialValue: false)

    var body: some View {
        let busy = watch.busy[tree.path] != nil
        let upstream = tree.upstream != nil
        HStack(spacing: 6) {
            RepoIconButton(symbol: "arrow.down", label: "Pull" + (tree.behind > 0 ? " \(tree.behind)" : ""), size: size,
                           enabled: !busy && upstream) { watch.perform(.pull, on: tree) }
            if confirming.wrappedValue {
                Button {
                    confirming.wrappedValue = false
                    watch.perform(upstream ? .push : .publish, on: tree)
                } label: {
                    Text(upstream ? "Push \(tree.ahead)?" : "Publish?")
                        .font(.system(size: 11, weight: .bold))
                        .padding(.horizontal, 8)
                        .frame(height: size)
                        .background(Capsule().fill(Color(red: 0.04, green: 0.52, blue: 1).gradient))
                        .contentShape(Capsule())
                }
                .buttonStyle(PressableStyle())
                .help(upstream ? "Push to \(tree.upstream ?? "")" : "Push and track origin/\(tree.branch ?? "")")
                .transition(.blurReplace.combined(with: .scale(0.8)))
            } else {
                RepoIconButton(symbol: "arrow.up", label: upstream ? "Push" + (tree.ahead > 0 ? " \(tree.ahead)" : "") : "Publish this branch",
                               size: size, enabled: !busy && tree.branch != nil && (!upstream || tree.ahead > 0)) {
                    confirming.wrappedValue = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { confirming.wrappedValue = false }
                }
                .transition(.blurReplace.combined(with: .scale(0.8)))
            }
            RepoIconButton(symbol: "shippingbox", label: "Update submodules (git sup)", size: size,
                           enabled: !busy && tree.hasSubmodules) { watch.perform(.submodules, on: tree) }
        }
        .animation(Motion.animation(Motion.contentSwap), value: confirming.wrappedValue)
    }
}

private struct RepoIconButton: View {
    let symbol: String
    @Environment(\.repoInk) private var ink
    let label: String
    let size: CGFloat
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.45, weight: .bold))
                .frame(width: size, height: size)
                .background(Circle().fill(ink.control))
                .contentShape(Circle())
        }
        .buttonStyle(PressableStyle())
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.3)
        .help(label)
        .accessibilityLabel(label)
    }
}

private struct FolderGlyph: View {
    let size: CGFloat
    @Environment(\.repoInk) private var ink
    var body: some View {
        Image(systemName: "folder")
            .font(.system(size: size * 0.85, weight: .semibold))
            .foregroundStyle(ink.folder)
            .frame(width: size, height: size)
    }
}

// MARK: - Medium: needs you

private struct NeedsPanel: View {
    @ObservedObject var watch: RepoWatch
    let pointer: PanelPointer
    let trees: [GitTree]
    @Environment(\.repoInk) private var ink

    var body: some View {
        let needing = trees.filter(\.needsYou).sorted(by: GitTree.worstFirst)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: needing.isEmpty ? "checkmark.circle" : "exclamationmark.triangle")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(needing.isEmpty ? ink.staged : ink.conflictText)
                    Text(needing.isEmpty ? "All clear" : "Needs you").font(.system(size: 13, weight: .semibold))
                }
                Spacer()
                Text("\(needing.count) of \(trees.count)").font(.system(size: 12)).foregroundStyle(ink.secondary)
            }
            .frame(height: 22)
            if needing.isEmpty {
                Text("Nothing to pull, push or resolve.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(ink.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        ForEach(needing) { tree in
                            NeedRow(tree: tree, watch: watch, pointer: pointer)
                                .frame(height: NeedRow.height)
                                .transition(.opacity.combined(with: .blurReplace))
                        }
                    }
                    .animation(Motion.animation(Motion.contentSwap), value: needing.map(\.id))
                }
                .scrollIndicators(.automatic)
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .padding(18)
    }
}

private struct NeedRow: View {
    /// Two rows fill the panel at its usual size.
    static let height: CGFloat = 64
    let tree: GitTree
    @ObservedObject var watch: RepoWatch
    @ObservedObject var pointer: PanelPointer
    @Environment(\.repoInk) private var ink
    private let frame = State(initialValue: CGRect.zero)
    private let picked = State(initialValue: false)

    var body: some View {
        let (number, label, red): (String, String, Bool) =
            tree.conflicts > 0 ? (RepoCount.short(tree.conflicts), "conflict\(tree.conflicts == 1 ? "" : "s")", true)
            : tree.operation != nil ? ("…", tree.operation ?? "", true)
            : tree.behind > 0 ? (RepoCount.short(tree.behind), "behind", false)
            : (RepoCount.short(tree.ahead), "to push", false)
        let hovering = pointer.location.map { frame.wrappedValue.contains($0) } ?? false
        let showActions = hovering || picked.wrappedValue || watch.busy[tree.path] != nil
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(tree.name).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                BranchMenu(tree: tree, watch: watch, size: 11.5)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ZStack(alignment: .trailing) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(number).font(ink.number(28))
                        .foregroundStyle(red ? ink.conflictText : ink.text)
                        .contentTransition(.numericText())
                    Text(label).font(.system(size: 12)).foregroundStyle(ink.secondary)
                }
                .opacity(showActions ? 0 : 1).blur(radius: showActions ? 3 : 0)
                RepoButtons(tree: tree, watch: watch, size: 26)
                    .opacity(showActions ? 1 : 0).blur(radius: showActions ? 0 : 3)
                    .allowsHitTesting(showActions)
            }
        }
        .frame(maxHeight: .infinity)
        .overlay(alignment: .top) { ink.divider.frame(height: 1) }
        .contentShape(Rectangle())
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(PanelPointer.space)) }) { frame.wrappedValue = $0 }
        .onChange(of: hovering) { _, now in if !now { picked.wrappedValue = false } }
        .onTapGesture { picked.wrappedValue.toggle() }
        .animation(Motion.animation(Motion.contentSwap), value: showActions)
    }
}

// MARK: - Small: overview

private struct OverviewPanel: View {
    let trees: [GitTree]
    let folder: String
    @Environment(\.repoInk) private var ink

    var body: some View {
        let changed = trees.filter { $0.state != .clean }.count
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    FolderGlyph(size: 14)
                    Text(folder).lineLimit(1)
                }
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(ink.secondary)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(changed)").font(ink.number(44))
                        .contentTransition(.numericText())
                    Text("of \(trees.count) changed").font(.system(size: 12)).foregroundStyle(ink.secondary)
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
            }
            Spacer(minLength: 8)
            ViewThatFits(in: .vertical) {
                tiles
                ScrollView(.vertical) { tiles }.scrollIndicators(.automatic)
            }
        }
        .padding(16)
        .animation(Motion.animation(Motion.contentSwap), value: changed)
    }

    /// A tile per repo, as many to a row as fit.
    private var tiles: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 14, maximum: 22), spacing: 4)], spacing: 4) {
            ForEach(trees) { tree in
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(ink.dot(tree.state))
                    .frame(height: 14)
                    .help("\(tree.name) · \(tree.branchLabel)")
            }
        }
    }
}

// MARK: - Small: one repo

private struct RepoPanel: View {
    @ObservedObject var watch: RepoWatch
    @ObservedObject var pointer: PanelPointer
    let tree: GitTree
    @Environment(\.repoInk) private var ink
    private let picked = State(initialValue: false)

    var body: some View {
        let showActions = pointer.location != nil || picked.wrappedValue || watch.busy[tree.path] != nil
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(tree.name).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    if watch.busy[tree.path] != nil {
                        TurningRing(color: ink.changedDot, lineWidth: 1.6).frame(width: 10, height: 10)
                    }
                }
                BranchMenu(tree: tree, watch: watch, size: 11.5, chip: true)
            }
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                Big(value: tree.staged, label: "Staged", color: ink.staged)
                Big(value: tree.modified, label: "Modified", color: ink.modified)
                Big(value: tree.untracked, label: "Untracked", color: ink.text)
            }
            Spacer(minLength: 0)
            ZStack(alignment: .leading) {
                HStack(spacing: 12) {
                    Label { Text(tree.upstream == nil ? "no upstream" : "\(tree.ahead) ahead") } icon: { Image(systemName: "arrow.up").font(.system(size: 10, weight: .bold)) }
                        .labelStyle(TightLabel())
                    if tree.behind > 0 {
                        Label { Text("\(tree.behind) behind") } icon: { Image(systemName: "arrow.down").font(.system(size: 10, weight: .bold)) }
                            .labelStyle(TightLabel())
                    }
                    Label { Text("\(tree.stashes)") } icon: { Image(systemName: "square.stack.3d.up").font(.system(size: 10, weight: .bold)) }
                        .labelStyle(TightLabel())
                        .help("Stashes")
                }
                .font(.system(size: 12))
                .foregroundStyle(ink.secondary)
                .opacity(showActions ? 0 : 1).blur(radius: showActions ? 3 : 0)
                RepoButtons(tree: tree, watch: watch, size: 24)
                    .opacity(showActions ? 1 : 0).blur(radius: showActions ? 0 : 3)
                    .allowsHitTesting(showActions)
            }
            .frame(height: 24)
        }
        .padding(16)
        .contentShape(Rectangle())
        .onTapGesture { picked.wrappedValue.toggle() }
        .onChange(of: pointer.location == nil) { _, gone in if gone { picked.wrappedValue = false } }
        .animation(Motion.animation(Motion.contentSwap), value: showActions)
    }

    private struct Big: View {
        let value: Int
        @Environment(\.repoInk) private var ink
        let label: String
        let color: Color
        var body: some View {
            VStack(alignment: .leading, spacing: 2) {
                Text(RepoCount.short(value)).font(ink.number(20))
                    .foregroundStyle(value == 0 ? ink.secondary : color)
                    .contentTransition(.numericText())
                Text(label).font(.system(size: 11)).foregroundStyle(ink.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon; configuration.title }
    }
}

// MARK: - The grip, and the pointer

/// Bottom-right: drag it to resize the panel. Shows while the pointer is over the panel.
private struct ResizeGrip: View {
    let color: Color
    let shown: Bool

    var body: some View {
        // Only the lines fade: the corner takes the drag whether or not they're showing.
        Canvas { context, size in
            var lines = Path()
            for inset in [3.0, 7.0, 11.0] {
                lines.move(to: CGPoint(x: size.width - 3, y: inset))
                lines.addLine(to: CGPoint(x: inset, y: size.height - 3))
            }
            context.stroke(lines, with: .color(color), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
        }
        .frame(width: 16, height: 16)
        .opacity(shown ? 0.8 : 0)
        .animation(Motion.animation(Motion.contentSwap), value: shown)
        .padding(6)
        .contentShape(Rectangle())
        .help("Drag to resize")
    }
}

/// Over the whole panel: tells `PanelPointer` where the pointer is, whether or not Notch is the
/// active app. Lets every click through.
struct PointerTracker: NSViewRepresentable {
    let pointer: PanelPointer
    let scale: CGFloat

    func makeNSView(context: Context) -> TrackerView { TrackerView(pointer: pointer, scale: scale) }
    func updateNSView(_ view: TrackerView, context: Context) {}

    final class TrackerView: NSView {
        let pointer: PanelPointer
        let scale: CGFloat
        init(pointer: PanelPointer, scale: CGFloat) {
            self.pointer = pointer; self.scale = scale
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                           owner: self, userInfo: nil))
        }
        override func mouseEntered(with event: NSEvent) { report(event) }
        override func mouseMoved(with event: NSEvent) { report(event) }
        override func mouseExited(with event: NSEvent) { MainActor.assumeIsolated { pointer.location = nil } }
        private func report(_ event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            let design = CGPoint(x: point.x / scale, y: (isFlipped ? point.y : bounds.height - point.y) / scale)
            MainActor.assumeIsolated { pointer.location = design }
        }
    }
}
