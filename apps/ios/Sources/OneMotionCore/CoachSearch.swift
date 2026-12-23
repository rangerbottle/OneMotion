import Foundation

/// The model may select a query and discuss its result. Calendar membership,
/// denominators and ranking always come from the recorded attempts.
struct CoachSearch {
    enum Topic: String, CaseIterable, Sendable {
        case best, summary, misses, streak, trend, pace, advice, volume, help
    }
    enum Period: String, CaseIterable, Sendable {
        case current, previous, today, week, lastWeek, month, history
    }
    struct Request: Sendable {
        var topic: Topic
        var period: Period
        var drillID: String?
        var chinese: Bool
        var points: Int?
    }
    struct Answer: Sendable {
        let text: String
        var canExplain = true
    }
    static func request(_ text: String, previous: Request? = nil, points defaultRange: Int? = nil, title: (String) -> String = { $0 }) -> Request {
        let query = text.lowercased()
        let zh = query.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) }
        func has(_ values: String...) -> Bool { values.contains { query.contains($0) } }
        let drill = Drill.catalog.first { query.contains($0.title.lowercased()) || query.contains(title($0.title).lowercased()) || query.contains($0.id) }
        var period: Period?
        if has("last week", "previous week", "上周", "上星期") { period = .lastWeek }
        else if has("this week", "weekly", "本周", "这周", "这星期") { period = .week }
        else if has("today", "今天") { period = .today }
        else if has("month", "本月", "这个月") { period = .month }
        else if has("all time", "all-time", "history", "历史", "所有训练") { period = .history }
        else if has("previous", "last workout", "last drill", "上次", "上一场") { period = .previous }
        else if has("this session", "this workout", "this drill", "本次", "这次", "这场") { period = .current }

        let points: Int?
        if has("all shots", "all ranges", "全部", "所有出手") { points = nil }
        else if has("3pt", "3-point", "three-point", "threes", "三分", "3分") { points = 3 }
        else if has("2pt", "2-point", "two-point", "twos", "两分", "二分", "2分") { points = 2 }
        else { points = previous == nil ? defaultRange : previous?.points }
        let topic: Topic
        if has("streak", "in a row", "连中", "连续投进") { topic = .streak }
        else if has("trend", "window", "hottest", "hot streak", "cold", "slow down", "趋势", "走势", "手感", "低谷", "滑窗") { topic = .trend }
        else if has("50 shots", "50 attempts", "50球", "50 球", "100", "pace", "speed", "百球", "配速", "用时") { topic = .pace }
        else if has("best", "highest", "最准", "最佳", "最好") { topic = .best }
        else if has("most", "volume", "最多") { topic = .volume }
        else if has("advice", "why", "form", "work on", "improve", "next", "curry", "建议", "训练计划", "改进", "怎么", "为什么", "库里", "动作") { topic = .advice }
        else if has("miss", "打铁", "没进", "投失") { topic = .misses }
        else if has("accuracy", "percentage", "how many", "summary", "shots", "fg%", "命中", "多少", "总结") { topic = .summary }
        else if period != nil || drill != nil || previous?.points != points || has("all shots", "全部") { topic = previous?.topic ?? .summary }
        else { topic = .help }
        let ranking = topic == .best || topic == .volume
        let range = period ?? (ranking ? .week : previous?.period ?? (drill == nil ? .current : .history))
        let named = drill?.id ?? (ranking || range == .current ? nil : previous?.drillID)
        return Request(topic: topic, period: range, drillID: named, chinese: zh, points: points)
    }

    static func answer(_ query: Request, current: Workout?, history: [Workout],
                       calendar: Calendar = .current, now: Date = .now, title: (String) -> String = { $0 }) -> Answer {
        let zh = query.chinese
        func say(_ en: String, _ cn: String) -> String { zh ? cn : en }
        let help = Answer(text: say("Ask about a drill by name, weekly FG%, misses, streaks, pace, trends or form.",
                                     "可按训练名称搜索，或问本周最佳、投失、连中、百球用时、趋势和动作建议。"), canExplain: false)
        if query.topic == .help { return help }
        var records = history.filter { $0.id != current?.id }
        if let current { records.append(current) }
        records = records.filter { $0.date <= now && !$0.attempts.isEmpty }.sorted { $0.date > $1.date }
        if let id = query.drillID { records.removeAll { $0.drillID != id } }
        var label: String
        switch query.period {
        case .current:
            records = current.map { $0.attempts.isEmpty ? [] : [$0] } ?? Array(records.prefix(1))
            label = say("This drill", "本次训练")
        case .previous:
            let before = current?.date ?? now
            records = Array(records.filter { $0.date < before }.prefix(1))
            label = say("Previous drill", "上次训练")
        case .today, .week, .lastWeek, .month:
            let component: Calendar.Component = query.period == .today ? .day : query.period == .month ? .month : .weekOfYear
            let day = query.period == .lastWeek ? calendar.date(byAdding: .weekOfYear, value: -1, to: now) ?? now : now
            guard let interval = calendar.dateInterval(of: component, for: day) else { return help }
            records.removeAll { $0.date < interval.start || $0.date >= interval.end }
            switch query.period {
            case .today: label = say("Today", "今天")
            case .week: label = say("This week", "本周")
            case .lastWeek: label = say("Last week", "上周")
            default: label = say("This month", "本月")
            }
        case .history: label = say("All time", "所有记录")
        }
        if let points = query.points {
            label += points == 0 ? say(" · Unplaced", " · 待定位") : say(" · \(points)PT", " · \(points)分")
        }
        let slices = records.map { ReviewSlice($0, points: query.points) }.filter { !$0.indices.isEmpty }
        records = slices.map(\.workout)
        func span(_ session: Workout, _ range: Range<Int>) -> String {
            guard let view = slices.first(where: { $0.workout.id == session.id }) else { return "—" }
            return "#\(view.number(range.lowerBound))–\(view.number(range.upperBound - 1))"
        }
        guard let first = records.first else {
            return Answer(text: label + say(" · No matching shots.", " · 没有匹配的出手。"), canExplain: false)
        }
        func line(_ totals: ShotTotals) -> String {
            let pct = totals.percentage.map { "\($0)%" } ?? "—"
            return "\(totals.makes)/\(totals.makes + totals.misses) · \(pct) · \(totals.review) " + say("unresolved", "待确认")
        }
        let all = ShotTotals(records.flatMap(\.attempts))
        let heading = label + " · " + (query.drillID != nil || records.count == 1 ? title(first.title) : say("\(records.count) sessions", "\(records.count) 场"))
        let prefix = heading + "\n" + line(all)
        switch query.topic {
        case .best, .volume:
            let byDrill = Dictionary(grouping: records, by: \.drillID)
            var ranked = [(name: String, totals: ShotTotals)]()
            for group in byDrill.values {
                let t = ShotTotals(group.flatMap(\.attempts))
                if t.percentage != nil || query.topic == .volume { ranked.append((group[0].title, t)) }
            }
            ranked.sort { a, b in
                let x = a.totals, y = b.totals
                if query.topic == .volume, x.count != y.count { return x.count > y.count }
                let diff = x.makes * (y.makes+y.misses) - y.makes * (x.makes+x.misses)
                if diff != 0 { return diff > 0 }
                if x.makes+x.misses != y.makes+y.misses { return x.makes+x.misses > y.makes+y.misses }
                return a.name < b.name
            }
            guard let winner = ranked.first else {
                return Answer(text: label + say(" · No confirmed outcomes.", " · 暂无已判定结果。"), canExplain: false)
            }
            let reason = query.topic == .best ? say("Highest FG%", "命中率最高") : say("Most attempts", "出手最多")
            let note = ranked.count == 1 ? say("Only one qualifying drill.", "仅一个项目有记录。") :
                say("\(ranked.count) drills compared.", "共比较 \(ranked.count) 个项目。")
            return Answer(text: "\(label) · \(reason)\n\(title(winner.name)) · \(line(winner.totals))\n\(winner.totals.count) " + say("attempts", "次出手") + " · " + note)
        case .streak:
            let record = records.max { $0.totals.longest < $1.totals.longest } ?? first
            let runs = DrillInsights(record).bestRuns
            guard let best = runs.first else { return Answer(text: label + say(" · No confirmed makes.", " · 无已确认命中。"), canExplain: false) }
            let time = record.date.formatted(.dateTime.year().month().day().hour().minute().locale(Locale(identifier: zh ? "zh-Hans" : "en")))
            let matches = runs.prefix(3).map { span(record, $0) }.joined(separator: " / ")
            let count = runs.count > 1 ? say(" (\(runs.count) runs)", "（共 \(runs.count) 段）") : ""
            return Answer(text: "\(label) · \(title(record.title)) · \(time)\n" + say("\(best.count) in a row", "\(best.count) 连中") + count + " · " + matches)
        case .trend:
            let insights = DrillInsights(first)
            guard let a = insights.strongest, let b = insights.weakest, insights.windows.count > 1, a.made != b.made else {
                return Answer(text: prefix + say("\nNo distinct high and low windows with all calls settled.", "\n没有可区分且已全部判定的高低窗口。"), canExplain: false)
            }
            return Answer(text: label + " · " + title(first.title) + say(" · Latest session", " · 最近一场") +
                "\n\(span(first,a.range)) · \(a.label)   /   \(span(first,b.range)) · \(b.label)")
        case .pace:
            let seconds = slices.map(\.elapsed).reduce(0,+)
            let units = slices.map(\.units).reduce(0,+)
            let missing = query.points == nil && slices.contains { $0.elapsed <= 0 }
            func estimate(_ shots: Int, _ count: Int) -> String {
                guard !missing, count > 0, seconds > 0 else { return "—" }
                let t = Int((seconds/Double(count)*Double(shots)).rounded())
                return String(format: "%02d:%02d", t/60, t%60)
            }
            let fifty = say("Est. 50 attempts", "等效 50 球") + " · " + estimate(50,units)
            let hundred = say("Est. 100 attempts", "等效 100 球") + " · " + estimate(100,units)
            let detail = query.points == nil ?
                say("100 makes", "百次命中") + " · " + estimate(100,all.makes) + say(" (includes rest)", "（含休息）") :
                say("Consecutive shots at this range, including rests", "仅统计连续同类投篮间隔，含组内休息")
            return Answer(text: [heading,fifty,hundred,detail].joined(separator: "\n"))
        case .advice:
            let report = DrillReview(first)
            var advice = say("Compare a make and a miss from one spot at release. Repeat five times and check the same cue.", "同一位置各选一次命中与投失，对齐出手帧。再投五球，只复查同一个动作。")
            if let flag = report.patterns.first {
                switch flag.id {
                case .rhythm:
                    advice = say("Compare the start of wrist lift and hip rise on a make and a miss. Try five slow reps from one spot with one continuous rise.",
                                 "对比同一位置一进一失的提腕和起髋时点。慢练五球，尝试连贯起身。")
                case .extensionTiming:
                    advice = say("Check when the hips open relative to the wrist lift. Try five smooth reps without a second pause.",
                                 "对照髋部打开与提腕的时点，慢练五球，留意是否二次停顿。")
                case .path, .spacing, .support, .guide, .finish:
                    advice = say("Compare the hand path in two release frames from one spot. Repeat five short shots with the same starting pocket.",
                                 "对齐同一位置两球的出手帧，检查手部路径。固定起球位置，近距离复投五球。")
                case .shoulders, .lean:
                    advice = say("Compare shoulders and torso at lift and landing. Film five balanced reps from the same spot.",
                                 "对照起球与落地时的肩线和躯干，在同一位置稳住重心再拍五球。")
                }
                advice = "\(flag.id.rawValue) · \(flag.count)/\(flag.assessed) " + say("reviewed shots flagged. ", "个可测样本提示复查。") + advice
            } else { advice = title(first.title) + " · " + advice }
            return Answer(text: prefix + "\n" + say("Latest session · ", "最近一场 · ") + advice)
        case .misses: return Answer(text: prefix + "\n\(all.misses) " + say("misses", "次投失"))
        case .summary: return Answer(text: prefix + "\n\(all.count) " + say("attempts", "次出手"))
        case .help: return help
        }
    }
}
