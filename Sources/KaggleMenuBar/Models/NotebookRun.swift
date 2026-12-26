import Foundation

struct NotebookRun: Identifiable, Hashable, Sendable {
    let ref: String
    let title: String
    let status: NotebookRunStatus
    /// Kaggle's `lastRunTime` for the notebook, when the CLI reports one.
    var lastRunAt: Date? = nil
    var project: String? = nil
    /// Only kaggle-hub reports it; Kaggle's notebook list does not.
    var accelerator: Accelerator? = nil
    /// How much longer it may stay queued, when kaggle-hub has enough history.
    var queueEstimate: QueueEstimate? = nil

    var id: String { ref }

    var kaggleURL: URL? {
        let parts = ref.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        return URL(string: "https://www.kaggle.com/code/\(parts[0])/\(parts[1])")
    }
}

enum NotebookRunStatus: String, CaseIterable, Hashable, Sendable, Decodable {
    case queued = "QUEUED"
    case running = "RUNNING"

    var label: String {
        switch self {
        case .queued: "Queued"
        case .running: "Running"
        }
    }
}

/// The hardware a run's session uses.
enum Accelerator: String, CaseIterable, Hashable, Sendable {
    case cpu = "CPU"
    case gpu = "GPU"
    case tpu = "TPU"

    /// Reads kaggle-hub's `CPU`, `GPU` or `TPU`, or a Kaggle machine shape
    /// such as `NvidiaTeslaT4` or `TpuV6E8`. Anything else is unknown.
    init?(kaggleName: String?) {
        guard let name = kaggleName?.trimmingCharacters(in: .whitespaces).lowercased(), !name.isEmpty else {
            return nil
        }
        if name == "cpu" {
            self = .cpu
        } else if name.hasPrefix("tpu") {
            self = .tpu
        } else if name == "gpu" || name.hasPrefix("nvidia") {
            self = .gpu
        } else {
            return nil
        }
    }

    var label: String { rawValue }
}

struct ActivitySnapshot: Sendable {
    enum Source: String, Sendable {
        case hub, direct
    }

    let activeRuns: [NotebookRun]
    let notebooksChecked: Int
    var unavailableCount: Int = 0
    var source: Source = .direct
    /// Only kaggle-hub keeps it.
    var queue: QueueHistory? = nil
}

/// Time since a run's `lastRunAt`, in whole minutes.
enum ElapsedTime {
    /// Menu bar form: "now", "47m", "2h05", "11h". Minutes after an hour
    /// always take two digits, like a clock.
    static func compact(since start: Date, now: Date) -> String {
        let minutes = wholeMinutes(since: start, now: now)
        if minutes < 1 { return "now" }
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        let remainder = minutes % 60
        if remainder == 0 { return "\(hours)h" }
        return "\(hours)h" + (remainder < 10 ? "0\(remainder)" : "\(remainder)")
    }

    /// Panel form: "just now", "47m", "2h 14m".
    static func label(since start: Date, now: Date) -> String {
        let minutes = wholeMinutes(since: start, now: now)
        if minutes < 1 { return "just now" }
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        let remainder = minutes % 60
        return remainder == 0 ? "\(hours)h" : "\(hours)h \(remainder)m"
    }

    private static func wholeMinutes(since start: Date, now: Date) -> Int {
        max(0, Int(now.timeIntervalSince(start) / 60))
    }
}

enum KaggleTimestamp {
    /// Parses the CLI's `lastRunTime`, e.g. `2026-10-18T19:34:50.560000`.
    /// Kaggle reports UTC without a zone suffix.
    static func date(from raw: String?) -> Date? {
        guard var raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        if raw.hasSuffix("Z") { raw.removeLast() }

        let parts = raw.split(separator: ".", maxSplits: 1)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        guard let base = formatter.date(from: String(parts[0])) else { return nil }

        if parts.count == 2, let fraction = Double("0." + parts[1].prefix(6)) {
            return base.addingTimeInterval(fraction)
        }
        return base
    }
}
