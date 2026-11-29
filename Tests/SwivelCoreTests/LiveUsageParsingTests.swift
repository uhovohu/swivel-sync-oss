import Foundation
import Testing
@testable import SwivelCore

/// Covers the `/usage` JSON parsing — the exact logic that shipped the
/// utilization-scale bug (treating 0–100 as 0–1) and the empty-window bug.
@Suite("LiveUsage parsing")
struct LiveUsageParsingTests {
    private let client = LiveUsageClient()

    /// A realistic payload captured from the probe: integer percentages,
    /// some windows null, overage off.
    private let sample: [String: Any] = [
        "five_hour": ["utilization": 48, "resets_at": "2026-06-12T18:20:00.438991+00:00"],
        "seven_day": ["utilization": 6, "resets_at": "2026-06-18T04:00:00.439016+00:00"],
        "seven_day_sonnet": ["utilization": 0, "resets_at": NSNull()],
        "extra_usage": ["is_enabled": false, "utilization": NSNull()]
    ]

    @Test func utilizationIsPercentNotFraction() throws {
        let usage = (try client.parseUsageResponse(sample).get())
        // 48 (percent) must become 0.48 — the bug rendered everything 100%.
        #expect(abs((usage.fiveHour?.utilization ?? -1) - 0.48) < 0.0001)
        #expect(abs((usage.sevenDay?.utilization ?? -1) - 0.06) < 0.0001)
    }

    @Test func nullWindowsAreNil() throws {
        let usage = (try client.parseUsageResponse(["five_hour": NSNull(), "seven_day": NSNull()]).get())
        #expect(usage.fiveHour == nil)   // null window → nil, not a 0% gauge
        #expect(usage.sevenDay == nil)
    }

    @Test func resetsAtParsesFractionalISO8601() throws {
        let usage = (try client.parseUsageResponse(sample).get())
        #expect(usage.fiveHour?.resetsAt != nil)   // fractional-seconds ISO8601
    }

    @Test func overageOffWhenDisabled() throws {
        #expect((try client.parseUsageResponse(sample).get()).overageActive == false)
    }

    @Test func overageEnabledButUnusedIsNotActive() throws {
        // is_enabled means "available", not "in use" — must NOT show the chip.
        let json: [String: Any] = ["extra_usage": ["is_enabled": true, "utilization": NSNull()]]
        #expect((try client.parseUsageResponse(json).get()).overageActive == false)
    }

    @Test func overageActiveOnlyWhenCurrentlyDrawn() throws {
        // Current utilization of the extra-usage bucket is the only signal.
        #expect((try client.parseUsageResponse(["extra_usage": ["utilization": 5]]).get()).overageActive == true)
        #expect((try client.parseUsageResponse(["extra_usage": ["utilization": 0]]).get()).overageActive == false)
        // used_credits is cumulative — historical spend must NOT light the chip.
        #expect((try client.parseUsageResponse(
            ["extra_usage": ["is_enabled": true, "used_credits": 200, "utilization": NSNull()]]
        ).get()).overageActive == false)
    }

    @Test func utilizationClampedToOne() throws {
        // Defensive: a malformed >100 value must clamp, not overflow the bar.
        let json: [String: Any] = ["five_hour": ["utilization": 150]]
        #expect(((try client.parseUsageResponse(json).get()).fiveHour?.utilization ?? -1) == 1.0)
    }
}
