import Foundation
import Testing
@testable import GoatMobileiOSCore

@Suite
struct UsageChartSelectionTests {
    @Test func heatmapLayoutUsesLargeCellsUntilTenWeeks() {
        let short = heatmapLayout(weeks: 10)
        #expect(short.cell == 22)
        #expect(short.gap == 4)
        #expect(short.scrolls == false)
        #expect(short.width == 10 * 26 - 4)
        let long = heatmapLayout(weeks: 11)
        #expect(long.cell == 11)
        #expect(long.gap == 3)
        #expect(long.scrolls == true)
        #expect(long.step == 14)
    }

    @Test func heatmapGradesFollowQuartilesOfActiveDays() {
        let grades = heatmapGrades([0, 1, 2, 3, 4])
        #expect(grades == [0, 1, 2, 3, 4])
        #expect(heatmapGrades([0, 0]) == [0, 0])
    }

    @Test func oneHeavyDayDoesNotFlattenTheOthers() {
        // Quartile grades: three equal lighter days sit at the 75th percentile, not the lightest shade.
        #expect(heatmapGrades([10, 10, 10, 10_000]) == [3, 3, 3, 4])
    }

    @Test func formattersMatchTheSharedUsageCopy() {
        #expect(UsageFormatting.formatTokens(999) == "999")
        #expect(UsageFormatting.formatTokens(1_000) == "1K")
        #expect(UsageFormatting.formatTokens(1_500) == "1.50K")
        #expect(UsageFormatting.formatTokens(10_400) == "10.4K")
        #expect(UsageFormatting.formatTokens(100_000) == "100K")
        #expect(UsageFormatting.formatTokens(999_999) == "1M")
        #expect(UsageFormatting.formatUsd(1.2) == "$1.20")
        #expect(UsageFormatting.formatPercent(0) == "0.0%")
        #expect(UsageFormatting.formatPercent(0.5) == "50.0%")
        #expect(UsageFormatting.formatPercent(1) == "100.0%")
        #expect(UsageFormatting.formatPercent(0.00001) == "<0.1%")
        #expect(UsageFormatting.formatPercent(0.9996) == ">99.9%")
        #expect(UsageFormatting.formatCount(1200) == "1,200")
        #expect(UsageFormatting.formatDayShort("2026-12-19") == "Dec 19")
        #expect(UsageFormatting.formatDuration(90 * 60_000) == "1h 30m")
        #expect(UsageFormatting.formatDuration(2 * 86_400_000 + 3 * 3_600_000) == "2d 3h")
        #expect(UsageFormatting.formatDuration(5 * 60_000) == "5m")
    }
}
