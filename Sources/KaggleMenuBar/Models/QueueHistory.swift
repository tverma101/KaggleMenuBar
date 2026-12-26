import Foundation

/// How much longer a queued run may wait, in seconds, from past runs that
/// waited longer than it has.
struct QueueEstimate: Decodable, Hashable, Sendable {
    let p50: Double
    let p75: Double
    let runs: Int
}

/// How long past runs waited for a session, from kaggle-hub's `queue` object.
/// Waits are in seconds; hours and weekdays are local. Only waits that ended
/// with a session count, in every block of hours they ran through.
struct QueueHistory: Decodable, Equatable, Sendable {
    struct Summary: Decodable, Equatable, Sendable {
        let runs: Int
        let delayedRuns: Int
        let p50: Double?
        let p75: Double?
        let p90: Double?
        let byHour: [Block]
        let byWeekday: [Block]
        /// Only blocks with runs. Older hubs leave it out.
        var byWeek: [Block]? = nil
        let demand: Demand
    }

    struct Block: Decodable, Equatable, Sendable {
        /// 0 is Monday. Only in `byWeekday` and `byWeek`.
        var weekday: Int? = nil
        /// Only in `byHour` and `byWeek`.
        var hour: Int? = nil
        let runs: Int
        let p75: Double?
        /// Dates with runs, and those with a wait of 10 minutes or more. Older
        /// hubs leave out these four.
        var days: Int? = nil
        var busyDays: Int? = nil
        /// The typical longest wait of a busy date.
        var busyWait: Double? = nil
        /// The mean over all dates of each one's longest wait.
        var avgWait: Double? = nil
    }

    struct Demand: Decodable, Equatable, Sendable {
        /// `low`, `some` or `high`; nil without a run in the last few hours.
        let level: String?
        /// The wait `level` comes from.
        let longestWait: Double?
        let recentRuns: Int
        /// Whether that run is still waiting. Older hubs leave out these three.
        var waiting: Bool? = nil
        /// Whether it was cancelled instead of getting a session.
        var cancelled: Bool? = nil
        /// Seconds since that wait ended.
        var age: Double? = nil
    }

    let days: Int
    let blockHours: Int
    /// Keyed by `CPU`, `GPU` and `TPU`.
    let accelerators: [String: Summary]

    func summary(for accelerator: Accelerator) -> Summary? { accelerators[accelerator.rawValue] }

    /// Hardware with history, GPU first: it is the one that queues.
    var available: [Accelerator] {
        [.gpu, .tpu, .cpu].filter { summary(for: $0) != nil }
    }
}

enum QueueGrouping {
    case week, hour, weekday
}

/// One block of the queue chart: an hour block of one weekday or of any day,
/// or a whole weekday.
struct QueueBlock: Equatable, Identifiable {
    /// One date says little about the usual queue.
    static let enoughDays = 2
    /// The hub's threshold for a busy wait, in seconds.
    static let busyWait: Double = 600

    let id: Int
    /// In sentences: "9 AM–12 PM", "Mondays".
    let name: String
    let days: Int
    let busyDays: Int
    /// How long a session usually took to get, over all dates.
    let average: Double
    /// The same on busy dates only.
    let busy: Double?

    var isReliable: Bool { days >= Self.enoughDays }

    private init?(id: Int, name: String, block: QueueHistory.Block) {
        // Older hubs send only the 75th percentile and the number of runs.
        guard block.runs > 0, let average = block.avgWait ?? block.p75 else { return nil }
        self.id = id
        self.name = name
        self.average = average
        days = block.days ?? block.runs
        busyDays = block.busyDays ?? (average >= Self.busyWait ? days : 0)
        busy = block.busyWait
    }

    /// Only blocks with runs.
    static func blocks(_ summary: QueueHistory.Summary, by grouping: QueueGrouping, blockHours: Int) -> [QueueBlock] {
        switch grouping {
        case .week:
            (summary.byWeek ?? []).compactMap { block in
                guard let weekday = block.weekday, (0..<7).contains(weekday),
                      let hour = block.hour, (0..<24).contains(hour) else { return nil }
                return QueueBlock(id: weekID(weekday, hour), name: weekName(weekday, hour, blockHours: blockHours), block: block)
            }
        case .hour:
            summary.byHour.compactMap { block in
                guard let start = block.hour, (0..<24).contains(start) else { return nil }
                return QueueBlock(id: start, name: "\(hour(start))–\(hour(start + blockHours))", block: block)
            }
        case .weekday:
            summary.byWeekday.compactMap { day in
                guard let weekday = day.weekday, (0..<7).contains(weekday) else { return nil }
                return QueueBlock(id: weekday, name: weekdays[weekday] + "s", block: day)
            }
        }
    }

