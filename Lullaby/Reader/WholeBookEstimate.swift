import Foundation

/// The speed row's second line (v1.4 §2): how long the *whole* document takes
/// at a given speed, so a speed can be chosen by total duration.
///
/// The figure itself comes from `BookDurationModel` (v1.5 §F) and belongs to
/// the speed the engine is actually set to. Two things still happen here.
///
/// **Scaling for the drag.** Speaking time is inversely proportional to the
/// rate, so a target speed the slider is being dragged towards is priced by
/// scaling the applied figure — which is what lets the number move with the
/// thumb, before `setSpeed` is applied on release and the model re-prices
/// itself properly.
///
/// **Rounding up.** Every displayed duration is rounded up to the next whole
/// minute: the user asked to be overestimated rather than underestimated, and a
/// number that only ever lands on a minute boundary is also a number that stops
/// twitching.
enum WholeBookEstimate {

    static func seconds(totalSeconds: TimeInterval,
                        appliedMultiplier: Double,
                        targetMultiplier: Double) -> TimeInterval {
        guard totalSeconds.isFinite, totalSeconds > 0 else { return 0 }
        let applied = RateMapper.clampMultiplier(appliedMultiplier)
        let target = RateMapper.clampMultiplier(targetMultiplier)
        guard applied > 0, target > 0 else { return 0 }
        return BookDurationMath.roundedUpToMinute(totalSeconds * (applied / target))
    }

    /// "≈ 11h 04m total" while any of it is still estimated, "11h 04m total"
    /// once the whole book has been rendered and the number is measured. "" when
    /// there is nothing to price yet.
    static func label(totalSeconds: TimeInterval,
                      appliedMultiplier: Double,
                      targetMultiplier: Double,
                      isExact: Bool = false) -> String {
        let value = seconds(totalSeconds: totalSeconds,
                            appliedMultiplier: appliedMultiplier,
                            targetMultiplier: targetMultiplier)
        guard value > 0 else { return "" }
        // A dragged slider is a projection off the applied figure, so it is
        // approximate however exact the applied figure is.
        let exact = isExact && RateMapper.clampMultiplier(appliedMultiplier) == RateMapper.clampMultiplier(targetMultiplier)
        return "\(exact ? "" : "≈ ")\(DurationFormatter.compact(value)) total"
    }

    /// Same string, spelled out for VoiceOver.
    static func accessibilityLabel(totalSeconds: TimeInterval,
                                   appliedMultiplier: Double,
                                   targetMultiplier: Double,
                                   isExact: Bool = false) -> String {
        let value = seconds(totalSeconds: totalSeconds,
                            appliedMultiplier: appliedMultiplier,
                            targetMultiplier: targetMultiplier)
        guard value > 0 else { return "" }
        let exact = isExact && RateMapper.clampMultiplier(appliedMultiplier) == RateMapper.clampMultiplier(targetMultiplier)
        return "\(exact ? "Exactly" : "About") \(DurationFormatter.compact(value)) for the whole document"
    }
}
