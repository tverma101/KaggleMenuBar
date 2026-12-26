import Combine
import Foundation
import OSLog

@MainActor
final class NotebookStore: ObservableObject {
    private let logger = Logger(subsystem: "app.kernelwatch.KernelWatch", category: "Polling")
    enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case connected
    }

    enum SnapshotState: Equatable {
        case checking, active, idle, failed
    }

    var snapshotState: SnapshotState {
        if errorMessage != nil { return .failed }
        if lastUpdated == nil { return .checking }
        return activeRuns.isEmpty ? .idle : .active
    }

    @Published private(set) var connectionState: ConnectionState
    @Published private(set) var activeRuns: [NotebookRun] = []
    @Published private(set) var notebooksChecked = 0
    @Published private(set) var unavailableCount = 0
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var queueHistory: QueueHistory?
    @Published private(set) var errorMessage: String?
    @Published private(set) var isRefreshing = false
    @Published private(set) var retryAfter: Date?
    /// Consecutive failed checks. The first transient one is retried quietly.
    @Published private(set) var failureStreak = 0
    /// The newest failure, shown or not, for "Copy details".
    @Published private(set) var lastFailure: FailureRecord?
    /// How long the polling loop waits before the next check.
    private(set) var nextPollDelay: Duration = NotebookStore.pollInterval

    struct FailureRecord: Equatable {
        let message: String
        let failure: CommandFailure?
        let date: Date
        let streak: Int
    }

    /// Hardware whose runs the user keeps out of the menu bar. Runs whose
    /// hardware is unknown always show.
    @Published private(set) var hiddenAccelerators: Set<Accelerator>

    /// The active runs the menu bar shows.
    var menuBarRuns: [NotebookRun] {
        activeRuns.filter { run in run.accelerator.map { !hiddenAccelerators.contains($0) } ?? true }
    }

    /// Keep setup/checking/errors reachable; a confirmed idle account stays
    /// quiet, and so does one whose runs are all filtered out. Derive this from
    /// the snapshot so visibility cannot drift from the run list.
    var isStatusItemVisible: Bool {
        connectionState != .connected
            || lastUpdated == nil
            || errorMessage != nil
            || !menuBarRuns.isEmpty
    }

    private static let connectedPreference = "hasConnectedToKaggle"
    static let hiddenAcceleratorsPreference = "hiddenAccelerators"
    /// The hub re-reads active runs at this pace and `track` wakes the app at
    /// once. A run pushed elsewhere appears when the hub's cached newest page
    /// expires, or as soon as the user refreshes or opens the panel.
    static let pollInterval: Duration = .seconds(60)
    /// Opening the panel asks for fresh answers at most this often.
    static let panelRefreshAge: TimeInterval = 60
    /// Quick retries after the first and second failure in a row. A brief
    /// network drop or Kaggle 5xx then never reaches the panel.
    static let retryDelays: [Duration] = [.seconds(15), .seconds(45)]
    /// A transient failure is shown once it happens this many times in a row.
    static let failuresBeforeShowing = 2
    private let cli: any KaggleActivityProviding
    private let log: DiagnosticLog
    private var loggedSnapshot: (signature: String, date: Date)?
    private let defaults: UserDefaults
    private let now: () -> Date
    private var pollingTask: Task<Void, Never>?
    private var refreshRequested = false
    /// The next check should bypass the hub's cache.
    private var freshRequested = false
    private var lastFreshCheck: Date?

    private let isDemo: Bool

    init(cli: any KaggleActivityProviding = KaggleCLI(),
         defaults: UserDefaults = .standard,
         now: @escaping () -> Date = Date.init,
         startPolling: Bool = true,
         log: DiagnosticLog = .shared) {
        self.cli = cli
        self.defaults = defaults
        self.now = now
        self.log = log
        isDemo = false
        hiddenAccelerators = Self.hiddenAccelerators(in: defaults)
        let wasConnected = defaults.bool(forKey: Self.connectedPreference)
        connectionState = wasConnected ? .connected : .disconnected
        if wasConnected && startPolling {
            beginPolling()
        }
    }

    var runningCount: Int {
        activeRuns.filter { $0.status == .running }.count
    }

    var queuedCount: Int {
        activeRuns.filter { $0.status == .queued }.count
    }

    /// Fixed sample state for screenshots and layout checks; never calls Kaggle.
    /// Selected with `KAGGLE_MENUBAR_DEMO=<scenario>` at launch.
    init(demo scenario: String) {
        cli = KaggleCLI()
        log = .shared
        defaults = .standard
        self.now = Date.init
        isDemo = true
        hiddenAccelerators = Self.hiddenAccelerators(in: .standard)
        let now = Date()
        func run(_ slug: String, _ status: NotebookRunStatus, minutesAgo: Double,
                 on accelerator: Accelerator? = nil) -> NotebookRun {
            NotebookRun(
                ref: "demo/\(slug)",
                title: slug,
                status: status,
                lastRunAt: now.addingTimeInterval(-minutesAgo * 60),
                accelerator: accelerator,
                queueEstimate: status == .queued && accelerator == .gpu && minutesAgo >= 2
                    ? QueueEstimate(p50: 1200, p75: 2100, runs: 21) : nil
            )
        }

        connectionState = .connected
        lastUpdated = now
        switch scenario {
        case "disconnected":
            connectionState = .disconnected
            lastUpdated = nil
        case "checking":
            lastUpdated = nil
            isRefreshing = true
        case "queued":
            activeRuns = [run("llm-finetune-qlora", .queued, minutesAgo: 3, on: .gpu)]
        case "running":
            activeRuns = [run("llm-finetune-qlora", .running, minutesAgo: 47, on: .gpu)]
        case "many":
            activeRuns = [
                run("llm-finetune-qlora", .running, minutesAgo: 134, on: .gpu),
                run("vision-transformer-ablation", .running, minutesAgo: 41, on: .tpu),
                run("tabular-baseline-lightgbm", .running, minutesAgo: 6, on: .cpu),
                run("data-cleaning-pass-2", .queued, minutesAgo: 4, on: .cpu),
                run("eval-sweep-seeds", .queued, minutesAgo: 2, on: .cpu),
                run("submission-ensemble", .queued, minutesAgo: 1, on: .cpu),
                run("audio-features-export", .queued, minutesAgo: 1),
                run("cv-folds-rebuild", .queued, minutesAgo: 0.5, on: .gpu),
            ]
        case "late":
            activeRuns = [
                run("llm-finetune-qlora", .running, minutesAgo: 680, on: .gpu),
                run("eval-sweep-seeds", .queued, minutesAgo: 75, on: .cpu),
            ]
        case "error":
            activeRuns = [run("llm-finetune-qlora", .running, minutesAgo: 47, on: .gpu)]
            errorMessage = "Kaggle CLI timed out. Will retry in two minutes."
        case "idle":
            activeRuns = []
        case "cycle":
            // Hides and brings back the status item every few seconds, to check
            // that it returns to the place the user dragged it to.
            let busy = [
                run("llm-finetune-qlora", .running, minutesAgo: 47, on: .gpu),
                run("eval-sweep-seeds", .queued, minutesAgo: 3, on: .cpu),
            ]
            activeRuns = busy
            pollingTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(8))
                    guard let self else { return }
                    self.activeRuns = self.activeRuns.isEmpty ? busy : []
                }
            }
        default:
            activeRuns = [
                run("llm-finetune-qlora", .running, minutesAgo: 165, on: .gpu),
                run("vision-transformer-ablation", .running, minutesAgo: 47, on: .tpu),
                run("eval-sweep-seeds", .queued, minutesAgo: 3, on: .cpu),
            ]
        }
        notebooksChecked = 24
        queueHistory = .demo
    }

    /// Shows or hides runs on `accelerator` in the menu bar. The panel always
    /// lists every run.
    func setShowsInMenuBar(_ accelerator: Accelerator, _ shows: Bool) {
        if shows {
            hiddenAccelerators.remove(accelerator)
        } else {
            hiddenAccelerators.insert(accelerator)
        }
        guard !isDemo else { return }
        let hidden = hiddenAccelerators.map(\.rawValue).sorted()
        defaults.set(hidden, forKey: Self.hiddenAcceleratorsPreference)
        log.record("menu_bar_filter", ["hidden": hidden])
    }

    private static func hiddenAccelerators(in defaults: UserDefaults) -> Set<Accelerator> {
        Set((defaults.stringArray(forKey: hiddenAcceleratorsPreference) ?? []).compactMap(Accelerator.init(rawValue:)))
    }

    func connect() {
        guard !isDemo else { return }
        guard connectionState != .connecting else { return }
        connectionState = .connecting
        errorMessage = nil

        Task {
            do {
                try await cli.signIn()
                defaults.set(true, forKey: Self.connectedPreference)
                connectionState = .connected
                beginPolling()
            } catch {
                connectionState = .disconnected
                errorMessage = error.localizedDescription
                log.record("sign_in_failed", ["error": error.localizedDescription])
            }
        }
    }

    /// The user asked. A check already in flight may be answering from the hub's
    /// cache, so it is followed by a fresh one.
    func refresh() async {
        guard !isDemo, connectionState == .connected else { return }
        freshRequested = true
        if isRefreshing {
            refreshRequested = true
            return
        }
        nextPollDelay = await performRefresh()
    }

    /// Someone is looking at the panel, so what it shows should be current.
    func panelOpened() async {
        if let lastFreshCheck, now().timeIntervalSince(lastFreshCheck) < Self.panelRefreshAge { return }
        await refresh()
    }

    /// `kaggle-hub track` signals this after an agent registers a submission.
    /// Check now instead of waiting for the next poll; a check already in
    /// flight is followed by one more so it cannot miss the new notebook.
    func refreshSoon() {
        guard !isDemo, connectionState == .connected else { return }
        if isRefreshing {
            refreshRequested = true
            return
        }
        pollingTask?.cancel()
        pollingTask = nil
        beginPolling()
    }

    private func beginPolling() {
        guard pollingTask == nil else { return }
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.pollOnce() else { return }
                try? await Task.sleep(for: delay)
            }
        }
    }

    private func pollOnce() async -> Duration {
        nextPollDelay = await performRefresh()
        return nextPollDelay
    }

    /// Runs one check and returns how long to wait before the next.
    private func performRefresh() async -> Duration {
        guard connectionState == .connected, !isRefreshing else { return Self.pollInterval }
        if let retryAfter, retryAfter > now() {
            return .seconds(max(1, retryAfter.timeIntervalSince(now())))
        }
        retryAfter = nil
        isRefreshing = true
        defer {
            isRefreshing = false
            if refreshRequested {
                refreshRequested = false
                refreshSoon()
            }
        }

        let started = ContinuousClock.now
        let fresh = freshRequested
        freshRequested = false
        if fresh { lastFreshCheck = now() }
        do {
            let snapshot = try await cli.activitySnapshot(fresh: fresh)
            queueHistory = snapshot.queue
            activeRuns = snapshot.activeRuns
            notebooksChecked = snapshot.notebooksChecked
            unavailableCount = snapshot.unavailableCount
            lastUpdated = now()
            errorMessage = nil
            logSnapshot(snapshot, duration: ContinuousClock.now - started, recovering: failureStreak)
            failureStreak = 0
            return Self.pollInterval
        } catch is CancellationError {
            return Self.pollInterval
        } catch {
            return recordFailure(error, duration: ContinuousClock.now - started)
        }
    }

    private func recordFailure(_ error: Error, duration: Duration) -> Duration {
        failureStreak += 1
        let cliError = error as? KaggleCLIError
        let message = error.localizedDescription
        let shown = cliError?.showsImmediately == true || failureStreak >= Self.failuresBeforeShowing
        lastFailure = FailureRecord(message: message, failure: cliError?.failure, date: now(), streak: failureStreak)
        // Until then the last good snapshot stands and the check repeats soon.
        if shown { errorMessage = message }

        var delay = failureStreak <= Self.retryDelays.count ? Self.retryDelays[failureStreak - 1] : Self.pollInterval
        if case let .rateLimited(wait) = cliError {
            retryAfter = now().addingTimeInterval(wait)
            delay = .seconds(wait)
        }
        log.record("check_failed", [
            "error": message,
            "kind": cliError?.failure?.kind.rawValue ?? (cliError.map { "\($0)" } ?? String(describing: type(of: error))),
            "streak": failureStreak,
            "shown": shown,
            "seconds": duration.seconds,
            "retry_in": delay.seconds,
        ])
        logger.error("Notebook check failed (\(self.failureStreak, privacy: .public) in a row): \(message, privacy: .public)")
        return delay
    }

    /// A line per change rather than per poll, plus one every half hour, so
    /// the log reaches back days instead of hours.
    private func logSnapshot(_ snapshot: ActivitySnapshot, duration: Duration, recovering streak: Int) {
        let runs = snapshot.activeRuns.map { "\($0.status.rawValue) \($0.ref)" }
        let signature = ([snapshot.source.rawValue, "\(snapshot.unavailableCount)"] + runs).joined(separator: "|")
        let date = now()
        if streak == 0, let last = loggedSnapshot, last.signature == signature,
           date.timeIntervalSince(last.date) < 30 * 60 {
            return
        }
        loggedSnapshot = (signature, date)
        var fields: [String: any Sendable] = [
            "source": snapshot.source.rawValue,
            "checked": snapshot.notebooksChecked,
            "unavailable": snapshot.unavailableCount,
            "runs": Array(runs.prefix(12)),
            "seconds": duration.seconds,
        ]
        if streak > 0 { fields["recovered_after"] = streak }
        log.record("snapshot", fields)
        logger.info("Snapshot checked=\(snapshot.notebooksChecked, privacy: .public), running=\(self.runningCount, privacy: .public), queued=\(self.queuedCount, privacy: .public)")
    }

    deinit {
        pollingTask?.cancel()
    }
}

extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