    /// The block covering `date`.
    static func currentID(_ grouping: QueueGrouping, blockHours: Int, at date: Date, calendar: Calendar = .current) -> Int {
        switch grouping {
        case .week: weekID(currentID(.weekday, blockHours: blockHours, at: date, calendar: calendar),
                           currentID(.hour, blockHours: blockHours, at: date, calendar: calendar))
        case .hour: calendar.component(.hour, from: date) / max(1, blockHours) * max(1, blockHours)
        case .weekday: (calendar.component(.weekday, from: date) + 5) % 7
        }
    }

    static func weekID(_ weekday: Int, _ hour: Int) -> Int { weekday * 24 + hour }

    /// "Mondays 9 AM–12 PM".
    static func weekName(_ weekday: Int, _ hour: Int, blockHours: Int) -> String {
        "\(weekdays[weekday])s \(self.hour(hour))–\(self.hour(hour + blockHours))"
    }

    static func name(_ grouping: QueueGrouping, _ id: Int, blockHours: Int) -> String {
        switch grouping {
        case .week: weekName(id / 24, id % 24, blockHours: blockHours)
        case .hour: "\(hour(id))–\(hour(id + blockHours))"
        case .weekday: weekdays[id] + "s"
        }
    }

    static func shortWeekday(_ weekday: Int) -> String { String(weekdays[weekday].prefix(3)) }

    private static let weekdays = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

    private static func hour(_ hour: Int) -> String {
        "\((hour + 11) % 12 + 1) \(hour % 24 < 12 ? "AM" : "PM")"
    }

    static func shortHour(_ hour: Int) -> String {
        "\((hour + 11) % 12 + 1)\(hour % 24 < 12 ? "a" : "p")"
    }

    /// The part of the day gone at `date`, 0 to 1.
    static func dayShare(_ date: Date, calendar: Calendar = .current) -> Double {
        let time = calendar.dateComponents([.hour, .minute], from: date)
        return (Double(time.hour ?? 0) + Double(time.minute ?? 0) / 60) / 24
    }
}

enum QueueText {
    /// "under 1m", "36m", "2h 5m".
    static func wait(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded())
        if seconds < 60 { return "under 1m" }
        if minutes < 60 { return "\(minutes)m" }
        return minutes % 60 == 0 ? "\(minutes / 60)h" : "\(minutes / 60)h \(minutes % 60)m"
    }

    /// For the end of a row: "<1m", "36m", "2.6h".
    static func short(_ seconds: Double) -> String {
        if seconds < 60 { return "<1m" }
        if seconds < 3570 { return "\(max(1, Int((seconds / 60).rounded())))m" }
        let hours = (seconds / 360).rounded() / 10
        return hours >= 10 || hours == hours.rounded() ? "\(Int(hours.rounded()))h" : "\(hours)h"
    }

    static func estimateHelp(_ estimate: QueueEstimate) -> String {
        "Of \(estimate.runs) past runs that waited this long, half started within \(wait(estimate.p50)) more "
            + "and 3 in 4 within \(wait(estimate.p75))."
    }

    /// What the latest run says about the queue, with its age once that is too
    /// old to mean now. Without one, `usual` is what this time is usually like.
    static func demand(_ demand: QueueHistory.Demand, usual: QueueBlock? = nil) -> String {
        if demand.waiting == true, let longest = demand.longestWait {
            return demand.level == "high" ? "Busy now · \(wait(longest)) so far" : "\(wait(longest)) wait so far"
        }
        let age = demand.age ?? 0
        let when = age < 600 ? "now" : "\(wait(age)) ago"
        switch demand.level {
        case "low": return "Quiet \(when)"
        case "some": return "Short wait \(when)"
        case "high": return "Busy \(when)"
        default:
            guard let usual, usual.isReliable else { return "No recent runs" }
            if usual.busyDays == 0 { return "Usually quiet now" }
            return usual.busyDays * 2 > usual.days ? "Usually busy now" : "Sometimes busy now"
        }
    }

    static func demandHelp(_ demand: QueueHistory.Demand) -> String {
        guard demand.level != nil, let longest = demand.longestWait else {
            return "None of your runs started or waited in the last 3 hours."
        }
        if demand.waiting == true { return "One of your runs has been queued for \(wait(longest))." }
        guard let age = demand.age else { return "Longest wait among your runs in the last 3 hours: \(wait(longest))." }
        if demand.cancelled == true {
            return "Your last run was cancelled after \(wait(longest)) in the queue, \(wait(age)) ago."
        }
        return "The last of your runs to leave the queue waited \(wait(longest)), \(wait(age)) ago."
    }

    /// "Wednesdays 6 AM–9 AM: GPU after 1h 15m on average. Slow 1 of 3 days, about 3h 46m."
    static func detail(_ block: QueueBlock, _ accelerator: Accelerator) -> String {
        let after = "\(block.name): \(accelerator.label) "
            + (block.average < 60 ? "within a minute" : "after \(wait(block.average))")
        let days = "\(block.days) day\(block.days == 1 ? "" : "s")"
        if block.busyDays > 0, block.busyDays < block.days, let busy = block.busy {
            return "\(after) on average. Slow \(block.busyDays) of \(days), about \(wait(busy))."
        }
        return block.days == 1 ? "\(after), on the one day seen." : "\(after) on average, over \(days)."
    }

    /// The time with the longest average, among those seen on more than one date.
    static func pattern(_ blocks: [QueueBlock], _ accelerator: Accelerator) -> String {
        guard let heaviest = blocks.filter(\.isReliable).max(by: { $0.average < $1.average }) else {
            return "Not enough runs yet to show a pattern."
        }
        guard heaviest.average >= 120 else { return "\(accelerator.label) runs usually start within 2 minutes." }
        return "Heaviest \(heaviest.name): \(accelerator.label) after \(wait(heaviest.average)) on average."
    }
}

