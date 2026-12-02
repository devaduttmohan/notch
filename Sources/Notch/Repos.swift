import AppKit
import Combine
import CoreServices

// The git trees in a folder you choose, for the desktop panels: each repo and linked worktree
// (worktrees outside the folder too), its branch, and six counts. Submodules fold into their
// repo. Reads never take git's lock (GIT_OPTIONAL_LOCKS=0), so they can't get in the way of a
// commit; only the panels' own buttons change anything.

struct GitBranch: Equatable, Sendable {
    var name: String
    /// Checked out in another worktree (its folder's name): git won't switch to it here.
    var elsewhere: String?
}

/// One working tree: a repo, or a linked worktree of one.
struct GitTree: Identifiable, Equatable, Sendable {
    enum State: Int, Comparable {
        case clean, changed, conflict
        static func < (a: State, b: State) -> Bool { a.rawValue < b.rawValue }
    }

    var path: String
    var name: String
    var repo: String                 // the main repo's folder (its own, for a repo)
    var isWorktree = false
    var branch: String?              // nil when the HEAD is detached
    var head = ""                    // short commit id
    var upstream: String?
    var ahead = 0, behind = 0
    var staged = 0, modified = 0, untracked = 0, conflicts = 0, stashes = 0
    var operation: String?           // "merging", "rebasing", "cherry-picking", "reverting"
    var hasSubmodules = false
    var branches: [GitBranch] = []   // for the branch menu, most recent first
    var error: String?

    var id: String { path }
    var changes: Int { staged + modified + untracked }
    var state: State {
        if conflicts > 0 || operation != nil { return .conflict }
        return changes > 0 || ahead > 0 || behind > 0 ? .changed : .clean
    }
    /// Something to do: resolve, pull or push.
    var needsYou: Bool { conflicts > 0 || operation != nil || behind > 0 || ahead > 0 }
    var branchLabel: String { branch ?? "detached at \(head)" }

    /// Worst first: conflicts, then behind, then ahead, then the most changes, then by name.
    static func worstFirst(_ a: GitTree, _ b: GitTree) -> Bool {
        if a.state != b.state { return a.state > b.state }
        if a.conflicts != b.conflicts { return a.conflicts > b.conflicts }
        if (a.behind > 0) != (b.behind > 0) { return a.behind > 0 }
        if a.behind != b.behind { return a.behind > b.behind }
        if (a.ahead > 0) != (b.ahead > 0) { return a.ahead > 0 }
        if a.changes != b.changes { return a.changes > b.changes }
        return a.name.localizedStandardCompare(b.name) == .orderedAscending
    }
}

// MARK: - Reading git

enum GitStatus {
    /// `git status --porcelain=v2 --branch --show-stash` into the tree's branch and counts.
    static func parse(_ output: String, into tree: inout GitTree) {
        tree.branch = nil; tree.upstream = nil
        tree.ahead = 0; tree.behind = 0; tree.staged = 0; tree.modified = 0
        tree.untracked = 0; tree.conflicts = 0; tree.stashes = 0
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            if line.hasPrefix("# branch.oid ") {
                tree.head = String(line.dropFirst(13).prefix(7))
            } else if line.hasPrefix("# branch.head ") {
                let name = String(line.dropFirst(14))
                tree.branch = name == "(detached)" ? nil : name
            } else if line.hasPrefix("# branch.upstream ") {
                tree.upstream = String(line.dropFirst(18))
            } else if line.hasPrefix("# branch.ab ") {
                for part in line.dropFirst(12).split(separator: " ") {
                    if part.hasPrefix("+") { tree.ahead = Int(part.dropFirst()) ?? 0 }
                    if part.hasPrefix("-") { tree.behind = Int(part.dropFirst()) ?? 0 }
                }
            } else if line.hasPrefix("# stash ") {
                tree.stashes = Int(line.dropFirst(8)) ?? 0
            } else if line.hasPrefix("1 ") || line.hasPrefix("2 ") {
                let xy = line.dropFirst(2).prefix(2)
                if xy.first != "." { tree.staged += 1 }
                if xy.last != "." { tree.modified += 1 }
            } else if line.hasPrefix("u ") {
                tree.conflicts += 1
            } else if line.hasPrefix("? ") {
                tree.untracked += 1
            }
        }
    }

    /// `git for-each-ref` (name NUL worktree path, one per line) into the branch menu.
    static func branches(_ output: String, here: String) -> [GitBranch] {
        output.split(separator: "\n", omittingEmptySubsequences: true).map { line in
            let parts = line.split(separator: "\0", maxSplits: 1, omittingEmptySubsequences: false)
            let place = parts.count > 1 ? String(parts[1]) : ""
            let elsewhere = place.isEmpty || place == here ? nil : (place as NSString).lastPathComponent
            return GitBranch(name: String(parts[0]), elsewhere: elsewhere)
        }
    }
}

