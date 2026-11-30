import Foundation
import Testing
@testable import Perch

// Shape of GET /api/oauth/usage (fields per CodexBar's OAuthUsageResponse); extra keys must be ignored.
let usageFixture = #"""
{"five_hour":{"utilization":84.0,"resets_at":"2026-11-19T22:30:00.123456+00:00"},
 "seven_day":{"utilization":37.5,"resets_at":"2026-11-24T09:00:00+00:00"},
 "seven_day_opus":null,"extra_usage":{"is_enabled":false}}
"""#

@Test func usageDecode() throws {
    let u = try Usage.decode(Data(usageFixture.utf8))
    #expect(u.fiveHour?.pct == 84)
    #expect(u.weekly?.pct == 37.5)
    #expect(abs(u.fiveHour!.resetsAt!.timeIntervalSince(ISO8601DateFormatter().date(from: "2026-11-19T22:30:00+00:00")!)) < 1)
    #expect(u.weekly?.resetsAt != nil)
}

@Test func usageDecodeMissingWindow() throws {
    let u = try Usage.decode(Data(#"{"five_hour":{"utilization":10,"resets_at":null}}"#.utf8))
    #expect(u.fiveHour?.pct == 10 && u.fiveHour?.resetsAt == nil && u.weekly == nil)
}

@Test func resetText() {
    let now = Date(timeIntervalSince1970: 0)
    #expect(Meter.resetText(now.addingTimeInterval(6480), now: now) == "1h 48m")
    #expect(Meter.resetText(now.addingTimeInterval(59 * 60), now: now) == "59m")
    #expect(Meter.resetText(now.addingTimeInterval(50 * 3600), now: now) == "2d 2h")
}

@MainActor @Test func failureKeepsLastGoodUsage() throws {
    let d = UserDefaults(suiteName: "perch-test-\(UUID())")!
    let f = UsageFetcher(defaults: d)
    #expect(f.displayUsage == nil)
    let u = try Usage.decode(Data(usageFixture.utf8))
    f.apply(u)
    #expect(f.displayUsage == u)
    f.apply(nil)
    #expect(f.displayUsage == u) // a 429 or timeout must not blank the bars
    f.apply(u)
    #expect(f.displayUsage == u)
}

@MainActor @Test func cachedUsageLoadsOnLaunch() throws {
    let d = UserDefaults(suiteName: "perch-test-\(UUID())")!
    d.set(Data(usageFixture.utf8), forKey: "lastUsageJSON")
    #expect(UsageFetcher(defaults: d).displayUsage?.fiveHour?.pct == 84)
}

@Test func backoffGrowsAndHonorsRetryAfter() {
    #expect(UsageFetcher.backoff(failures: 1, retryAfter: nil) == 120)
    #expect(UsageFetcher.backoff(failures: 3, retryAfter: nil) == 480)
    #expect(UsageFetcher.backoff(failures: 9, retryAfter: nil) == 900)
    #expect(UsageFetcher.backoff(failures: 1, retryAfter: 1800) == 1800)
}

@Test func alertStageThresholds() {
    let h: TimeInterval = 3600
    #expect(UsageAlerts.stage(.weekly, remaining: 25 * h) == nil)
    #expect(UsageAlerts.stage(.weekly, remaining: 23 * h) == 0)
    #expect(UsageAlerts.stage(.weekly, remaining: 5 * h) == 1)
    #expect(UsageAlerts.stage(.weekly, remaining: 1 * h) == 2)
    #expect(UsageAlerts.stage(.weekly, remaining: -60) == nil) // already reset
    #expect(UsageAlerts.stage(.fiveHour, remaining: 3 * h) == nil)
    #expect(UsageAlerts.stage(.fiveHour, remaining: 1.5 * h) == 0)
    #expect(UsageAlerts.stage(.fiveHour, remaining: 0.5 * h) == 1)
}

@Test func closingNeedsCapacityLeft() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let soon = now.addingTimeInterval(20 * 3600)
    #expect(UsageAlerts.closing(.weekly, UsageWindow(pct: 40, resetsAt: soon), now: now))
    #expect(!UsageAlerts.closing(.weekly, UsageWindow(pct: 95, resetsAt: soon), now: now))
    #expect(!UsageAlerts.closing(.fiveHour, UsageWindow(pct: 40, resetsAt: soon), now: now)) // 20h out: not in 5h stages
    #expect(!UsageAlerts.closing(.weekly, nil, now: now))
}

@Test func alertsFireOncePerStageAcrossRelaunchAndDetectReset() {
    let suite = "perch-test-\(UUID())"
    var d = UserDefaults(suiteName: suite)!
    let now = Date(timeIntervalSince1970: 1_000_000)
    let reset = now.addingTimeInterval(20 * 3600)
    let u = Usage(fiveHour: nil, weekly: UsageWindow(pct: 38, resetsAt: reset))
    #expect(UsageAlerts.check(u, now: now, defaults: d) == ["Weekly limit resets in 20h 0m — 62% unused. Spend it."])
    #expect(UsageAlerts.check(u, now: now.addingTimeInterval(180), defaults: d).isEmpty) // next fetch
    // "Relaunch": a fresh reader over the same store must not re-notify (resetsAt jitter included).
    d = UserDefaults(suiteName: suite)!
    let jitter = Usage(fiveHour: nil, weekly: UsageWindow(pct: 38, resetsAt: reset.addingTimeInterval(0.4)))
    #expect(UsageAlerts.check(jitter, now: now.addingTimeInterval(360), defaults: d).isEmpty)
    // Deeper stage fires once.
    #expect(UsageAlerts.check(u, now: reset.addingTimeInterval(-5 * 3600), defaults: d).count == 1)
    // Full tank: no stage nags at ≥90%.
    let full = Usage(fiveHour: UsageWindow(pct: 95, resetsAt: now.addingTimeInterval(1800)), weekly: nil)
    #expect(UsageAlerts.check(full, now: now, defaults: d).isEmpty)
    // Reset: new resetsAt a week later, old one passed.
    let after = reset.addingTimeInterval(60)
    let next = Usage(fiveHour: nil, weekly: UsageWindow(pct: 0, resetsAt: reset.addingTimeInterval(7 * 86400)))
    #expect(UsageAlerts.check(next, now: after, defaults: d) == ["Weekly limit reset."])
    #expect(UsageAlerts.check(next, now: after.addingTimeInterval(180), defaults: d).isEmpty)
}