extension QueueHistory {
    /// Sample history for `KAGGLE_MENUBAR_DEMO`.
    static let demo: QueueHistory = {
        // Weekday, hour, runs, dates, busy dates, minutes waited on a busy date.
        let week: [Block] = [(0, 0, 8, 1, 0, 0), (0, 9, 2, 2, 2, 11), (0, 12, 8, 3, 1, 52), (0, 21, 2, 1, 0, 0),
                             (1, 9, 4, 2, 1, 39), (1, 12, 3, 2, 1, 36), (1, 18, 9, 4, 0, 0), (1, 21, 10, 2, 0, 0),
                             (2, 6, 3, 3, 1, 226), (2, 9, 3, 3, 3, 125), (2, 12, 12, 4, 1, 23), (2, 21, 4, 2, 0, 0),
                             (3, 6, 8, 3, 1, 17), (3, 12, 2, 2, 1, 46), (3, 15, 6, 2, 1, 39), (3, 18, 1, 1, 0, 0),
                             (4, 0, 2, 1, 0, 0), (4, 12, 4, 1, 0, 0), (4, 15, 19, 4, 0, 0), (4, 18, 4, 2, 0, 0),
                             (5, 12, 2, 2, 1, 92), (5, 15, 12, 3, 3, 45), (6, 9, 1, 1, 1, 25), (6, 15, 5, 3, 0, 0)]
            .map { block($0.2, $0.3, $0.4, $0.5, weekday: $0.0, hour: $0.1) }
        func block(_ runs: Int, _ days: Int, _ busy: Int, _ minutes: Double, weekday: Int? = nil, hour: Int? = nil) -> Block {
            Block(weekday: weekday, hour: hour, runs: runs, p75: busy > 0 ? minutes * 60 : 4,
                  days: days, busyDays: busy, busyWait: busy > 0 ? minutes * 60 : nil,
                  avgWait: max(4, minutes * 60 * Double(busy) / Double(days)))
        }
        func summary(_ hours: [(Int, Double)], _ days: [(Int, Double)], _ demand: Demand, week: [Block]) -> Summary {
            Summary(runs: 156, delayedRuns: 30, p50: 3, p75: 5, p90: 1151,
                    byHour: hours.enumerated().map { block(20, $0 == 1 ? 1 : 12, $1.0, $1.1, hour: $0 * 3) },
                    byWeekday: days.enumerated().map { block(20, 6, $1.0, $1.1, weekday: $0) },
                    byWeek: week, demand: demand)
        }
        let quiet = [(Int, Double)](repeating: (0, 0), count: 8)
        return QueueHistory(days: 90, blockHours: 3, accelerators: [
            "GPU": summary([(0, 0), (0, 0), (2, 17), (7, 39), (6, 36), (4, 39), (0, 0), (0, 0)],
                           [(2, 11), (1, 39), (3, 156), (2, 17), (0, 0), (4, 48), (1, 25)],
                           Demand(level: "high", longestWait: 1440, recentRuns: 3, waiting: true, age: 0), week: week),
            "CPU": summary(quiet, Array(quiet.prefix(7)),
                           Demand(level: "low", longestWait: 4, recentRuns: 2, waiting: false, age: 1860),
                           week: week.map { block($0.runs, $0.days ?? 1, 0, 0, weekday: $0.weekday, hour: $0.hour) }),
        ])
    }()
}
