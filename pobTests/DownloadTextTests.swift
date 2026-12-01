import Foundation
import Testing
@testable import pob

@Suite struct DownloadTextTests {
    let en = Locale(identifier: "en_US")
    let t = Date(timeIntervalSince1970: 1_000)

    func item(
        _ state: DownloadState, received: Int64 = 3_200_000, total: Int64? = 10_500_000, speed: Double? = nil,
        host: String? = nil, reason: String? = nil, lastByteAt: Date? = nil
    ) -> DownloadItem {
        DownloadItem(
            id: UUID(), filename: "report.pdf", destination: URL(filePath: "/tmp/report.pdf"), state: state, progress: 0,
            bytesReceived: received, totalBytes: total, bytesPerSecond: speed, host: host, failureReason: reason,
            lastByteAt: lastByteAt
        )
    }
    func detail(_ item: DownloadItem) -> String { DownloadText.detail(item, now: t, locale: en) }

    // MARK: Running

    @Test func aRunningDownloadShowsItsSizePercentSpeedAndTimeLeft() {
        #expect(detail(item(.running, speed: 1_100_000)) == "3.2 MB of 10.5 MB · 30% · 1.1 MB/s · 7 s left")
    }
    @Test func aRunningDownloadBeforeAnySpeedShowsItsSizeAndPercent() {
        #expect(detail(item(.running)) == "3.2 MB of 10.5 MB · 30%")
    }
    @Test func aRunningDownloadWithNoSizeShowsItsBytesAndSpeed() {
        #expect(detail(item(.running, total: nil, speed: 1_100_000)) == "3.2 MB · 1.1 MB/s")
        #expect(detail(item(.running, total: nil)) == "3.2 MB")
    }
    @Test func aRunningDownloadAtZeroBytesWithNoSizeShowsZeroBytes() {
        #expect(detail(item(.running, received: 0, total: nil)) == "0 bytes")
    }
    @Test func thePercentRoundsDown() {
        let line = detail(item(.running, received: 999, total: 1_000))
        #expect(line.contains("99%"))
        #expect(!line.contains("100%"))
    }

    // MARK: Stalled

    @Test func aRunningDownloadWithNoNewBytesForFiveSecondsReadsStalled() {
        #expect(detail(item(.running, speed: 1_100_000, lastByteAt: t - 5)) == "3.2 MB of 10.5 MB · 30% · Stalled")
        #expect(detail(item(.running, total: nil, speed: 1_100_000, lastByteAt: t - 5)) == "3.2 MB · Stalled")
    }
    @Test func aRunningDownloadWithNewBytesFourSecondsAgoIsNotStalled() {
        #expect(detail(item(.running, speed: 1_100_000, lastByteAt: t - 4)) == "3.2 MB of 10.5 MB · 30% · 1.1 MB/s · 7 s left")
    }

    // MARK: Paused, finished, failed and cancelled

    @Test func aPausedDownloadSaysSoWithItsSize() {
        #expect(detail(item(.paused)) == "Paused · 3.2 MB of 10.5 MB")
        #expect(detail(item(.paused, speed: 1_100_000)) == "Paused · 3.2 MB of 10.5 MB")
        #expect(detail(item(.paused, total: nil)) == "Paused · 3.2 MB")
    }
    @Test func aPausedDownloadNeverReadsStalled() {
        #expect(detail(item(.paused, speed: 1_100_000, lastByteAt: t - 60)) == "Paused · 3.2 MB of 10.5 MB")
    }
    @Test func aFinishedDownloadShowsItsSizeAndHost() {
        #expect(detail(item(.finished, received: 10_500_000, total: 10_500_000, host: "example.com")) == "10.5 MB · example.com")
        #expect(detail(item(.finished, received: 10_500_000, total: 10_500_000)) == "10.5 MB")
    }
    @Test func aFailedDownloadShowsHowFarItGotAndWhy() {
        #expect(
            detail(item(.failed, reason: "The network connection was lost."))
                == "Failed · 3.2 MB of 10.5 MB · The network connection was lost."
        )
    }
    @Test func aFailedDownloadWithNoBytesSizeOrReasonSaysOnlyFailed() {
        #expect(detail(item(.failed, received: 0, total: nil)) == "Failed")
    }
    @Test func aCancelledDownloadSaysCancelled() {
        #expect(detail(item(.cancelled)) == "Cancelled")
    }

    // MARK: Time left

    @Test(arguments: [
        (6, "6 s left"), (5.2, "6 s left"), (0, "1 s left"), (59, "59 s left"), (60, "1 min left"), (61, "2 min left"),
        (3_600, "1 h left"), (3_900, "1 h 5 min left"), (360_000, nil), (.infinity, nil), (.nan, nil),
    ] as [(Double, String?)])
    func timeLeftUsesShortUnitsRoundedUp(seconds: Double, expected: String?) {
        #expect(DownloadText.timeLeft(seconds) == expected)
    }
}