enum GitDiscovery {
    struct Found: Equatable {
        enum Kind { case repo, worktree }
        var path: String
        var kind: Kind
        var gitdir: String       // its git directory (a worktree's own, under the repo's .git/worktrees)
        var repo: String         // the main repo's folder
    }

    /// Folders not worth walking into for repos (dependencies and build output).
    static let skipped: Set<String> = ["node_modules", ".build", "build", "dist", "DerivedData", "Pods", "vendor",
                                       ".next", "target", ".venv", "venv", ".cache", "coverage", "tmp"]

    /// Repos and worktrees under `root`, at most `depth` folders down, without looking inside a
    /// repo (its submodules are its own); then each repo's worktrees that live elsewhere.
    static func scan(_ root: String, depth: Int = 3) -> [Found] {
        let fm = FileManager.default
        var found: [Found] = []
        var queue: [(String, Int)] = [(root, 0)]
        while !queue.isEmpty {
            let (folder, level) = queue.removeFirst()
            if let git = gitEntry(folder) {
                found.append(git)
                continue
            }
            guard level < depth, let names = try? fm.contentsOfDirectory(atPath: folder) else { continue }
            for name in names.sorted() where !name.hasPrefix(".") && !skipped.contains(name) {
                let path = folder + "/" + name
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue,
                      (try? fm.destinationOfSymbolicLink(atPath: path)) == nil else { continue }
                queue.append((path, level + 1))
            }
        }
        // Worktrees of these repos that live outside the folder.
        let known = Set(found.map(\.path))
        for repo in found where repo.kind == .repo {
            for worktree in worktrees(of: repo) where !known.contains(worktree.path) {
                found.append(worktree)
            }
        }
        return found
    }

    /// The folder's own `.git`: a folder (a repo), or a file pointing at a worktree's git
    /// directory. A submodule's (pointing into a repo's .git/modules) isn't a tree of its own.
    static func gitEntry(_ folder: String) -> Found? {
        let dotGit = folder + "/.git"
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDir) else { return nil }
        if isDir.boolValue { return Found(path: folder, kind: .repo, gitdir: dotGit, repo: folder) }
        guard let text = try? String(contentsOfFile: dotGit, encoding: .utf8),
              let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
        var gitdir = line.dropFirst(7).trimmingCharacters(in: .whitespaces)
        if !gitdir.hasPrefix("/") { gitdir = ((folder as NSString).appendingPathComponent(gitdir) as NSString).standardizingPath }
        if let range = gitdir.range(of: "/.git/worktrees/") {
            return Found(path: folder, kind: .worktree, gitdir: gitdir, repo: String(gitdir[..<range.lowerBound]))
        }
        if gitdir.contains("/.git/modules/") { return nil }
        return Found(path: folder, kind: .repo, gitdir: gitdir, repo: folder)   // a repo with its git dir elsewhere
    }

    /// A repo's linked worktrees, from its .git/worktrees/*/gitdir files (no git process).
    static func worktrees(of repo: Found) -> [Found] {
        let folder = repo.gitdir + "/worktrees"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return [] }
        return names.sorted().compactMap { name in
            guard let pointer = try? String(contentsOfFile: "\(folder)/\(name)/gitdir", encoding: .utf8) else { return nil }
            let path = (pointer.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).deletingLastPathComponent
            guard FileManager.default.fileExists(atPath: path + "/.git") else { return nil }   // pruned or moved
            return Found(path: path, kind: .worktree, gitdir: "\(folder)/\(name)", repo: repo.path)
        }
    }

    /// A merge, rebase, cherry-pick or revert under way, from the git directory's marker files.
    static func operation(in gitdir: String) -> String? {
        let fm = FileManager.default
        if fm.fileExists(atPath: gitdir + "/rebase-merge") || fm.fileExists(atPath: gitdir + "/rebase-apply") { return "rebasing" }
        if fm.fileExists(atPath: gitdir + "/MERGE_HEAD") { return "merging" }
        if fm.fileExists(atPath: gitdir + "/CHERRY_PICK_HEAD") { return "cherry-picking" }
        if fm.fileExists(atPath: gitdir + "/REVERT_HEAD") { return "reverting" }
        return nil
    }
}

