import Foundation

/// The exports on this Mac, shared with the `odf` command. A separate process works through them,
/// so they go on after the app quits and pick up where they stopped after a restart.
@MainActor final class ExportQueue {
    static let shared = ExportQueue()
    static var tool: URL? { Bundle.main.url(forAuxiliaryExecutable: "odf") }

    private let store = JobStore.standard
    private(set) var jobs: [Job] = []
    var changed: (() -> Void)?
    /// A job ended since the last refresh. Paused jobs can finish out of order.
    var ended: ((Job) -> Void)?
    /// The window is open. Other programs can add exports with `odf` at any time.
    var watching = false { didSet { refresh() } }
    private var timer: Timer?
    private var ticks = 0

    var active: [Job] { jobs.filter { $0.exitCode == nil } }
    var runnable: [Job] { active.filter { !$0.isPaused } }

    /// Finds unfinished work once, and starts it again if nothing is working on it.
    func resume() {
        refresh()
        if !runnable.isEmpty { run(["jobs"]) }
    }

    func add(_ movies: [URL], _ options: [String], load: String = "high", done: @escaping @MainActor @Sendable (Bool) -> Void) {
        run(["add", "--load", load] + options + ["--"] + movies.map(\.path), done: done)
    }

    func togglePause(_ job: Job, done: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard job.canPause || job.isPaused else { done(false); return }
        run([job.isPaused ? "resume" : "pause", job.id], done: done)
    }

    func cancel(_ job: Job) { run(["cancel", job.id]) }
    func retry(_ job: Job) { run(["retry", job.id]) }
    func clear() { run(["clear"]) }

    func refresh() {
        let latest = (try? store.list()) ?? []
        let working = Set(active.map(\.id))
        jobs = latest
        changed?()
        let finished = latest.filter { $0.exitCode != nil && working.contains($0.id) }
        // Don't hide a failure behind a success from the same refresh.
        if let job = finished.last(where: { $0.state == .failed }) ?? finished.last { ended?(job) }
        if active.isEmpty && !watching {
            timer?.invalidate()
            timer = nil
        } else if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
        }
    }

    private func tick() {
        refresh()
        ticks += 1
        // Starts the worker again if it was killed.
        if ticks % 30 == 0, !runnable.isEmpty { run(["jobs"]) }
    }

    private func run(_ arguments: [String], done: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        guard let tool = Self.tool else { done?(false); return }
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { process in
            let succeeded = process.terminationStatus == 0
            Task { @MainActor in
                self.refresh()
                done?(succeeded)
            }
        }
        do { try process.run() } catch { done?(false) }
    }
}
