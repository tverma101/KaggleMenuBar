import SwiftUI

/// How long a session took to get, by day and time, and whether it is busy now.
/// Each day is one strip from midnight to midnight that turns from green to red
/// as waits grow, ending in that day's average.
struct QueueSection: View {
    let history: QueueHistory
    let now: Date

    @AppStorage("queueAccelerator") private var chosen = Accelerator.gpu.rawValue
    @State private var hovered: Spot?

    /// What the pointer is on: a block of a strip, or a day's average.
    enum Spot: Hashable {
        case week(Int), hour(Int), day(Int)
    }

    /// `hovered` is for tests, which cannot move the pointer.
    init(history: QueueHistory, now: Date = Date(), hovered: Spot? = nil) {
        self.history = history
        self.now = now
        _hovered = State(initialValue: hovered)
    }

    private static let rowHeight: CGFloat = 15
    private static let labelWidth: CGFloat = 26
    private static let averageWidth: CGFloat = 34
    /// Two lines of the caption.
    private static let captionHeight: CGFloat = 28

    private var accelerator: Accelerator? {
        history.available.first { $0.rawValue == chosen } ?? history.available.first
    }

    private func blocks(_ summary: QueueHistory.Summary, _ grouping: QueueGrouping) -> [QueueBlock] {
        QueueBlock.blocks(summary, by: grouping, blockHours: history.blockHours)
    }

