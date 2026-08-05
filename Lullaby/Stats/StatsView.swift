import Charts
import SwiftData
import SwiftUI

/// The statistics screen (v1.4 §3): today and this week, a fortnight of bars,
/// the all-time totals, and the achievements grid. Presented as a sheet from
/// the library toolbar on both platforms.
struct StatsView: View {
    @Environment(\.dismiss) private var dismiss

    @Query(sort: [SortDescriptor(\ListeningDay.day)]) private var days: [ListeningDay]
    @Query private var unlocks: [AchievementState]
    /// Filtered in the store rather than in Swift: "books started" is one
    /// integer and there is no reason to drag every cover JPEG in to get it.
    @Query(filter: #Predicate<Book> { $0.firstListenedAt != nil }) private var startedBooks: [Book]

    private var snapshot: StatsSnapshot {
        StatsSnapshot(days: days.map(\.stat), booksStarted: startedBooks.count)
    }

    private var unlockDates: [String: Date] {
        // Two mirrored copies of one unlock can exist (no unique attribute);
        // the earliest is the true one.
        unlocks.reduce(into: [String: Date]()) { result, row in
            if let existing = result[row.achievementID], existing <= row.unlockedAt { return }
            result[row.achievementID] = row.unlockedAt
        }
    }

    var body: some View {
        let snapshot = snapshot

        Form {
            Section("Today") {
                summaryRow(snapshot)
            }

            Section("Last 14 days") {
                chart(snapshot)
            }

            Section("All time") {
                LabeledContent("Time listened", value: DurationFormatter.compact(snapshot.totalSeconds))
                LabeledContent("Words heard", value: Self.wordFormatter.string(from: NSNumber(value: snapshot.totalWords)) ?? "0")
                LabeledContent("Books finished", value: "\(snapshot.booksFinished)")
                LabeledContent("Books started", value: "\(snapshot.booksStarted)")
                LabeledContent("Current streak", value: Self.dayCount(snapshot.currentStreak))
                LabeledContent("Best streak", value: Self.dayCount(snapshot.bestStreak))
                LabeledContent("Top sustained speed",
                               value: snapshot.topSustainedWPM > 0
                                   ? RateMapper.formatMeasuredWPM(snapshot.topSustainedWPM)
                                   : "—")
                Text("A streak is a run of days with at least ten minutes of listening.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("Achievements") {
                achievementsGrid(snapshot)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Statistics")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
    }

    // MARK: - Today / this week

    private func summaryRow(_ snapshot: StatsSnapshot) -> some View {
        HStack(alignment: .top, spacing: 0) {
            statTile(title: "Today",
                     value: DurationFormatter.compact(snapshot.todayStat.seconds),
                     caption: "\(Self.wordFormatter.string(from: NSNumber(value: snapshot.todayStat.words)) ?? "0") words")
            Divider()
            statTile(title: "This week",
                     value: DurationFormatter.compact(snapshot.weekSeconds),
                     caption: "\(Self.wordFormatter.string(from: NSNumber(value: snapshot.weekWords)) ?? "0") words")
            Divider()
            statTile(title: "Streak",
                     value: "\(snapshot.currentStreak)",
                     caption: snapshot.currentStreak == 1 ? "day" : "days")
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
    }

    private func statTile(title: String, value: String, caption: String) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title2.weight(.semibold))
                .monospacedDigit()
            Text(caption)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Chart

    private func chart(_ snapshot: StatsSnapshot) -> some View {
        let recent = snapshot.recentDays(14)
        return Chart(recent, id: \.day) { stat in
            let qualifies = stat.seconds >= Streaks.minimumSeconds
            BarMark(x: .value("Day", stat.day, unit: .day),
                    y: .value("Minutes", stat.minutes))
                .foregroundStyle(Color.accentColor.opacity(qualifies ? 1 : 0.55))
                .cornerRadius(3)
                .accessibilityLabel(Self.dayLabel(stat.day))
                .accessibilityValue(Self.dayValue(stat))
            // Opacity alone cannot carry "this day counts towards a streak" —
            // it is invisible to anyone who can't compare two shades of the
            // tint. The dot on the baseline says it a second way.
            if qualifies {
                PointMark(x: .value("Day", stat.day, unit: .day),
                          y: .value("Minutes", 0))
                    .symbol(.circle)
                    .symbolSize(28)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let minutes = value.as(Double.self) {
                        Text("\(Int(minutes))m")
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: .day, count: 3)) { value in
                AxisGridLine()
                AxisValueLabel(format: .dateTime.day().month(.abbreviated))
            }
        }
        .frame(height: 170)
        .padding(.vertical, 6)
        .accessibilityLabel("Minutes listened each of the last fourteen days. A dot marks a day that counts towards a streak.")
    }

    static func dayLabel(_ day: Date) -> String {
        day.formatted(.dateTime.month(.abbreviated).day())
    }

    /// "24 minutes, streak day" — the streak-qualifying flag spoken out, since
    /// on screen it is only a shade of the tint and a dot.
    static func dayValue(_ stat: DayStat) -> String {
        let minutes = Int(stat.minutes.rounded())
        let amount = minutes == 1 ? "1 minute" : "\(minutes) minutes"
        return stat.seconds >= Streaks.minimumSeconds ? "\(amount), streak day" : amount
    }

    // MARK: - Achievements

    private func achievementsGrid(_ snapshot: StatsSnapshot) -> some View {
        let dates = unlockDates
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 155, maximum: 260), spacing: 12)],
                         spacing: 12) {
            ForEach(AchievementCatalog.all) { achievement in
                AchievementTile(achievement: achievement,
                                unlockedAt: dates[achievement.id],
                                snapshot: snapshot)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Formatting

    private static let wordFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter
    }()

    private static func dayCount(_ days: Int) -> String {
        days == 1 ? "1 day" : "\(days) days"
    }
}

/// One cell of the grid: colour and a date when unlocked, grey and the
/// criterion hint when not — plus, for the tiered ones, how far along the user
/// is, because "hear a million words" with no bar tells you nothing about
/// whether you are at 900 or 900,000.
struct AchievementTile: View {
    let achievement: Achievement
    let unlockedAt: Date?
    var snapshot: StatsSnapshot?

    private var isUnlocked: Bool { unlockedAt != nil }

    private var progress: AchievementProgress? {
        guard !isUnlocked, let snapshot, let progress = achievement.progress else { return nil }
        return progress(snapshot)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: isUnlocked ? achievement.symbol : "lock.fill")
                .font(.title3)
                .frame(width: 26, height: 26)
                .foregroundStyle(isUnlocked ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))

            VStack(alignment: .leading, spacing: 2) {
                Text(achievement.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isUnlocked ? .primary : .secondary)
                Text(achievement.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let unlockedAt {
                    Text(unlockedAt.formatted(date: .abbreviated, time: .omitted))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .padding(.top, 1)
                }
                if let progress {
                    ProgressView(value: progress.fraction)
                        .progressViewStyle(.linear)
                        .padding(.top, 4)
                    Text(progress.caption)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
            }
            Spacer(minLength: 0)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(isUnlocked ? 0.28 : 0.14),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .opacity(isUnlocked ? 1 : 0.72)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(achievement.title). \(isUnlocked ? "Unlocked" : "Locked"). \(achievement.detail)")
        .accessibilityValue(progress.map(\.caption) ?? "")
    }
}
