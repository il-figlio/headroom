import AppKit
import SwiftUI
import HeadroomCore

struct QuotaCard: View {
    @ObservedObject var monitor: MemoryMonitor
    let expandAll: Bool
    let pin: () -> Void
    let settings: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Limits", systemImage: "gauge").fontWeight(.semibold)
                    Spacer()
                    Text("Used").foregroundStyle(.secondary)
                    if monitor.refreshingLimits { ProgressView().controlSize(.small) }
                    else {
                        Button { pin(); monitor.refreshLimits() } label: { Image(systemName: "arrow.clockwise") }
                            .accessibilityLabel("Refresh limits")
                    }
                    Button(action: settings) { Image(systemName: "slider.horizontal.3") }
                        .accessibilityLabel("Customize limits")
                }.buttonStyle(.plain)
                if monitor.quotas.isEmpty {
                    Text(monitor.refreshingLimits ? "Checking limits…" : "No readings yet · Check sign-ins")
                        .foregroundStyle(.secondary)
                }
                ForEach(monitor.quotas) { reading in
                    QuotaAccountBlock(reading: reading, now: context.date, pin: pin, expanded: expandAll)
                    if let estimate = monitor.pace.estimate(for: reading, now: context.date) {
                        Text("\(estimate.label) · At this pace, about \(estimate.minutes) min left before reaching the limit.")
                            .font(.caption).foregroundStyle(Color(nsColor: Palette.attention))
                    }
                }
            }.font(.system(size: 12))
        }
    }
}

