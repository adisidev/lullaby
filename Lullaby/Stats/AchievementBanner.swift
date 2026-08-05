import SwiftUI

/// The little capsule that drops in from the top when something is unlocked
/// (v1.4 §3). Auto-dismisses after `StatsRecorder.bannerDuration`; tapping it
/// dismisses early and lets the next queued unlock through.
struct AchievementBanner: View {
    let achievement: Achievement
    var onDismiss: () -> Void

    var body: some View {
        Button(action: onDismiss) {
            HStack(spacing: 11) {
                Image(systemName: achievement.symbol)
                    .font(.title3)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Achievement unlocked")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(achievement.title)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.primary.opacity(0.08)))
            .shadow(radius: 10, y: 4)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Achievement unlocked: \(achievement.title)")
    }
}

/// Drop-in host: put one at the root of the window and every unlock, from
/// anywhere in the app, surfaces here.
struct AchievementBannerHost: View {
    @Environment(StatsRecorder.self) private var stats

    var body: some View {
        ZStack(alignment: .top) {
            if let achievement = stats.banner {
                AchievementBanner(achievement: achievement) { stats.dismissBanner() }
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.32), value: stats.banner)
        .allowsHitTesting(stats.banner != nil)
    }
}