/// Runs git (and, for the buttons, with the PATH your terminal has, so hooks find node and co.).
enum Git {
    nonisolated static let path = ["/opt/homebrew/bin/git", "/usr/local/bin/git", "/usr/bin/git"]
        .first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/git"

    struct Result: Sendable {
        var status: Int32
        var output: String
        var errors: String
        var ok: Bool { status == 0 }
    }

    /// Runs git in `folder`. Never asks for anything (no terminal), gives up after `timeout`.
    nonisolated static func run(_ folder: String, _ arguments: [String], timeout: TimeInterval = 30,
                                readOnly: Bool = true, environment extra: [String: String] = [:]) -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: folder)
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"                 // no password prompts with no one to answer
        if readOnly { environment["GIT_OPTIONAL_LOCKS"] = "0" }   // never hold index.lock while you commit
        environment.merge(extra) { _, new in new }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do { try process.run() } catch { return Result(status: -1, output: "", errors: "\(error.localizedDescription)") }
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        // Read both pipes at once: a full stderr pipe would otherwise stall a chatty command.
        let errors = Held(Data())
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async { errors.value = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        let output = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        watchdog.cancel()
        return Result(status: process.terminationStatus, output: String(decoding: output, as: UTF8.self),
                      errors: String(decoding: errors.value, as: UTF8.self))
    }

    /// One tree's status, operation, branches and last change.
    nonisolated static func read(_ found: GitDiscovery.Found) -> GitTree {
        var tree = GitTree(path: found.path, name: (found.path as NSString).lastPathComponent, repo: found.repo,
                           isWorktree: found.kind == .worktree)
        let status = run(found.path, ["status", "--porcelain=v2", "--branch", "--show-stash"])
        if status.ok { GitStatus.parse(status.output, into: &tree) } else { tree.error = Self.reason(status) }
        tree.operation = GitDiscovery.operation(in: found.gitdir)
        tree.hasSubmodules = FileManager.default.fileExists(atPath: found.path + "/.gitmodules")
        let refs = run(found.path, ["for-each-ref", "--sort=-committerdate", "--count=40",
                                    "--format=%(refname:short)%00%(worktreepath)", "refs/heads"])
        if refs.ok { tree.branches = GitStatus.branches(refs.output, here: found.path) }
        return tree
    }

    /// The line of git's error worth showing: an error:/fatal:/rejected line, or the last one.
    nonisolated static func reason(_ result: Result) -> String {
        let lines = (result.errors + "\n" + result.output).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("hint:") }
        let line = lines.first { $0.hasPrefix("error:") || $0.hasPrefix("fatal:") || $0.hasPrefix("! [") } ?? lines.last ?? "exit \(result.status)"
        let trimmed = line.replacingOccurrences(of: #"^(error|fatal): "#, with: "", options: .regularExpression)
        return trimmed.count > 110 ? String(trimmed.prefix(107)) + "…" : trimmed
    }

    /// Your terminal's PATH (from a login shell, once), so git hooks find node, npm and the rest.
    nonisolated private static let shellPath = Held<String?>(nil)
    nonisolated static func terminalPath() -> String {
        shellPath.lock.lock()
        defer { shellPath.lock.unlock() }
        if let known = shellPath.stored { return known }
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-ilc", "printf '%s' \"$PATH\""]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let out = Pipe()
        process.standardOutput = out
        var found = ""
        if (try? process.run()) != nil {
            let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: watchdog)
            found = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            watchdog.cancel()
        }
        let fallback = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let value = found.split(separator: "\n").last.map(String.init).flatMap { $0.contains("/usr/bin") ? $0 : nil } ?? fallback
        shellPath.stored = value
        return value
    }
}