    var body: some View {
        if let accelerator, let summary = history.summary(for: accelerator), (1...24).contains(history.blockHours) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    acceleratorMenu(accelerator)
                    Spacer(minLength: 6)
                    demand(summary.demand, usual: usual(summary))
                }
                strips(summary)
                // Fixed, because the panel follows its content's height: a
                // caption that grew would resize it as the pointer moves.
                Text(caption(summary, accelerator))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: Self.captionHeight, alignment: .top)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    /// This block of the week, or of any day while the week has too few dates.
    private func usual(_ summary: QueueHistory.Summary) -> QueueBlock? {
        [QueueGrouping.week, .hour].lazy.compactMap { grouping in
            let current = QueueBlock.currentID(grouping, blockHours: history.blockHours, at: now)
            return blocks(summary, grouping).first { $0.id == current && $0.isReliable }
        }.first
    }

    private func caption(_ summary: QueueHistory.Summary, _ accelerator: Accelerator) -> String {
        guard let hovered else {
            return QueueText.pattern(blocks(summary, summary.byWeek == nil ? .hour : .week), accelerator)
        }
        let (grouping, id): (QueueGrouping, Int) = switch hovered {
        case .week(let id): (.week, id)
        case .hour(let id): (.hour, id)
        case .day(let id): (.weekday, id)
        }
        guard let block = blocks(summary, grouping).first(where: { $0.id == id }) else {
            return "\(QueueBlock.name(grouping, id, blockHours: history.blockHours)): no \(accelerator.label) runs yet."
        }
        return QueueText.detail(block, accelerator)
    }

    private func strips(_ summary: QueueHistory.Summary) -> some View {
        let week = Dictionary(blocks(summary, .week).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let hours = Dictionary(blocks(summary, .hour).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let days = Dictionary(blocks(summary, .weekday).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let today = QueueBlock.currentID(.weekday, blockHours: history.blockHours, at: now)
        return VStack(spacing: 4) {
            row(label: Text(""), end: Text("avg").foregroundStyle(.secondary)
                .help("Average wait until a session was granted, over \(history.days) days. Each date counts once, by its longest wait.")) { axis }
                .accessibilityHidden(true)
            // Older hubs do not send the week.
            if summary.byWeek != nil {
                ForEach(0..<7, id: \.self) { day in
                    row(label: Text(QueueBlock.shortWeekday(day))
                            .fontWeight(day == today ? .bold : .regular)
                            .foregroundStyle(day == today ? .primary : .secondary),
                        end: average(days[day], .day(day))) {
                        strip(isToday: day == today, { week[QueueBlock.weekID(day, $0)] },
                              spot: { .week(QueueBlock.weekID(day, $0)) })
                    }
                }
            }
            row(label: Text("All").foregroundStyle(.secondary), end: Color.clear.frame(height: 1)) {
                strip(isToday: false, { hours[$0] }, spot: { .hour($0) })
            }
            .padding(.top, 4)
        }
        .font(.system(size: 10))
    }

    private func row(label: some View, end: some View, @ViewBuilder strip: () -> some View) -> some View {
        HStack(spacing: 6) {
            label.frame(width: Self.labelWidth, alignment: .leading)
            strip().frame(maxWidth: .infinity)
            end.frame(width: Self.averageWidth)
        }
    }

    private var axis: some View {
        HStack(spacing: 0) {
            ForEach([0, 6, 12, 18], id: \.self) { hour in
                Text(QueueBlock.shortHour(hour)).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .foregroundStyle(.secondary)
    }

    /// Midnight to midnight, one solid color per block and gray without runs.
    private func strip(isToday: Bool, _ block: @escaping (Int) -> QueueBlock?, spot: @escaping (Int) -> Spot) -> some View {
        let starts = Array(stride(from: 0, to: 24, by: history.blockHours))
        return HStack(spacing: 1) {
            ForEach(starts, id: \.self) { hour in
                Rectangle().fill(block(hour).map { Color(nsColor: KaggleStyle.heat($0.average)) } ?? Color.primary.opacity(0.07))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay {
            GeometryReader { area in
                HStack(spacing: 0) {
                    ForEach(starts, id: \.self) { hour in
                        RoundedRectangle(cornerRadius: 4)
                            .strokeBorder(Color.primary.opacity(hovered == spot(hour) ? 0.9 : 0), lineWidth: 1.5)
                            .contentShape(Rectangle())
                            .onHover { point(spot(hour), $0) }
                            .accessibilityElement(children: .ignore)
                            .accessibilityHidden(block(hour) == nil)
                            .accessibilityLabel(describe(block(hour)))
                    }
                }
                if isToday {
                    Capsule().fill(Color.primary)
                        .frame(width: 2, height: area.size.height + 4)
                        .position(x: area.size.width * QueueBlock.dayShare(now), y: area.size.height / 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .frame(height: Self.rowHeight)
    }

    /// A day's average on its color, so heavier days stand out at a glance.
    private func average(_ block: QueueBlock?, _ spot: Spot) -> some View {
        Text(block.map { QueueText.short($0.average) } ?? "–")
            .font(.system(size: 10, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(block.map { Color(nsColor: KaggleStyle.onHeat($0.average)) } ?? .secondary)
            .frame(width: Self.averageWidth, height: Self.rowHeight)
            .background(block.map { Color(nsColor: KaggleStyle.heat($0.average)) } ?? .clear, in: RoundedRectangle(cornerRadius: 4))
            .overlay {
                RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(hovered == spot ? 0.9 : 0), lineWidth: 1.5)
            }
            .onHover { point(spot, $0) }
            .accessibilityLabel(describe(block))
            .accessibilityHidden(block == nil)
    }

    private func point(_ spot: Spot, _ inside: Bool) {
        if inside { hovered = spot } else if hovered == spot { hovered = nil }
    }

    private func describe(_ block: QueueBlock?) -> String {
        guard let block, let accelerator else { return "" }
        return QueueText.detail(block, accelerator)
    }

    private func demand(_ demand: QueueHistory.Demand, usual: QueueBlock?) -> some View {
        HStack(spacing: 4) {
            if let symbol = Self.symbol(demand.level) {
                Image(systemName: symbol).imageScale(.small)
            }
            Text(QueueText.demand(demand, usual: usual)).monospacedDigit().lineLimit(1)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(demand.level == "high" ? Color(nsColor: KaggleStyle.warningText) : .secondary)
        .help(QueueText.demandHelp(demand))
        .accessibilityElement(children: .combine)
    }

    private static func symbol(_ level: String?) -> String? {
        switch level {
        case "low": "checkmark.circle"
        case "some": "clock"
        case "high": "hourglass"
        default: nil
        }
    }

    @ViewBuilder
    private func acceleratorMenu(_ selected: Accelerator) -> some View {
        if history.available.count > 1 {
            Menu {
                Picker("Hardware", selection: $chosen) {
                    ForEach(history.available, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
                }
                .pickerStyle(.inline)
            } label: {
                Text("\(selected.label) queue").font(.system(size: 12, weight: .semibold))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Choose the hardware")
        } else {
            Text("\(selected.label) queue").font(.system(size: 12, weight: .semibold))
        }
    }
}
