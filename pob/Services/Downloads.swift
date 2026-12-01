import Foundation
import AppKit
import WebKit

enum DownloadState: Equatable { case running, paused, finished, failed, cancelled }

struct DownloadItem: Identifiable, Equatable {
    let id: UUID
    let filename: String
    let destination: URL
    var state: DownloadState
    var progress: Double
    /// Bytes written so far.
    var bytesReceived: Int64 = 0
    /// The whole file's size. Nil when the server sends no length.
    var totalBytes: Int64? = nil
    /// Over the last few seconds. Nil before two samples, and once it stops running.
    var bytesPerSecond: Double? = nil
    /// The site it came from.
    var host: String? = nil
    /// Why it failed, in the system's words.
    var failureReason: String? = nil
    /// When the count last grew, or when it started or carried on. A stall is measured from here.
    var lastByteAt: Date? = nil

    /// No new bytes for this long reads as stalled.
    static let stallAfter: TimeInterval = 5

    /// Nil unless both the size and a speed are known.
    var secondsLeft: Double? {
        guard let totalBytes, let bytesPerSecond, bytesPerSecond > 0 else { return nil }
        return Double(max(totalBytes - bytesReceived, 0)) / bytesPerSecond
    }

    /// Running, with no new bytes for `stallAfter` seconds.
    func isStalled(at now: Date) -> Bool {
        guard state == .running, let lastByteAt else { return false }
        return now.timeIntervalSince(lastByteAt) >= Self.stallAfter
    }
}

/// Bytes a second, averaged over the last few seconds of samples.
struct SpeedMeter {
    static let window: TimeInterval = 3
    private var samples: [(time: Date, bytes: Int64)] = []

    /// Nil until two samples are apart in time.
    mutating func add(_ bytes: Int64, at time: Date) -> Double? {
        if let last = samples.last {
            if bytes < last.bytes || time < last.time {
                samples = [] // started over
            } else if time == last.time {
                samples.removeLast() // one moment keeps only its latest count
            }
        }
        samples.append((time, bytes))
        // The newest sample from before the window stays, so a slow trickle still has a span to measure.
        while samples.count > 2, time.timeIntervalSince(samples[1].time) >= Self.window { samples.removeFirst() }
        guard let first = samples.first, time > first.time else { return nil }
        return Double(bytes - first.bytes) / time.timeIntervalSince(first.time)
    }
}

/// Every download this run. `WKDownload` quarantines finished files itself.
final class Downloads: NSObject, WKDownloadDelegate {
    /// Owned by the open popover.
    var onChange: (() -> Void)?
    /// Owned by `AppController`. Gets the filename when a download starts.
    var onStart: ((String) -> Void)?
    /// Owned by `AppController`. Where the question goes when the page's own window is gone or it's in a background tab.
    var frontWindow: (() -> NSWindow?)?
    /// Tests answer the question through this, because a sheet needs a window on screen.
    var alertSeam: ((NSAlert) -> NSApplication.ModalResponse)?
    /// Replaceable so a test can move past the pause after a Cancel, and time a download's speed.
    var now: () -> Date = { .now }
    private(set) var items: [DownloadItem] = []

    private struct Running {
        let id: UUID
        let download: WKDownload // the only strong reference WebKit's download has
        let request: URLRequest?
        /// Retry is the user asking directly, so it isn't asked about again.
        let confirmed: Bool
        let host: String?
        let observations: [NSKeyValueObservation]
        /// Carried on from resume data. Its first report says 0 bytes before it counts from the file's start.
        let resumed: Bool
        /// Set once Pause or Cancel has asked WebKit to stop it. WebKit's answer ends it then, not a failure.
        var stopping: Stopping?
    }

    private enum Stopping { case pause, cancel }

    /// A download waiting on its sheet. Only `settle` ends one, so its completion handler runs exactly once.
    private struct Question {
        let download: WKDownload
        let webView: ObjectIdentifier?
        let suggestedFilename: String
        let completion: @MainActor (URL?) -> Void
        let windowClosed: NSObjectProtocol
    }