/// A value shared between threads, behind a lock.
final class Held<Value>: @unchecked Sendable {
    let lock = NSLock()
    var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

// MARK: - The buttons

enum RepoAction: Equatable, Sendable {
    case checkout(String), pull, push, publish, submodules

    var verb: String {
        switch self {
        case .checkout: "Checkout"
        case .pull: "Pull"
        case .push, .publish: "Push"
        case .submodules: "Submodule update"
        }
    }

    /// What it runs. Submodules: your `git sup` alias when you have one (so the button follows
    /// it), otherwise what it stands for here.
    nonisolated func arguments(in tree: GitTree, hasSupAlias: Bool) -> [String] {
        switch self {
        case .checkout(let branch): ["switch", branch]
        case .pull: ["pull"]
        case .push: ["push"]
        case .publish: ["push", "--set-upstream", "origin", tree.branch ?? "HEAD"]
        case .submodules: hasSupAlias ? ["sup"] : ["submodule", "update", "--init", "--recursive"]
        }
    }

    /// The banner's line when it worked.
    nonisolated func success(_ result: Git.Result, before: GitTree) -> String {
        let text = result.output + "\n" + result.errors
        switch self {
        case .checkout(let branch): return "On \(branch)"
        case .pull:
            if text.contains("Already up to date") { return "Already up to date" }
            if let summary = text.split(separator: "\n").first(where: { $0.contains("changed,") || $0.contains("changed") && $0.contains("file") }) {
                return "Pulled · " + summary.trimmingCharacters(in: .whitespaces)
            }
            return "Pulled \(before.behind) commit\(before.behind == 1 ? "" : "s")"
        case .push:
            if text.contains("Everything up-to-date") { return "Nothing new to push" }
            return "Pushed \(before.ahead) commit\(before.ahead == 1 ? "" : "s") to \(before.upstream ?? "its upstream")"
        case .publish: return "Pushed and tracking origin/\(before.branch ?? "")"
        case .submodules:
            let count = text.split(separator: "\n").filter { $0.contains("checked out") }.count
            return count == 0 ? "Submodules up to date" : "\(count) submodule\(count == 1 ? "" : "s") updated"
        }
    }
}

// MARK: - Watching the folder

@MainActor final class RepoWatch: ObservableObject {
    static let shared = RepoWatch()

    /// Worst first.
    @Published private(set) var trees: [GitTree] = []
    @Published private(set) var folder = ""
    @Published private(set) var scanned: Date?
    /// Trees with a button's git command running, and which.
    @Published private(set) var busy: [String: RepoAction] = [:]

    var onBanner: ((Banner) -> Void)?
    var isAway: () -> Bool = { false }

    private var found: [GitDiscovery.Found] = []
    private var stream: FSEventStreamRef?
    private var watched: [String] = []
    private var dirty: Set<String> = []
    private var lastRead: [String: Date] = [:]
    private var settle: Timer?
    private var periodic: Timer?
    private var scanning = false
    private var settingsWatch: AnyCancellable?
    private let work = DispatchQueue(label: "notch.repos", attributes: .concurrent)
    private let limit = DispatchSemaphore(value: 4)

    /// A tree's re-read waits this long after its last one (a build churning files can't keep
    /// git busy).
    static let cooldown: TimeInterval = 5