/// View-layer quota formatting; staleness and reset logic live in HeadroomCore.
enum QuotaDisplay {
    static func isStale(_ reading: QuotaReading, now: Date) -> Bool { reading.isStale(now: now) }
    static func percent(_ fraction: Double) -> Int { Int((min(1, max(0, fraction)) * 100).rounded()) }
    /// "Claude Personal" — account names are shown verbatim.
    static func accountName(_ reading: QuotaReading) -> String {
        [reading.provider.title, reading.account].compactMap { $0 }.joined(separator: " ")
    }
    /// Spoken/long window name: "5h" → "5-hour".
    static func longLabel(_ label: String) -> String {
        switch label.lowercased() {
        case "5h": return "5-hour"
        case "week": return "Weekly"
        case "day": return "Daily"
        default: return label
        }
    }
    /// Time alone within 24 h; weekday + time beyond.
    static func shortReset(_ date: Date, now: Date) -> String {
        date.timeIntervalSince(now) < 86400
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }
    /// Compact header badge: "as of 2:14 PM", or "as of Nov 23" for older readings.
    static func asOf(_ date: Date) -> String {
        "as of " + (Calendar.current.isDateInToday(date)
                    ? date.formatted(date: .omitted, time: .shortened)
                    : date.formatted(.dateTime.month(.abbreviated).day()))
    }
    /// "Updated 2:14 PM", or with the date when it isn't today.
    static func updated(_ date: Date) -> String {
        "Updated " + (Calendar.current.isDateInToday(date)
                      ? date.formatted(date: .omitted, time: .shortened)
                      : date.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
    }
}

/// One account: "CLAUDE · Personal · Max" header, staleness, disclosure,
/// and its window rows.
private struct QuotaAccountBlock: View {
    let reading: QuotaReading
    let now: Date
    let pin: () -> Void
    @State var expanded: Bool
    @ObservedObject private var preferences = AppPreferences.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Plan usage isn't tied to a session or chart bar, so it never takes the
    /// provider's colour: the meter is neutral until it needs attention.
    private var color: Color { Color(nsColor: Palette.neutralMeter) }
    private var name: String { QuotaDisplay.accountName(reading) }
    private var stale: Bool { QuotaDisplay.isStale(reading, now: now) }
    private var summary: [QuotaWindow] {
        reading.monitorWindows(pinned: preferences.pinnedLimits[reading.id] ?? [], now: now)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                pin()
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { expanded.toggle() }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    if summary.isEmpty {
                        HStack {
                            Text(name).lineLimit(1)
                            Spacer()
                            Text(reading.error == nil ? "Awaiting usage" : "Unavailable").foregroundStyle(.secondary)
                            DisclosureChevron(expanded: expanded)
                        }
                    }
                    ForEach(Array(summary.enumerated()), id: \.offset) { index, window in
                        HStack(spacing: 6) {
                            if index == 0 { Text(name).lineLimit(1).truncationMode(.middle) }
                            Spacer(minLength: 0)
                            Text(window.label).foregroundStyle(.secondary).lineLimit(2)
                            if window.hasReset(now: now) {
                                Text("Reset · updating").frame(width: 122, alignment: .trailing)
                            } else {
                                ProgressView(value: window.usedFraction).tint(Color.primary.opacity(stale ? 0.48 : 0.82))
                                    .frame(width: 78).accessibilityHidden(true)
                                Text("\(QuotaDisplay.percent(window.usedFraction))%")
                                    .monospacedDigit().frame(width: 38, alignment: .trailing)
                            }
                            DisclosureChevron(expanded: expanded).opacity(index == 0 ? 1 : 0)
                        }.frame(minHeight: 20)
                    }
                    if stale && !reading.windows.isEmpty {
                        Text(QuotaDisplay.updated(reading.fetchedAt)).font(.caption).foregroundStyle(Color(nsColor: Palette.attention))
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityHint(expanded ? "Collapse limits" : "Show all limits")
            if expanded {
                VStack(alignment: .leading, spacing: 5) {
                    if let plan = reading.plan { Text(plan).font(.caption.weight(.medium)) }
                    ForEach(Array(summary.enumerated()), id: \.offset) { _, window in
                        if let reset = window.resetsAt, !window.hasReset(now: now) {
                            Text("\(window.label) resets \(QuotaDisplay.shortReset(reset, now: now))")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text(QuotaDisplay.longLabel(window.label)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    ForEach(Array(reading.windows.filter { !summary.contains($0) }.enumerated()), id: \.offset) { _, window in
                        QuotaWindowRow(window: window, reading: reading, now: now, stale: stale, color: color)
                    }
                    if let error = reading.error { Text(error).font(.caption).foregroundStyle(.secondary) }
                    else if reading.windows.isEmpty { Text("No usage windows reported").font(.caption) }
                    if let balance = reading.balance { Text(balance).font(.caption).foregroundStyle(.secondary) }
                }.padding(.vertical, 4).transition(.opacity)
            }
        }
    }
}

/// One window: label · MeterBar (fill = used, attention zone at 90%) ·
/// "61% used · resets 3:30 PM". Remaining share lives in the VoiceOver value.
struct QuotaWindowRow: View {
    let window: QuotaWindow
    let reading: QuotaReading
    let now: Date
    let stale: Bool
    let color: Color
    @State private var hover = false

    private var passed: Bool { window.hasReset(now: now) }
    private var used: Int { QuotaDisplay.percent(window.usedFraction) }
    private var summary: String {
        if passed { return "Reset — updating" }
        return "\(used)% used" + (window.resetsAt.map { " · resets " + QuotaDisplay.shortReset($0, now: now) } ?? "")
    }
    private var spokenValue: String {
        if passed { return "Reset, waiting for a new reading" }
        return "\(used)% used, \(100 - used)% left" + (window.resetsAt.map { ", resets " + QuotaDisplay.shortReset($0, now: now) } ?? "")
            + (stale ? ", out of date" : "")
    }
    var body: some View {
        HStack(spacing: 8) {
            Text(window.label).font(.system(size: 11)).foregroundStyle(.secondary)
                .frame(width: 82, alignment: .leading).fixedSize(horizontal: false, vertical: true).accessibilityHidden(true)
            MeterBar(fraction: passed ? 0 : window.usedFraction,
                     color: passed ? color : window.usedFraction >= 0.98 ? Color(nsColor: Palette.critical)
                         : window.usedFraction >= 0.9 ? Color(nsColor: Palette.attention) : color,
                     attention: 0.9,
                     accessibilityLabel: "\(QuotaDisplay.accountName(reading)), \(QuotaDisplay.longLabel(window.label))",
                     accessibilityValue: spokenValue)
                .opacity(stale ? 0.4 : 1)
            Text(summary)
                .font(.system(size: 10.5)).foregroundStyle(.secondary).monospacedDigit()
                .lineLimit(1).fixedSize()
                .frame(minWidth: 146, alignment: .trailing)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(hover ? 0.06 : 0))
            .padding(.horizontal, -5))
        .contentShape(Rectangle())
        .trackHover($hover)
    }
}