    private var questions: [ObjectIdentifier: Question] = [:]
    private var cancelledAt: [ObjectIdentifier: Date] = [:]
    /// Like `Tab.offerToOpen`: after a Cancel, that page's downloads are dropped for this long.
    private static let pause: TimeInterval = 3

    private let directory: URL
    private var running: [ObjectIdentifier: Running] = [:]
    private var meters: [UUID: SpeedMeter] = [:]
    /// From a row's first pause. A resumed download's own data asks for the wrong bytes, and this one carries on from the file's size.
    private var resumeData: [UUID: Data] = [:]
    /// What Retry, and a Resume with no resume data, replay. `confirmed` is whether the user was ever asked, so a row made without a question asks on Retry.
    private var requests: [UUID: (request: URLRequest, confirmed: Bool)] = [:]
    /// The file doesn't exist until its download writes it, so names handed out are remembered.
    private var claimed: Set<URL> = []
    private var lastNotify = ContinuousClock.Instant.now - .seconds(10)
    private var pendingNotify: Task<Void, Never>?
    /// Progress reaches the popover a few times a second.
    static let notifyInterval: Duration = .milliseconds(250)

    init(directory: URL) {
        self.directory = directory
    }

    /// `row` carries on a paused row. `resumed` marks a download that WebKit carries on from resume data.
    func track(_ download: WKDownload, confirmed: Bool = false, row: UUID? = nil, resumed: Bool = false) {
        download.delegate = self
        let id = row ?? UUID()
        // With no length from the server the fraction never moves, so the counts are watched. KVO may arrive off the main thread.
        let observations = [
            download.progress.observe(\.completedUnitCount) { [weak self] progress, _ in
                let received = progress.completedUnitCount, total = progress.totalUnitCount
                if resumed && received == 0 { return } // WebKit says 0 before it catches up
                Task { @MainActor in self?.updateProgress(id, received: received, total: total > 0 ? total : nil) }
            },
            download.progress.observe(\.totalUnitCount) { [weak self] progress, _ in
                let received = progress.completedUnitCount, total = progress.totalUnitCount
                if resumed && received == 0 { return } // WebKit says 0 before it catches up
                Task { @MainActor in self?.updateProgress(id, received: received, total: total > 0 ? total : nil) }
            },
        ]
        // A blob: or data: address has no host, so the page that made it is the one to name.
        let host = download.originalRequest?.url?.host() ?? download.webView?.url?.host()
        running[ObjectIdentifier(download)] = Running(id: id, download: download, request: download.originalRequest, confirmed: confirmed, host: host, observations: observations, resumed: resumed)
    }

    func retry(_ id: UUID, in webView: WKWebView) {
        guard let index = items.firstIndex(where: { $0.id == id }), [.failed, .cancelled].contains(items[index].state),
              let saved = requests[id] else { return }
        items.remove(at: index)
        requests[id] = nil
        resumeData[id] = nil
        webView.startDownload(using: saved.request) { [weak self] in self?.track($0, confirmed: saved.confirmed) }
        notify()
    }

    /// WebKit stops it and hands back what it needs to carry on. The partial file stays where it is.
    func pause(_ id: UUID) {
        guard items.contains(where: { $0.id == id && $0.state == .running }),
              let key = running.first(where: { $0.value.id == id && $0.value.stopping == nil })?.key else { return }
        stop(key, for: .pause)
    }

