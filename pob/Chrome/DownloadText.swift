import Foundation

/// The line under a download's name. Pure, so every state is tested without WebKit, and a stall on a fake clock.
enum DownloadText {
    static let separator = " · "

    static func detail(_ item: DownloadItem, now: Date, locale: Locale = .autoupdatingCurrent) -> String {
        func size(_ bytes: Int64) -> String {
            bytes.formatted(ByteCountFormatStyle(style: .file, allowedUnits: .all, spellsOutZero: false, includesActualByteCount: false, locale: locale))
        }
        let amount = item.totalBytes.map { "\(size(item.bytesReceived)) of \(size($0))" } ?? size(item.bytesReceived)
        var parts: [String]
        switch item.state {
        case .running:
            parts = [amount]
            if let total = item.totalBytes, total > 0 {
                let percent = Int((Double(item.bytesReceived) / Double(total) * 100).rounded(.down))
                parts.append("\(min(max(percent, 0), 100))%")
            }
            if item.isStalled(at: now) {
                parts.append("Stalled") // in place of a speed and time left that no longer hold
            } else {
                if let speed = item.bytesPerSecond { parts.append(size(Int64(speed)) + "/s") }
                if let left = item.secondsLeft.flatMap(timeLeft) { parts.append(left) }
            }
        case .paused:
            parts = ["Paused", amount]
        case .finished:
            parts = [size(item.totalBytes ?? item.bytesReceived)] + [item.host].compactMap { $0 }
        case .failed:
            parts = ["Failed"] + (item.bytesReceived > 0 ? [amount] : []) + [item.failureReason].compactMap { $0 }.filter { !$0.isEmpty }
        case .cancelled:
            parts = ["Cancelled"]
        }
        return parts.joined(separator: separator)
    }

    /// Short units, rounded up: "6 s left", "2 min left", "1 h 5 min left". Nil from 100 hours, which says nothing useful.
    static func timeLeft(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds < 100 * 3600 else { return nil }
        let whole = max(1, Int(seconds.rounded(.up)))
        if whole < 60 { return "\(whole) s left" }
        let minutes = (whole + 59) / 60
        if minutes < 60 { return "\(minutes) min left" }
        let (hours, rest) = minutes.quotientAndRemainder(dividingBy: 60)
        return rest == 0 ? "\(hours) h left" : "\(hours) h \(rest) min left"
    }
}
