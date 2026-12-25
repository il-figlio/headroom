import Foundation

/// In-memory only. Compare the same account and allowance window over 15–60 minutes.
public struct QuotaPace {
    private var history: [String: [QuotaReading]] = [:]
    public init() {}

    public mutating func record(_ readings: [QuotaReading]) {
        var next: [String: [QuotaReading]] = [:]
        for reading in readings where reading.error == nil {
            let recent = (history[reading.id] ?? []).filter {
                let age = reading.fetchedAt.timeIntervalSince($0.fetchedAt)
                return age > 0 && age <= 3600 && reading.plan == $0.plan
            }
            next[reading.id] = recent + [reading]
        }
        history = next
    }

    public func estimate(for reading: QuotaReading, now: Date) -> (label: String, minutes: Int)? {
        guard !reading.isStale(now: now), let samples = history[reading.id],
              samples.last?.fetchedAt == reading.fetchedAt,
              let first = samples.first, reading.fetchedAt.timeIntervalSince(first.fetchedAt) >= QuotaPolicy.interval,
              let window = reading.mostConstrained(now: now), window.usedFraction < 1,
              let reset = window.resetsAt else { return nil }
        var fractions: [Double] = []
        for sample in samples {
            guard let match = sample.windows.first(where: { $0.label == window.label && $0.resetsAt == reset }),
                  match.usedFraction >= (fractions.last ?? 0) else { return nil }
            fractions.append(match.usedFraction)
        }
        guard let initial = fractions.first, window.usedFraction > initial else { return nil }
        let seconds = (1 - window.usedFraction) * reading.fetchedAt.timeIntervalSince(first.fetchedAt) / (window.usedFraction - initial)
        let remaining = seconds - now.timeIntervalSince(reading.fetchedAt)
        guard remaining > 0, remaining < reset.timeIntervalSince(now), remaining <= 86400 else { return nil }
        return (window.label, max(1, Int((remaining / 60).rounded())))
    }
}