    /// Carries on from the first pause's data, or starts over in the same row when the server gave none.
    /// Neither asks again, because the user asked for this file already.
    func resume(_ id: UUID, in webView: WKWebView) {
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].state == .paused else { return }
        let item = items[index]
        if let data = resumeData[id] {
            items[index].state = .running
            items[index].lastByteAt = now() // the pause isn't a stall
            webView.resumeDownload(fromResumeData: data) { [weak self] in self?.track($0, confirmed: true, row: id, resumed: true) }
        } else if let saved = requests[id] {
            discardPartialFile(of: item, wroteBytes: true) // it writes from the start, under the same name
            items[index].state = .running
            items[index].bytesReceived = 0
            items[index].progress = 0
            items[index].lastByteAt = now()
            webView.startDownload(using: saved.request) { [weak self] in self?.track($0, confirmed: true, row: id) }
        } else { // nothing to carry on from or start over with
            discardPartialFile(of: item, wroteBytes: true)
            claimed.remove(item.destination)
            items[index].state = .failed
        }
        notify()
    }

    /// Works on a running or a paused download. The partial file goes, and Retry starts it again.
    func cancel(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        if items[index].state == .running, let key = running.first(where: { $0.value.id == id })?.key {
            // A pause on its way turns into a cancel when WebKit answers it.
            if running[key]?.stopping == nil { stop(key, for: .cancel) } else { running[key]?.stopping = .cancel }
        } else if items[index].state == .paused {
            resumeData[id] = nil
            discardPartialFile(of: items[index], wroteBytes: true)
            claimed.remove(items[index].destination)
            items[index].state = .cancelled
            notify()
        }
    }

    /// At quit nothing can finish a download, and the list is gone at the next launch. So this stops every download, and
    /// deletes the partial files of the running and paused ones. Only a file a download wrote bytes to goes.
    /// WebKit's answers to the cancels may never come, so nothing waits for them.
    func discardUnfinished() {
        var wrote: Set<UUID> = []
        for entry in running.values {
            entry.download.cancel { _ in }
            if entry.download.progress.completedUnitCount > 0 { wrote.insert(entry.id) }
        }
        running = [:] // so a late answer or failure finds nothing
        for index in items.indices where [.running, .paused].contains(items[index].state) {
            discardPartialFile(of: items[index], wroteBytes: wrote.contains(items[index].id) || items[index].bytesReceived > 0)
            claimed.remove(items[index].destination)
            items[index].state = .cancelled
            items[index].bytesPerSecond = nil
        }
        resumeData = [:]
        meters = [:]
        notify()
    }

    /// A free name in the folder, kept from other downloads that haven't written yet.
    func destination(for suggestedFilename: String) -> URL {
        let url = Self.safeDestination(directory: directory, suggestedFilename: suggestedFilename, taken: claimed)
        claimed.insert(url)
        return url
    }

    func updateProgress(_ id: UUID, received: Int64, total: Int64?) {
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].state == .running else { return }
        if received > items[index].bytesReceived || items[index].lastByteAt == nil {
            items[index].lastByteAt = now()
        }
        items[index].bytesReceived = received
        items[index].totalBytes = total
        if let total, total > 0 {
            items[index].progress = min(Double(received) / Double(total), 1)
        } else {
            items[index].progress = 0
        }
        if let speed = meters[id, default: SpeedMeter()].add(received, at: now()) {
            items[index].bytesPerSecond = speed
        }
        notify(coalescing: true)
    }

    private func notify(coalescing: Bool = false) {
        guard coalescing else {
            pendingNotify?.cancel()
            pendingNotify = nil
            lastNotify = .now
            onChange?()
            return
        }
        let due = lastNotify + Self.notifyInterval
        if ContinuousClock.now >= due {
            notify()
        } else if pendingNotify == nil {
            pendingNotify = Task { [weak self] in
                try? await Task.sleep(until: due, clock: .continuous)
                guard !Task.isCancelled else { return }
                self?.pendingNotify = nil
                self?.notify()
            }
        }
    }

    private func finish(_ download: WKDownload, as state: DownloadState, reason: String? = nil) {
        guard let entry = running.removeValue(forKey: ObjectIdentifier(download)) else { return }
        guard questions[ObjectIdentifier(download)] == nil else { return } // gone while its sheet was up, so `settle` cancels
        meters[entry.id] = nil
        resumeData[entry.id] = nil
        guard let index = items.firstIndex(where: { $0.id == entry.id }) else {
            // Failed before any response, so no destination was ever chosen. The row still needs to be there for Retry.
            let name = Self.safeDestination(directory: directory, suggestedFilename: entry.request?.url?.lastPathComponent ?? "").lastPathComponent
            items.append(DownloadItem(id: entry.id, filename: name, destination: directory.appending(path: name), state: .failed, progress: 0,
                                      host: entry.host, failureReason: reason))
            requests[entry.id] = entry.request.map { ($0, entry.confirmed) }
            notify()
            onStart?(name)
            return
        }
        items[index].state = state
        items[index].bytesPerSecond = nil
        if state == .finished {
            items[index].progress = 1
            // The last progress report can still be on its way, so the file says how big it is.
            let size = ((try? FileManager.default.attributesOfItem(atPath: items[index].destination.path))?[.size] as? NSNumber)?.int64Value
            items[index].bytesReceived = size ?? items[index].bytesReceived
            items[index].totalBytes = items[index].bytesReceived
        } else {
            items[index].failureReason = reason
            // A resumed download can fail before it writes anything of its own, so the row's count counts too.
            discardPartialFile(of: items[index], wroteBytes: entry.download.progress.completedUnitCount > 0 || items[index].bytesReceived > 0)
            claimed.remove(items[index].destination)
        }
        notify()
    }

    private func stop(_ key: ObjectIdentifier, for reason: Stopping) {
        guard let download = running[key]?.download else { return }
        running[key]?.stopping = reason
        download.cancel { [weak self] data in self?.stopped(key, resumeData: data) }
    }

    /// WebKit's answer to Pause or Cancel. A download that finished first is already gone, and stays finished.
    private func stopped(_ key: ObjectIdentifier, resumeData data: Data?) {
        guard let entry = running.removeValue(forKey: key), let reason = entry.stopping,
              let index = items.firstIndex(where: { $0.id == entry.id }) else { return }
        meters[entry.id] = nil
        items[index].bytesPerSecond = nil
        switch reason {
        case .pause:
            items[index].state = .paused
            if resumeData[entry.id] == nil { resumeData[entry.id] = data } // nil when the server can't carry on, so Resume starts over
        case .cancel:
            items[index].state = .cancelled
            resumeData[entry.id] = nil
            discardPartialFile(of: items[index], wroteBytes: true)
            claimed.remove(items[index].destination)
        }
        notify()
    }

    /// Only a file this download wrote to. A failure on a path pob doesn't own, such as a dangling symlink, leaves it alone.
    private func discardPartialFile(of item: DownloadItem, wroteBytes: Bool) {
        let path = item.destination.path
        guard wroteBytes, let type = try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType,
              type == .typeRegular else { return }
        try? FileManager.default.removeItem(at: item.destination)
    }

    // MARK: WKDownloadDelegate

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping @MainActor (URL?) -> Void
    ) {
        let id = ObjectIdentifier(download)
        guard let entry = running[id] else { return completionHandler(nil) }
        if entry.confirmed { return begin(download, suggestedFilename: suggestedFilename, completionHandler) }

        // One sheet per page, so a page can't stack them, and a Cancel quiets it for a moment.
        let webView = download.webView.map(ObjectIdentifier.init)
        let busy = webView.map { view in questions.values.contains { $0.webView == view } || now().timeIntervalSince(cancelledAt[view] ?? .distantPast) < Self.pause } ?? false
        guard !busy, let window = download.webView?.window ?? frontWindow?() else {
            running[id] = nil
            return completionHandler(nil)
        }

        let name = Self.safeDestination(directory: directory, suggestedFilename: suggestedFilename).lastPathComponent
        let alert = NSAlert()
        // Server names are untrusted and can be huge. The end stays, because that's where the extension is.
        alert.messageText = "Download \"\(name.count > 80 ? name.prefix(40) + "…" + name.suffix(39) : name)\"?"
        // A blob: or data: address has no host, so the page that made it is the one to name.
        alert.informativeText = (download.originalRequest?.url?.host() ?? download.webView?.url?.host()).map { "From \($0)" } ?? ""
        alert.addButton(withTitle: "Download")
        alert.addButton(withTitle: "Cancel")
        // AppKit never answers a sheet whose window closes under it.
        let windowClosed = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.settle(id, .cancel) }
        }
        questions[id] = Question(download: download, webView: webView, suggestedFilename: suggestedFilename, completion: completionHandler, windowClosed: windowClosed)
        if let alertSeam {
            settle(id, alertSeam(alert))
        } else {
            alert.beginSheetModal(for: window) { [weak self] response in
                MainActor.assumeIsolated { self?.settle(id, response) }
            }
        }
    }

    /// Anything but Download cancels, and only a real Cancel starts the pause: a window that closed answers nobody's question.
    private func settle(_ id: ObjectIdentifier, _ response: NSApplication.ModalResponse) {
        guard let question = questions.removeValue(forKey: id) else { return }
        NotificationCenter.default.removeObserver(question.windowClosed)
        if response == .alertSecondButtonReturn, let webView = question.webView { cancelledAt[webView] = now() }
        guard response == .alertFirstButtonReturn, running[id] != nil else {
            running[id] = nil // before WebKit reports the failure, so `finish` adds no row
            return question.completion(nil)
        }
        begin(question.download, suggestedFilename: question.suggestedFilename, question.completion)
    }

    private func begin(_ download: WKDownload, suggestedFilename: String, _ completionHandler: @MainActor (URL?) -> Void) {
        guard let entry = running[ObjectIdentifier(download)] else { return completionHandler(nil) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            NSLog("pob could not make the downloads folder: \(error)")
            running[ObjectIdentifier(download)] = nil
            return completionHandler(nil)
        }
        // A paused row starting over keeps its row, its name and its place. Its old part is already gone.
        if let index = items.firstIndex(where: { $0.id == entry.id }) {
            return completionHandler(items[index].destination)
        }
        let url = destination(for: suggestedFilename)
        items.append(DownloadItem(id: entry.id, filename: url.lastPathComponent, destination: url, state: .running, progress: 0,
                                  host: entry.host, lastByteAt: now()))
        requests[entry.id] = entry.request.map { ($0, true) }
        notify()
        onStart?(url.lastPathComponent)
        completionHandler(url)
    }

    func downloadDidFinish(_ download: WKDownload) {
        finish(download, as: .finished)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        // Pause and Cancel end in WebKit's answer to them, and a failure on the way there ends them the same way.
        if running[ObjectIdentifier(download)]?.stopping != nil { return stopped(ObjectIdentifier(download), resumeData: resumeData) }
        finish(download, as: .failed, reason: error.localizedDescription)
    }

    // MARK: Names

    /// The name comes from the server, so it can't leave the folder, hold control, line breaking or invisible formatting characters
    /// (a right-to-left override disguises an extension) or be too long for the file system.
    static func safeDestination(directory: URL, suggestedFilename: String, taken: Set<URL> = []) -> URL {
        // Split on scalars: a "/" followed by a combining mark is a single Character that a Character split would keep.
        let kept = suggestedFilename.unicodeScalars.filter {
            ![.control, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) && !$0.properties.isDefaultIgnorableCodePoint
        }
        var name = kept.split { $0 == "/" || $0 == "\\" }.last.map { String(String.UnicodeScalarView($0)) } ?? ""
        if name.isEmpty || name == "." || name == ".." { name = "download" }

        // 255 bytes is the file system's limit. Leave room for " 99999".
        let limit = 249
        var ext = (name as NSString).pathExtension
        if ext.utf8.count > 32 { ext = "" }
        var stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        let suffix = ext.isEmpty ? "" : "." + ext
        // A Character is at least a byte, so this bounds the loop below however long the page's name is.
        stem = String(stem.prefix(limit))
        // URLs hand the name back decomposed, which is longer for accented letters, so measure that.
        func bytes(_ text: String) -> Int { text.decomposedStringWithCanonicalMapping.utf8.count }
        while bytes(stem) + bytes(suffix) > limit { stem.removeLast() }

        var candidate = directory.appending(path: stem + suffix, directoryHint: .notDirectory)
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path) || taken.contains(candidate) {
            candidate = directory.appending(path: "\(stem) \(number)\(suffix)", directoryHint: .notDirectory)
            number += 1
        }
        return candidate
    }
}