    func start() {
        settingsWatch = SettingsStore.shared.$value.dropFirst().sink { [weak self] new in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.settingsChanged(new) } }
        }
        settingsChanged(SettingsStore.shared.value)
    }

    private func settingsChanged(_ settings: NotchSettings) {
        let wanted = settings.repoPanels ? (settings.repoFolder as NSString).expandingTildeInPath : ""
        guard wanted != folder || (wanted.isEmpty && !trees.isEmpty) else { return }
        folder = wanted
        stopWatching()
        trees = []; found = []; scanned = nil
        periodic?.invalidate()
        guard !wanted.isEmpty else { return }
        rescan()
        // A full look now and then catches what the file events miss (a fetch elsewhere, say).
        periodic = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.rescan() }
        }
        periodic?.tolerance = 60
    }

    /// Find the trees again and read them all.
    func rescan() {
        guard !folder.isEmpty, !scanning, !isAway() else { return }
        scanning = true
        let root = folder
        work.async { [weak self] in
            let found = GitDiscovery.scan(root)
            let trees = Self.readAll(found, limit: self?.limit)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.folder == root else { return }
                    self.scanning = false
                    self.found = found
                    let now = Date()
                    for tree in trees { self.lastRead[tree.path] = now }
                    self.publish(trees)
                    self.scanned = now
                    self.watch(found)
                    log("repos: \(trees.count) tree\(trees.count == 1 ? "" : "s") in \((root as NSString).abbreviatingWithTildeInPath)"
                        + " (\(found.filter { $0.kind == .worktree }.count) worktrees), \(trees.filter { $0.state != .clean }.count) changed")
                }
            }
        }
    }

    nonisolated private static func readAll(_ found: [GitDiscovery.Found], limit: DispatchSemaphore?) -> [GitTree] {
        let trees = Held([GitTree?](repeating: nil, count: found.count))
        DispatchQueue.concurrentPerform(iterations: found.count) { index in
            limit?.wait()
            let tree = Git.read(found[index])
            limit?.signal()
            trees.lock.lock(); trees.stored[index] = tree; trees.lock.unlock()
        }
        return trees.value.compactMap { $0 }
    }

    /// Re-read these trees (after a file change, or a button), in the background.
    func refresh(_ paths: Set<String>) {
        let targets = found.filter { paths.contains($0.path) }
        guard !targets.isEmpty else { return }
        let now = Date()
        for target in targets { lastRead[target.path] = now }
        work.async { [weak self] in
            let fresh = Self.readAll(targets, limit: self?.limit)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    var trees = self.trees
                    for tree in fresh {
                        if let index = trees.firstIndex(where: { $0.path == tree.path }) { trees[index] = tree } else { trees.append(tree) }
                    }
                    self.publish(trees)
                }
            }
        }
    }

    /// The trees the panels show: the ones you chose (by `key`), in the order you put them (one
    /// that's gone is skipped). Not chosen any yet: every tree, by name.
    nonisolated static func shown(_ trees: [GitTree], chosen: [String]) -> [GitTree] {
        guard !chosen.isEmpty else {
            return trees.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        let byKey = Dictionary(trees.map { (key($0.path), $0) }, uniquingKeysWith: { first, _ in first })
        return chosen.compactMap { byKey[$0] }
    }

    /// How a tree is remembered in settings (chosen, pinned): its path from your home folder.
    nonisolated static func key(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

    /// Shows these trees without reading anything (renders and tests).
    func preview(folder: String, trees: [GitTree]) {
        self.folder = folder
        scanned = Date()
        publish(trees)
    }

    private func publish(_ trees: [GitTree]) {
        let sorted = trees.sorted(by: GitTree.worstFirst)
        if sorted != self.trees { self.trees = sorted }
    }

    // MARK: File events

    private func watch(_ found: [GitDiscovery.Found]) {
        let paths = Array(Set([folder] + found.map(\.path).filter { !$0.hasPrefix(folder + "/") }
                                        + found.map(\.gitdir).filter { !$0.hasPrefix(folder + "/") })).sorted()
        guard paths != watched else { return }
        stopWatching()
        watched = paths
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
                                             | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(nil, { _, info, _, paths, _, _ in
            guard let info else { return }
            let watch = Unmanaged<RepoWatch>.fromOpaque(info).takeUnretainedValue()
            let changed = (Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as NSArray) as? [String] ?? []
            MainActor.assumeIsolated { watch.changed(changed) }
        }, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0, flags) else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    private func stopWatching() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
        watched = []
    }

    /// Files changed: mark their trees, and read them once things settle.
    func changed(_ paths: [String]) {
        for path in paths where !Self.ignored(path) {
            if let tree = owner(of: path) { dirty.insert(tree) }
        }
        guard !dirty.isEmpty else { return }
        settle?.invalidate()
        settle = Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush() }
        }
    }

    private func flush() {
        guard !isAway() else { return }
        let now = Date()
        let ready = dirty.filter { now.timeIntervalSince(lastRead[$0] ?? .distantPast) >= Self.cooldown }
        dirty.subtract(ready)
        refresh(ready)
        if !dirty.isEmpty {   // the rest, once their cooldown is over
            settle = Timer.scheduledTimer(withTimeInterval: Self.cooldown, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.flush() }
            }
        }
    }

    /// Git's own bookkeeping that doesn't change what the panels show.
    nonisolated static func ignored(_ path: String) -> Bool {
        path.contains("/.git/objects/") || path.contains("/.git/logs/") || path.hasSuffix(".lock")
            || path.contains("/node_modules/") || path.contains("/.git/modules/") && path.contains("/objects/")
    }

    /// The tree a changed file belongs to (the deepest one holding it), by its folder or its git dir.
    func owner(of path: String) -> String? {
        // Its git dir first: a worktree's lives inside its main repo's .git.
        if let tree = found.filter({ path == $0.gitdir || path.hasPrefix($0.gitdir + "/") }).max(by: { $0.gitdir.count < $1.gitdir.count }) {
            return tree.path
        }
        return found.filter { path == $0.path || path.hasPrefix($0.path + "/") }.max { $0.path.count < $1.path.count }?.path
    }

    // MARK: The buttons

    /// Runs a button's git command on a tree, then re-reads it; a banner says how it went.
    func perform(_ action: RepoAction, on tree: GitTree) {
        guard busy[tree.path] == nil else { return }
        busy[tree.path] = action
        let before = tree
        work.async { [weak self] in
            let hasSup = Git.run(tree.path, ["config", "--get", "alias.sup"]).ok
            let arguments = action.arguments(in: tree, hasSupAlias: hasSup)
            let network: Bool = switch action { case .pull, .push, .publish, .submodules: true; case .checkout: false }
            let result = Git.run(tree.path, arguments, timeout: network ? 300 : 60, readOnly: false,
                                 environment: ["PATH": Git.terminalPath()])
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.busy[tree.path] = nil
                    self.lastRead[tree.path] = .distantPast
                    self.refresh([tree.path])
                    let command = "git " + arguments.joined(separator: " ")
                    if result.ok {
                        log("repos: \(command) in \(tree.name): ok")
                        self.onBanner?(Banner(symbol: Self.symbol(action), tint: .green, title: "\(before.name)",
                                              subtitle: action.success(result, before: before), duration: 4))
                    } else {
                        let why = Git.reason(result)
                        log("repos: \(command) in \(tree.name) failed (\(result.status)): \(why)")
                        self.onBanner?(Banner(symbol: "exclamationmark.triangle.fill", tint: .red,
                                              title: "\(action.verb) failed · \(before.name)", subtitle: why, duration: 8))
                    }
                }
            }
        }
    }

    nonisolated static func symbol(_ action: RepoAction) -> String {
        switch action {
        case .checkout: "arrow.triangle.branch"
        case .pull: "arrow.down.circle.fill"
        case .push, .publish: "arrow.up.circle.fill"
        case .submodules: "shippingbox.fill"
        }
    }
}
