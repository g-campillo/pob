import Foundation
import Network
import Testing
import WebKit
@testable import pob

/// A loopback HTTP server, so downloads run through real WebKit without the internet.
final class LocalServer {
    enum Reply {
        case body(Data, headers: [String: String] = [:])
        /// Promises `length` bytes (none promised when nil), sends `sent`, then stays silent until `dropConnections()`.
        case stall(sent: Data, length: Int?)
        /// Honours Range as resume needs, with the validators WebKit wants before it hands back resume data. Sends from the
        /// asked offset (0 with no Range) up to `stallAt`, then stays silent until `dropConnections()`. With `stallAt` nil or
        /// not past the offset, it sends the rest and closes. A Range past the end gets 416.
        case ranged(Data, stallAt: Int?)
        case redirect(to: String)
        /// Closes the connection with no response.
        case hangUp
        /// An error status with no body and no type, as httpbin answers a cancelled sign-in.
        case status(Int)
    }

    var routes: [String: Reply] = [:]
    /// The raw text of every request, in order.
    private(set) var requests: [String] = []
    private(set) var port: UInt16 = 0
    private var listener: NWListener?
    private var connections: [NWConnection] = []

    func start() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            MainActor.assumeIsolated { self.serve(connection) }
        }
        self.listener = listener
        await withCheckedContinuation { continuation in
            var resumed = false
            listener.stateUpdateHandler = { state in
                MainActor.assumeIsolated {
                    guard case .ready = state, !resumed else { return }
                    resumed = true
                    continuation.resume()
                }
            }
            listener.start(queue: .main)
        }
        port = listener.port?.rawValue ?? 0
    }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

    /// A request header's value, by case-insensitive name.
    static func header(_ name: String, in request: String) -> String? {
        for line in request.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == name.lowercased() { return parts[1].trimmingCharacters(in: .whitespaces) }
        }
        return nil
    }

    func dropConnections() {
        let open = connections
        connections = []
        open.forEach { $0.cancel() }
    }

    /// Each connection is cancelled once, or the network layer logs the second.
    private func close(_ connection: NWConnection) {
        guard let index = connections.firstIndex(where: { $0 === connection }) else { return }
        connections.remove(at: index)
        connection.cancel()
    }

    func stop() {
        dropConnections()
        listener?.cancel()
    }

    private func serve(_ connection: NWConnection) {
        connections.append(connection)
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
            MainActor.assumeIsolated {
                let request = String(decoding: data ?? Data(), as: UTF8.self)
                let path = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                self.requests.append(request)
                self.reply(to: connection, path: path, request: request)
            }
        }
    }

    private func reply(to connection: NWConnection, path: String, request: String) {
        var head = "HTTP/1.1 200 OK\r\nConnection: close\r\n"
        switch routes[path] {
        case .body(let body, let headers)?:
            for (key, value) in headers { head += "\(key): \(value)\r\n" }
            head += "Content-Length: \(body.count)\r\n\r\n"
            connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in
                MainActor.assumeIsolated { self.close(connection) }
            })
        case .redirect(let target)?:
            connection.send(content: Data("HTTP/1.1 302 Found\r\nLocation: \(target)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), completion: .contentProcessed { _ in
                MainActor.assumeIsolated { self.close(connection) }
            })
        case .stall(let sent, let length)?:
            head += "Content-Type: application/octet-stream\r\n"
            if let length { head += "Content-Length: \(length)\r\n" }
            head += "\r\n"
            connection.send(content: Data(head.utf8) + sent, completion: .idempotent)
        case .ranged(let body, let stallAt)?:
            let asked = Self.header("Range", in: request).flatMap { range in
                range.hasPrefix("bytes=") ? Int(range.dropFirst(6).prefix { $0 != "-" }) : nil
            }
            let start = asked ?? 0
            guard start < body.count else {
                connection.send(content: Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(body.count)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), completion: .contentProcessed { _ in
                    MainActor.assumeIsolated { self.close(connection) }
                })
                return
            }
            var answer = asked == nil ? "HTTP/1.1 200 OK\r\n" : "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(start)-\(body.count - 1)/\(body.count)\r\n"
            answer += "Accept-Ranges: bytes\r\nETag: \"pob-test\"\r\nLast-Modified: Mon, 02 Nov 2026 10:00:00 GMT\r\n"
            answer += "Content-Type: application/octet-stream\r\nConnection: close\r\nContent-Length: \(body.count - start)\r\n\r\n"
            if let stallAt, stallAt > start, stallAt < body.count {
                connection.send(content: Data(answer.utf8) + body[start..<stallAt], completion: .idempotent)
            } else {
                connection.send(content: Data(answer.utf8) + body[start...], completion: .contentProcessed { _ in
                    MainActor.assumeIsolated { self.close(connection) }
                })
            }
        case .hangUp?:
            close(connection)
        case .status(let code)?:
            connection.send(content: Data("HTTP/1.1 \(code) Error\r\nContent-Length: 0\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n".utf8), completion: .contentProcessed { _ in
                MainActor.assumeIsolated { self.close(connection) }
            })
        case nil:
            connection.send(content: Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), completion: .contentProcessed { _ in
                MainActor.assumeIsolated { self.close(connection) }
            })
        }
    }
}

/// Never on screen: tests that need a real sheet put it on a window far outside every display.
@MainActor func offscreenWindow() -> NSWindow {
    let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.orderFrontRegardless()
    return window
}

private let stubWindow = NSWindow()

/// The old tests aren't about the question, so they answer Download.
func allowDownloads(_ downloads: Downloads) {
    downloads.frontWindow = { stubWindow }
    downloads.alertSeam = { _ in .alertFirstButtonReturn }
}

/// What the question showed, and what it was answered.
final class Asked {
    var alerts: [NSAlert] = []
    var answer: NSApplication.ModalResponse = .alertFirstButtonReturn
    func install(on downloads: Downloads) {
        downloads.frontWindow = { stubWindow }
        downloads.alertSeam = { [self] alert in
            alerts.append(alert)
            return answer
        }
    }
}

/// Stands in for Downloads when a test watches WebKit itself. It answers with one file and remembers what WebKit said.
final class DownloadRecorder: NSObject, WKDownloadDelegate {
    let destination: URL
    private(set) var askedForDestination = 0
    private(set) var finished = 0
    private(set) var failures: [NSError] = []
    init(destination: URL) { self.destination = destination }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping @MainActor (URL?) -> Void) {
        askedForDestination += 1
        completionHandler(destination)
    }
    func downloadDidFinish(_ download: WKDownload) { finished += 1 }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) { failures.append(error as NSError) }
}

@Suite(.timeLimit(.minutes(1))) struct DownloadsTests {
    func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Longer than `eventually`, because real downloads cross processes.
    func within(seconds: Double = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    func server(_ routes: [String: LocalServer.Reply]) async throws -> LocalServer {
        let server = LocalServer()
        server.routes = routes
        try await server.start()
        return server
    }

    // MARK: Names

    @Test func plainNamesAreKept() throws {
        let folder = try directory()
        #expect(Downloads.safeDestination(directory: folder, suggestedFilename: "report.pdf").lastPathComponent == "report.pdf")
    }
    @Test func existingFilesArentOverwritten() throws {
        let folder = try directory()
        try Data().write(to: folder.appending(path: "report.pdf"))
        #expect(Downloads.safeDestination(directory: folder, suggestedFilename: "report.pdf").lastPathComponent == "report 2.pdf")
    }
    @Test(arguments: ["../../.zshrc", "/etc/passwd", "a/b/c.txt", "..\\..\\x.txt", "../\u{301}evil.txt", "..\u{200D}/x", "/\u{FE0F}x"])
    func namesCantEscapeTheFolder(name: String) throws {
        let folder = try directory()
        let result = Downloads.safeDestination(directory: folder, suggestedFilename: name)
        #expect(result.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL)
    }
    @Test(arguments: ["", ".", "..", "/"])
    func emptyNamesGetADefault(name: String) throws {
        let folder = try directory()
        #expect(Downloads.safeDestination(directory: folder, suggestedFilename: name).lastPathComponent == "download")
    }
    @Test func lineSeparatorsAreStrippedSoANameCantAddALineToTheSheet() throws {
        let folder = try directory()
        let name = Downloads.safeDestination(directory: folder, suggestedFilename: "a.zip\u{2028}From apple.com\u{2029}x").lastPathComponent
        #expect(name == "a.zipFrom apple.comx")
    }
    @Test func controlCharactersAreStripped() throws {
        let folder = try directory()
        let name = Downloads.safeDestination(directory: folder, suggestedFilename: "a\u{0}b\nc\u{7F}.txt").lastPathComponent
        #expect(name == "abc.txt")
    }
    @Test func lookalikeFormattingCharactersAreStripped() throws {
        let folder = try directory()
        let name = Downloads.safeDestination(directory: folder, suggestedFilename: "report\u{202E}fdp.app").lastPathComponent
        #expect(name == "reportfdp.app")
    }
    @Test func hugeNamesDontFreezeTheMainThread() throws {
        let folder = try directory()
        let start = ContinuousClock.now
        let result = Downloads.safeDestination(directory: folder, suggestedFilename: String(repeating: "é", count: 40_000) + ".pdf")
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(result.pathExtension == "pdf")
    }
    @Test func longNamesAreShortenedKeepingTheExtension() throws {
        let folder = try directory()
        for stem in [String(repeating: "a", count: 400), String(repeating: "é", count: 300)] {
            let result = Downloads.safeDestination(directory: folder, suggestedFilename: stem + ".pdf")
            #expect(result.lastPathComponent.utf8.count <= 255)
            #expect(result.pathExtension == "pdf")
            // The real file system accepts it.
            try Data().write(to: result)
            // and a second one still fits once " 2" is added.
            let second = Downloads.safeDestination(directory: folder, suggestedFilename: stem + ".pdf")
            #expect(second.lastPathComponent.utf8.count <= 255)
            try Data().write(to: second)
        }
    }
    @Test func simultaneousDownloadsOfOneNameDontCollide() throws {
        let downloads = Downloads(directory: try directory())
        let first = downloads.destination(for: "report.pdf")
        let second = downloads.destination(for: "report.pdf")
        #expect(first.lastPathComponent == "report.pdf")
        #expect(second.lastPathComponent == "report 2.pdf")
    }

    @Test func respondsToTheDelegateMethodsWebKitCalls() {
        let downloads = Downloads(directory: FileManager.default.temporaryDirectory)
        for selector in [
            "download:decideDestinationUsingResponse:suggestedFilename:completionHandler:",
            "downloadDidFinish:",
            "download:didFailWithError:resumeData:",
        ] {
            #expect(downloads.responds(to: NSSelectorFromString(selector)), "\(selector)")
        }
    }

    // MARK: Speed

    /// A row with no download behind it, for the checks that need no WebKit.
    func row(_ state: DownloadState = .running, received: Int64 = 0, total: Int64? = nil, speed: Double? = nil, lastByteAt: Date? = nil) -> DownloadItem {
        DownloadItem(id: UUID(), filename: "f.bin", destination: URL(filePath: "/tmp/f.bin"), state: state, progress: 0,
                     bytesReceived: received, totalBytes: total, bytesPerSecond: speed, lastByteAt: lastByteAt)
    }

    @Test func oneSampleHasNoSpeed() {
        let t = Date(timeIntervalSince1970: 1_000)
        var meter = SpeedMeter()
        let speed = meter.add(0, at: t)
        #expect(speed == nil)
    }

    @Test func speedIsBytesOverTime() {
        let t = Date(timeIntervalSince1970: 1_000)
        var meter = SpeedMeter()
        _ = meter.add(0, at: t)
        let speed = meter.add(1_000_000, at: t + 1)
        #expect(speed == 1_000_000)
    }

    @Test func onlyTheLastThreeSecondsCount() {
        let t = Date(timeIntervalSince1970: 1_000)
        var meter = SpeedMeter()
        for (second, bytes) in [0, 1_000_000, 2_000_000, 3_000_000, 6_000_000, 9_000_000].enumerated() {
            _ = meter.add(Int64(bytes), at: t + Double(second))
        }
        let speed = meter.add(12_000_000, at: t + 6)
        #expect(speed == 3_000_000)
    }

    @Test func aSlowTrickleStillHasASpeed() {
        let t = Date(timeIntervalSince1970: 1_000)
        var meter = SpeedMeter()
        _ = meter.add(0, at: t)
        let speed = meter.add(1_000, at: t + 10)
        #expect(speed == 100)
    }

    @Test func aSampleAtTheSameMomentReplacesTheLast() {
        let t = Date(timeIntervalSince1970: 1_000)
        var meter = SpeedMeter()
        _ = meter.add(0, at: t)
        let same = meter.add(500, at: t)
        #expect(same == nil)
        let speed = meter.add(1_500, at: t + 1)
        #expect(speed == 1_000)
    }

    @Test func startingOverClearsTheSamples() {
        let t = Date(timeIntervalSince1970: 1_000)
        var meter = SpeedMeter()
        _ = meter.add(0, at: t)
        _ = meter.add(1_000_000, at: t + 1)
        let restarted = meter.add(0, at: t + 2)
        #expect(restarted == nil)
        let speed = meter.add(500_000, at: t + 3)
        #expect(speed == 500_000)
    }

    @Test func secondsLeftNeedsASizeAndASpeed() throws {
        let left = try #require(row(received: 3_200_000, total: 10_500_000, speed: 1_100_000).secondsLeft)
        #expect(abs(left - 7_300_000.0 / 1_100_000) < 0.001)
        #expect(row(received: 3_200_000, total: nil, speed: 1_100_000).secondsLeft == nil)
        #expect(row(received: 3_200_000, total: 10_500_000, speed: nil).secondsLeft == nil)
        #expect(row(received: 3_200_000, total: 10_500_000, speed: 0).secondsLeft == nil)
        #expect(row(received: 2_000, total: 1_000, speed: 100).secondsLeft == 0)
    }

    @Test func isStalledAfterFiveSecondsWithNoNewBytes() {
        let t = Date(timeIntervalSince1970: 1_000)
        let running = row(lastByteAt: t)
        #expect(!running.isStalled(at: t + 4.9))
        #expect(running.isStalled(at: t + 5))
        #expect(running.isStalled(at: t + 60))
        for state in [DownloadState.paused, .finished, .failed, .cancelled] {
            #expect(!row(state, lastByteAt: t).isStalled(at: t + 60), "\(state)")
        }
        #expect(!row(lastByteAt: nil).isStalled(at: t + 60))
    }

    // MARK: Real WebKit

    @Test func startedDownloadLandsInTheFolderWithTheRightBytes() async throws {
        let bytes = Data((0..<5000).map { UInt8($0 % 251) })
        let server = try await server(["/file.bin": .body(bytes, headers: ["Content-Type": "application/octet-stream"])])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        var started: [String] = []
        downloads.onStart = { started.append($0) }

        tab.webView.startDownload(using: URLRequest(url: server.url("/file.bin"))) { downloads.track($0) }

        #expect(await within { downloads.items.first?.state == .finished })
        let item = try #require(downloads.items.first)
        #expect(item.filename == "file.bin")
        #expect(item.progress == 1)
        #expect(item.bytesReceived == 5000)
        #expect(item.totalBytes == 5000)
        #expect(item.host == "127.0.0.1")
        #expect(item.bytesPerSecond == nil)
        #expect(started == ["file.bin"])
        #expect(try Data(contentsOf: item.destination) == bytes)
        #expect(item.destination.deletingLastPathComponent().standardizedFileURL == tab.profile.directory.appending(path: "Downloads").standardizedFileURL)
    }

    @Test func attachmentResponsesDownloadEvenWhenWebKitCouldShowThem() async throws {
        let server = try await server(["/note": .body(Data("hello".utf8), headers: [
            "Content-Type": "text/plain", "Content-Disposition": "attachment; filename=\"note.txt\"",
        ])])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)

        tab.webView.load(URLRequest(url: server.url("/note")))

        #expect(await within { downloads.items.first?.state == .finished })
        let item = try #require(downloads.items.first)
        #expect(item.filename == "note.txt")
        #expect(try String(contentsOf: item.destination, encoding: .utf8) == "hello")
    }

    @Test func plainTextWithoutAttachmentStillShowsInThePage() async throws {
        let server = try await server(["/note": .body(Data("hello".utf8), headers: ["Content-Type": "text/plain"])])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        await finishLoading(tab) { tab.webView.load(URLRequest(url: server.url("/note"))) }
        #expect(tab.profile.downloads.items.isEmpty)
        #expect(tab.webView.url == server.url("/note"))
    }

    /// WebKit can't show an empty answer with no type, and a cancelled sign-in ends in one. Safari shows a blank page.
    @Test func anErrorAnswerWithNothingToShowIsntADownload() async throws {
        let server = try await server(["/secret": .status(401)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let asked = Asked()
        asked.install(on: tab.profile.downloads)
        var finished = false
        tab.onLoadFinished = { finished = true }

        tab.webView.load(URLRequest(url: server.url("/secret")))

        #expect(await within(seconds: 5) { finished || !asked.alerts.isEmpty })
        #expect(finished)
        #expect(asked.alerts.isEmpty)
        #expect(tab.profile.downloads.items.isEmpty)
        #expect(tab.webView.url == server.url("/secret"))
    }

    @Test func downloadAttributeLinkDownloads() async throws {
        let page = #"<a id="l" href="/data.bin" download="chosen.bin">get</a>"#
        let server = try await server([
            "/": .body(Data(page.utf8), headers: ["Content-Type": "text/html"]),
            "/data.bin": .body(Data("payload".utf8), headers: ["Content-Type": "application/octet-stream"]),
        ])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        await finishLoading(tab) { tab.webView.load(URLRequest(url: server.url("/"))) }

        _ = try await tab.webView.evaluateJavaScript("document.getElementById('l').click()")

        #expect(await within { downloads.items.first?.state == .finished })
        let item = try #require(downloads.items.first)
        #expect(item.filename == "chosen.bin")
        #expect(try String(contentsOf: item.destination, encoding: .utf8) == "payload")
    }

    @Test func failedDownloadKeepsItsRowAndRetrySucceeds() async throws {
        let server = try await server(["/f.bin": .stall(sent: Data("part".utf8), length: 1_000_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        tab.webView.startDownload(using: URLRequest(url: server.url("/f.bin"))) { downloads.track($0) }
        #expect(await within { downloads.items.first?.state == .running })

        server.dropConnections()
        #expect(await within { downloads.items.first?.state == .failed })
        let failed = try #require(downloads.items.first)
        #expect(failed.failureReason?.isEmpty == false)
        #expect(failed.bytesPerSecond == nil)

        server.routes["/f.bin"] = .body(Data("whole".utf8), headers: ["Content-Type": "application/octet-stream"])
        downloads.retry(failed.id, in: tab.webView)

        #expect(await within { downloads.items.contains { $0.state == .finished } })
        let done = try #require(downloads.items.first { $0.state == .finished })
        #expect(try String(contentsOf: done.destination, encoding: .utf8) == "whole")
    }

    @Test func progressNotificationsAreCoalesced() async throws {
        let server = try await server(["/slow.bin": .stall(sent: Data("part".utf8), length: 1_000_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        tab.webView.startDownload(using: URLRequest(url: server.url("/slow.bin"))) { downloads.track($0) }
        #expect(await within { downloads.items.first?.state == .running })
        let id = try #require(downloads.items.first?.id)
        var changes = 0
        downloads.onChange = { changes += 1 }

        for step in 1...200 { downloads.updateProgress(id, received: Int64(step) * 1_000, total: 1_000_000) }

        #expect(changes <= 1) // 200 updates in a blink
        // The last value still arrives after the pause, and only a few notifications in all.
        #expect(await within { changes >= 1 })
        try await Task.sleep(for: .milliseconds(600))
        #expect(changes <= 3)
    }

    @Test func downloadFromADeadServerKeepsAFailedRowAndRetryKeepsIt() async throws {
        let dead = try await server([:])
        let url = dead.url("/gone.bin")
        dead.stop()
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        var notices: [String] = []
        downloads.onStart = { notices.append($0) }
        tab.webView.startDownload(using: URLRequest(url: url)) { downloads.track($0) }

        #expect(await within { downloads.items.first?.state == .failed })
        #expect(downloads.items.count == 1)
        #expect(downloads.items.first?.filename == "gone.bin")
        #expect(downloads.items.first?.failureReason?.isEmpty == false)
        #expect(downloads.items.first?.host == "127.0.0.1")
        #expect(notices == ["gone.bin"])

        downloads.retry(try #require(downloads.items.first).id, in: tab.webView)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await within { downloads.items.count == 1 && downloads.items.first?.state == .failed })
        // and it can be retried again, once the server is back
        #expect(downloads.items.count == 1)
    }

    @Test func failedDownloadDeletesItsPartialFileSoRetryKeepsTheName() async throws {
        let server = try await server(["/f.bin": .stall(sent: Data("part".utf8), length: 1_000_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        tab.webView.startDownload(using: URLRequest(url: server.url("/f.bin"))) { downloads.track($0) }
        #expect(await within { downloads.items.first?.state == .running })
        let partial = try #require(downloads.items.first).destination
        #expect(await within { FileManager.default.fileExists(atPath: partial.path) })
        #expect(await within { (downloads.items.first?.progress ?? 0) > 0 })

        server.dropConnections()
        #expect(await within { downloads.items.first?.state == .failed })
        #expect(!FileManager.default.fileExists(atPath: partial.path))

        server.routes["/f.bin"] = .body(Data("whole".utf8), headers: ["Content-Type": "application/octet-stream"])
        downloads.retry(try #require(downloads.items.first).id, in: tab.webView)
        #expect(await within { downloads.items.contains { $0.state == .finished } })
        #expect(downloads.items.first { $0.state == .finished }?.filename == "f.bin")
    }

    @Test func progressComesThroughTheRealObservation() async throws {
        let server = try await server(["/half.bin": .stall(sent: Data(count: 500), length: 1000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        tab.webView.startDownload(using: URLRequest(url: server.url("/half.bin"))) { downloads.track($0) }
        #expect(await within { abs((downloads.items.first?.progress ?? 0) - 0.5) < 0.01 })
        #expect(await within { downloads.items.first?.bytesReceived == 500 })
        #expect(downloads.items.first?.totalBytes == 1000)
    }

    @Test func speedAndTimeLeftFollowTheInjectedClock() async throws {
        let server = try await server(["/s.bin": .stall(sent: Data(count: 100_000), length: 1_000_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        var clock = Date(timeIntervalSince1970: 1_000)
        downloads.now = { clock }
        tab.webView.startDownload(using: URLRequest(url: server.url("/s.bin"))) { downloads.track($0) }

        #expect(await within { downloads.items.first?.bytesReceived == 100_000 })
        let first = try #require(downloads.items.first)
        #expect(first.bytesPerSecond == nil) // every report so far came at one moment
        #expect(first.totalBytes == 1_000_000)

        clock += 1
        downloads.updateProgress(first.id, received: 200_000, total: 1_000_000)
        let item = try #require(downloads.items.first)
        #expect(item.bytesPerSecond == 100_000)
        #expect(item.secondsLeft == 8)
        #expect(item.progress == 0.2)
    }

    @Test func aDownloadWithNoNewBytesStallsOnTheInjectedClock() async throws {
        let server = try await server(["/s.bin": .stall(sent: Data(count: 100_000), length: 1_000_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        var clock = Date(timeIntervalSince1970: 1_000)
        downloads.now = { clock }
        tab.webView.startDownload(using: URLRequest(url: server.url("/s.bin"))) { downloads.track($0) }

        #expect(await within { downloads.items.first?.bytesReceived == 100_000 })
        let first = try #require(downloads.items.first)
        #expect(first.lastByteAt == clock)
        #expect(!first.isStalled(at: clock))

        clock += 5
        #expect(downloads.items[0].isStalled(at: clock))
        downloads.updateProgress(first.id, received: 100_000, total: 1_000_000)
        #expect(downloads.items[0].isStalled(at: clock))
        downloads.updateProgress(first.id, received: 150_000, total: 1_000_000)
        #expect(downloads.items[0].lastByteAt == clock)
        #expect(!downloads.items[0].isStalled(at: clock))
    }

    @Test func aDownloadWithNoLengthStillCountsItsBytes() async throws {
        let server = try await server(["/n.bin": .stall(sent: Data(count: 40_000), length: nil)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        tab.webView.startDownload(using: URLRequest(url: server.url("/n.bin"))) { downloads.track($0) }

        #expect(await within { downloads.items.first?.bytesReceived == 40_000 })
        let item = try #require(downloads.items.first)
        #expect(item.totalBytes == nil)
        #expect(item.progress == 0) // so the bar stays indeterminate
    }

    @Test func attachmentFromAPopupClosesThePopupAndReturnsToTheOpener() async throws {
        let server = try await server(["/a.bin": .body(Data("a".utf8), headers: ["Content-Disposition": "attachment; filename=a.bin"])])
        defer { server.stop() }
        let tabs = TabManager(profile: .temporary(), keepsSpare: false)
        let opener = tabs.newTab(nil, activate: true)
        allowDownloads(opener.profile.downloads)
        let popup = try #require(opener.onCreatePopup?(opener.webView.configuration))
        #expect(tabs.activeTab?.webView === popup)

        popup.load(URLRequest(url: server.url("/a.bin")))

        #expect(await within { opener.profile.downloads.items.first?.state == .finished })
        #expect(await within { tabs.activeTab === opener })
        #expect(tabs.list.records.count == 1)
    }

    // MARK: What WebKit does

    // Pause, resume and cancel lean on these. A failure means WebKit changed: read the facts in the plan before changing pob.

    /// 100 000 bytes that differ along their length, so a hole or an overlap shows.
    static let payload = Data((0..<100_000).map { UInt8($0 % 251) })

    func fileSize(_ url: URL) -> Int64? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value
    }

    /// Starts a download straight into the recorder's file, and hands it back once its count reaches bytes.
    func start(_ url: URL, in webView: WKWebView, _ recorder: DownloadRecorder, until bytes: Int64) async throws -> WKDownload {
        var started: WKDownload?
        webView.startDownload(using: URLRequest(url: url)) { $0.delegate = recorder; started = $0 }
        #expect(await within { started?.progress.completedUnitCount == bytes })
        return try #require(started)
    }

    /// The data WebKit hands back for a cancel.
    func cancel(_ download: WKDownload) async -> Data? {
        await withCheckedContinuation { continuation in download.cancel { continuation.resume(returning: $0) } }
    }

    /// Resumes into the recorder. Hands back the new download, and its count when WebKit handed it over.
    func resume(_ data: Data, in webView: WKWebView, _ recorder: DownloadRecorder) async throws -> (download: WKDownload, countAtStart: Int64) {
        var resumed: (WKDownload, Int64)?
        webView.resumeDownload(fromResumeData: data) { $0.delegate = recorder; resumed = ($0, $0.progress.completedUnitCount) }
        #expect(await within { resumed != nil })
        let (download, count) = try #require(resumed)
        return (download, count)
    }

    @Test func webKitCancelHandsBackResumeDataAndLeavesThePartialFile() async throws {
        let server = try await server(["/r.bin": .ranged(Self.payload, stallAt: 40_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let recorder = DownloadRecorder(destination: try directory().appending(path: "r.bin"))
        let download = try await start(server.url("/r.bin"), in: tab.webView, recorder, until: 40_000)
        #expect(download.progress.totalUnitCount == 100_000)
        #expect(fileSize(recorder.destination) == 40_000)

        #expect(await cancel(download) != nil)

        try await Task.sleep(for: .milliseconds(500))
        #expect(fileSize(recorder.destination) == 40_000)
        #expect(recorder.failures.isEmpty)
        #expect(recorder.finished == 0)
    }

    @Test func webKitHasNoResumeDataWithoutRangeSupportAndStillLeavesThePartialFile() async throws {
        let server = try await server(["/r.bin": .stall(sent: Self.payload.prefix(40_000), length: 100_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let recorder = DownloadRecorder(destination: try directory().appending(path: "r.bin"))
        let download = try await start(server.url("/r.bin"), in: tab.webView, recorder, until: 40_000)

        #expect(await cancel(download) == nil)

        try await Task.sleep(for: .milliseconds(500))
        #expect(fileSize(recorder.destination) == 40_000)
        #expect(recorder.failures.isEmpty)
    }

    @Test func webKitResumesIntoTheSameFileWithoutAskingWhere() async throws {
        let server = try await server(["/r.bin": .ranged(Self.payload, stallAt: 40_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let recorder = DownloadRecorder(destination: try directory().appending(path: "r.bin"))
        let download = try await start(server.url("/r.bin"), in: tab.webView, recorder, until: 40_000)
        let data = try #require(await cancel(download))

        // The route still stalls at 40 000, which isn't past the offset, so the rest is sent.
        let resumed = try await resume(data, in: tab.webView, recorder)

        #expect(await within { recorder.finished == 1 })
        #expect(recorder.askedForDestination == 1)
        #expect(try Data(contentsOf: recorder.destination) == Self.payload)
        #expect(server.requests.dropFirst().contains { LocalServer.header("Range", in: $0) == "bytes=40000-" })
        #expect(resumed.download.originalRequest == nil)
        #expect(resumed.download.webView === tab.webView)
    }

    @Test func aResumedDownloadCountsFromZeroAndThenFromTheStartOfTheFile() async throws {
        let server = try await server(["/r.bin": .ranged(Self.payload, stallAt: 40_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let recorder = DownloadRecorder(destination: try directory().appending(path: "r.bin"))
        let download = try await start(server.url("/r.bin"), in: tab.webView, recorder, until: 40_000)
        let data = try #require(await cancel(download))
        server.routes["/r.bin"] = .ranged(Self.payload, stallAt: 70_000)

        let resumed = try await resume(data, in: tab.webView, recorder)

        #expect(resumed.countAtStart == 0)
        #expect(await within { resumed.download.progress.completedUnitCount == 70_000 })
        #expect(resumed.download.progress.totalUnitCount == 100_000)
        #expect(fileSize(recorder.destination) == 70_000)
    }

    @Test func webKitCountsTheBytesOfADownloadWithNoLengthButNoFraction() async throws {
        let server = try await server(["/r.bin": .stall(sent: Data(count: 40_000), length: nil)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let recorder = DownloadRecorder(destination: try directory().appending(path: "r.bin"))

        let download = try await start(server.url("/r.bin"), in: tab.webView, recorder, until: 40_000)

        #expect(download.progress.totalUnitCount < 0)
        #expect(download.progress.fractionCompleted == 0)
    }

    @Test func aResumeThatCantReachTheServerFailsWithoutAskingAndLeavesThePartialFile() async throws {
        let server = try await server(["/r.bin": .ranged(Self.payload, stallAt: 40_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let recorder = DownloadRecorder(destination: try directory().appending(path: "r.bin"))
        let download = try await start(server.url("/r.bin"), in: tab.webView, recorder, until: 40_000)
        let data = try #require(await cancel(download))
        server.routes["/r.bin"] = .hangUp

        let resumed = try await resume(data, in: tab.webView, recorder)

        #expect(await within { recorder.failures.count == 1 })
        #expect(recorder.failures.first?.domain == NSURLErrorDomain)
        #expect(recorder.askedForDestination == 1)
        #expect(fileSize(recorder.destination) == 40_000)
        #expect(resumed.download.progress.completedUnitCount == 0)
    }

    @Test func pausingAResumedDownloadHandsBackDataThatAsksForTheWrongBytes() async throws {
        let server = try await server(["/r.bin": .ranged(Self.payload, stallAt: 40_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let recorder = DownloadRecorder(destination: try directory().appending(path: "r.bin"))
        let download = try await start(server.url("/r.bin"), in: tab.webView, recorder, until: 40_000)
        let first = try #require(await cancel(download))
        server.routes["/r.bin"] = .ranged(Self.payload, stallAt: 70_000)
        let resumed = try await resume(first, in: tab.webView, recorder)
        #expect(await within { resumed.download.progress.completedUnitCount == 70_000 })
        let second = try #require(await cancel(resumed.download))
        server.routes["/r.bin"] = .ranged(Self.payload, stallAt: nil)
        let asked = server.requests.count

        _ = try await resume(second, in: tab.webView, recorder)

        // The first 40 000 bytes are counted twice. The server answers 416, and what WebKit does next isn't pinned.
        try #require(await within { server.requests.count > asked })
        #expect(LocalServer.header("Range", in: server.requests[asked]) == "bytes=110000-")
    }

    @Test func theFirstPausesDataCarriesOnFromTheFilesSize() async throws {
        let server = try await server(["/r.bin": .ranged(Self.payload, stallAt: 40_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let recorder = DownloadRecorder(destination: try directory().appending(path: "r.bin"))
        let download = try await start(server.url("/r.bin"), in: tab.webView, recorder, until: 40_000)
        let first = try #require(await cancel(download))
        server.routes["/r.bin"] = .ranged(Self.payload, stallAt: 70_000)
        let resumed = try await resume(first, in: tab.webView, recorder)
        #expect(await within { resumed.download.progress.completedUnitCount == 70_000 })
        _ = await cancel(resumed.download)
        server.routes["/r.bin"] = .ranged(Self.payload, stallAt: nil)

        _ = try await resume(first, in: tab.webView, recorder)

        #expect(await within { recorder.finished == 1 })
        #expect(server.requests.last.flatMap { LocalServer.header("Range", in: $0) } == "bytes=70000-")
        #expect(try Data(contentsOf: recorder.destination) == Self.payload)
        #expect(recorder.askedForDestination == 1)
    }

    @Test func resumingWhenThePartialFileIsGoneStartsOver() async throws {
        let server = try await server(["/r.bin": .ranged(Self.payload, stallAt: 40_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let recorder = DownloadRecorder(destination: try directory().appending(path: "r.bin"))
        let download = try await start(server.url("/r.bin"), in: tab.webView, recorder, until: 40_000)
        let data = try #require(await cancel(download))
        try FileManager.default.removeItem(at: recorder.destination)
        let asked = server.requests.count

        _ = try await resume(data, in: tab.webView, recorder)

        // With no Range, the route sends 40 000 bytes and stalls.
        try #require(await within { server.requests.count > asked })
        #expect(LocalServer.header("Range", in: server.requests[asked]) == nil)
        #expect(await within { fileSize(recorder.destination) == 40_000 })
    }

    // MARK: Asking first

    static let binary = ["Content-Type": "application/octet-stream"]

    @Test func theSheetNamesTheCleanedFileAndTheHost() async throws {
        let long = String(repeating: "a", count: 150)
        let server = try await server([
            "/hostile": .body(Data("x".utf8), headers: ["Content-Disposition": "attachment; filename*=UTF-8''report%E2%80%AEfdp.app"]),
            "/\(long).pdf": .body(Data("x".utf8), headers: Self.binary),
        ])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let asked = Asked()
        asked.install(on: tab.profile.downloads)

        tab.webView.load(URLRequest(url: server.url("/hostile")))
        #expect(await within { asked.alerts.count == 1 })
        let hostile = try #require(asked.alerts.first)
        #expect(hostile.messageText == "Download \"reportfdp.app\"?")
        #expect(hostile.informativeText == "From 127.0.0.1")
        #expect(hostile.buttons.map(\.title) == ["Download", "Cancel"])
        #expect(hostile.buttons.first?.keyEquivalent == "\r")

        tab.webView.startDownload(using: URLRequest(url: server.url("/\(long).pdf"))) { tab.profile.downloads.track($0) }
        #expect(await within { asked.alerts.count == 2 })
        let name = try #require(asked.alerts.last?.messageText.split(separator: "\"").dropFirst().first)
        #expect(name.count <= 81 && name.hasSuffix(".pdf") && name.contains("…"))
    }

    @Test func answeringDownloadContinuesWithARowANoticeAndTheBytes() async throws {
        let server = try await server(["/file.bin": .body(Data("real bytes".utf8), headers: Self.binary)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        let asked = Asked()
        asked.install(on: downloads)
        var notices: [String] = []
        downloads.onStart = { notices.append($0) }

        tab.webView.startDownload(using: URLRequest(url: server.url("/file.bin"))) { downloads.track($0) }

        #expect(await within { downloads.items.first?.state == .finished })
        #expect(asked.alerts.count == 1)
        #expect(notices == ["file.bin"])
        #expect(try String(contentsOf: try #require(downloads.items.first).destination, encoding: .utf8) == "real bytes")
    }

    @Test func cancelLeavesNoFileRowNoticeOrClaimedName() async throws {
        let server = try await server(["/file.bin": .body(Data("x".utf8), headers: Self.binary)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        let asked = Asked()
        asked.answer = .alertSecondButtonReturn
        asked.install(on: downloads)
        var notices: [String] = []
        downloads.onStart = { notices.append($0) }

        tab.webView.startDownload(using: URLRequest(url: server.url("/file.bin"))) { downloads.track($0) }
        #expect(await within { asked.alerts.count == 1 })
        try await Task.sleep(for: .milliseconds(400)) // the failure WebKit reports afterward must add nothing

        #expect(downloads.items.isEmpty)
        #expect(notices.isEmpty)
        #expect(downloads.destination(for: "file.bin").lastPathComponent == "file.bin")
        #expect(!FileManager.default.fileExists(atPath: tab.profile.directory.appending(path: "Downloads/file.bin").path))
    }

    @Test func noWindowAtAllShowsNothingAndAddsNoRow() async throws {
        let server = try await server(["/file.bin": .body(Data("x".utf8), headers: Self.binary)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        var shown = 0
        downloads.alertSeam = { _ in shown += 1; return .alertFirstButtonReturn }
        downloads.frontWindow = { nil }
        var notices: [String] = []
        downloads.onStart = { notices.append($0) }

        tab.webView.startDownload(using: URLRequest(url: server.url("/file.bin"))) { downloads.track($0) }
        try await Task.sleep(for: .milliseconds(800))

        #expect(shown == 0)
        #expect(downloads.items.isEmpty)
        #expect(notices.isEmpty)
    }

    @Test func aBackgroundTabsDownloadAsksOnTheFrontWindow() async throws {
        let server = try await server(["/file.bin": .body(Data("x".utf8), headers: Self.binary)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        #expect(tab.webView.window == nil)
        let downloads = tab.profile.downloads
        let asked = Asked()
        asked.install(on: downloads)
        var consulted = 0
        let front = downloads.frontWindow
        downloads.frontWindow = { consulted += 1; return front?() }

        tab.webView.startDownload(using: URLRequest(url: server.url("/file.bin"))) { downloads.track($0) }

        #expect(await within { downloads.items.first?.state == .finished })
        #expect(consulted == 1)
        #expect(asked.alerts.count == 1)
    }

    @Test func retryDoesntAskAgain() async throws {
        let server = try await server(["/f.bin": .stall(sent: Data("part".utf8), length: 1_000_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        let asked = Asked()
        asked.install(on: downloads)
        tab.webView.startDownload(using: URLRequest(url: server.url("/f.bin"))) { downloads.track($0) }
        #expect(await within { downloads.items.first?.state == .running })
        server.dropConnections()
        #expect(await within { downloads.items.first?.state == .failed })
        server.routes["/f.bin"] = .body(Data("whole".utf8), headers: Self.binary)

        downloads.retry(try #require(downloads.items.first).id, in: tab.webView)

        #expect(await within { downloads.items.contains { $0.state == .finished } })
        #expect(asked.alerts.count == 1)
    }

    @Test func aSecondDownloadFromThePageWhileItsSheetIsUpIsDroppedAndTheFirstStillWorks() async throws {
        let server = try await server(["/a.bin": .body(Data("a".utf8), headers: Self.binary), "/b.bin": .body(Data("b".utf8), headers: Self.binary)])
        defer { server.stop() }
        let window = offscreenWindow()
        defer { window.close() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        downloads.frontWindow = { window }
        tab.webView.startDownload(using: URLRequest(url: server.url("/a.bin"))) { downloads.track($0) }
        #expect(await within { window.attachedSheet != nil })

        tab.webView.startDownload(using: URLRequest(url: server.url("/b.bin"))) { downloads.track($0) }
        try await Task.sleep(for: .milliseconds(800))
        #expect(window.sheets.count == 1) // nothing stacked behind the first
        #expect(downloads.items.isEmpty)

        window.endSheet(try #require(window.attachedSheet), returnCode: .alertFirstButtonReturn)
        #expect(await within { downloads.items.first?.state == .finished })
        #expect(downloads.items.map(\.filename) == ["a.bin"])
    }

    @Test func afterCancelThePagesDownloadsAreDroppedFor3SecondsAndOtherPagesAreNotAffected() async throws {
        let server = try await server(["/file.bin": .body(Data("x".utf8), headers: Self.binary)])
        defer { server.stop() }
        let profile = Profile.temporary()
        let tab = Tab(profile: profile), other = Tab(profile: profile)
        let downloads = profile.downloads
        let asked = Asked()
        asked.answer = .alertSecondButtonReturn
        asked.install(on: downloads)
        var clock = Date(timeIntervalSince1970: 1_000)
        downloads.now = { clock }
        func request(_ tab: Tab) { tab.webView.startDownload(using: URLRequest(url: server.url("/file.bin"))) { downloads.track($0) } }

        request(tab)
        #expect(await within { asked.alerts.count == 1 })

        clock += 2.9
        request(tab)
        try await Task.sleep(for: .milliseconds(800))
        #expect(asked.alerts.count == 1) // dropped without asking

        request(other)
        #expect(await within { asked.alerts.count == 2 }) // another page still asks

        clock += 0.2
        request(tab)
        #expect(await within { asked.alerts.count == 3 }) // past the pause, it asks again
        #expect(downloads.items.isEmpty)
    }

    @Test func aWindowWithNoAnswerGivenDoesntStartThePause() async throws {
        let server = try await server(["/file.bin": .body(Data("x".utf8), headers: Self.binary)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        let asked = Asked()
        asked.answer = .cancel // what a window that can't show it answers
        asked.install(on: downloads)

        tab.webView.startDownload(using: URLRequest(url: server.url("/file.bin"))) { downloads.track($0) }
        #expect(await within { asked.alerts.count == 1 })
        try await Task.sleep(for: .milliseconds(400))
        tab.webView.startDownload(using: URLRequest(url: server.url("/file.bin"))) { downloads.track($0) }

        #expect(await within { asked.alerts.count == 2 })
    }

    @Test func closingTheWindowUnderTheSheetAnswersCancelSoNothingHangs() async throws {
        let server = try await server(["/file.bin": .body(Data("x".utf8), headers: Self.binary)])
        defer { server.stop() }
        let window = offscreenWindow()
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        downloads.frontWindow = { window }
        tab.webView.startDownload(using: URLRequest(url: server.url("/file.bin"))) { downloads.track($0) }
        #expect(await within { window.attachedSheet != nil })

        window.close()
        try await Task.sleep(for: .milliseconds(400))
        #expect(downloads.items.isEmpty)

        // The page's pending question was settled, so its next download asks on a new window.
        let next = offscreenWindow()
        defer { next.close() }
        downloads.frontWindow = { next }
        tab.webView.startDownload(using: URLRequest(url: server.url("/file.bin"))) { downloads.track($0) }
        #expect(await within { next.attachedSheet != nil })
        next.endSheet(try #require(next.attachedSheet), returnCode: .alertSecondButtonReturn)
    }

    @Test func aWindowAlreadyShowingASheetQueuesTheSecondOneAndBothAnswerOnce() async throws {
        let server = try await server(["/a.bin": .body(Data("a".utf8), headers: Self.binary), "/b.bin": .body(Data("b".utf8), headers: Self.binary)])
        defer { server.stop() }
        let window = offscreenWindow()
        defer { window.close() }
        let profile = Profile.temporary()
        let first = Tab(profile: profile), second = Tab(profile: profile) // two pages, so neither drops the other
        let downloads = profile.downloads
        downloads.frontWindow = { window }
        first.webView.startDownload(using: URLRequest(url: server.url("/a.bin"))) { downloads.track($0) }
        #expect(await within { window.attachedSheet != nil })
        second.webView.startDownload(using: URLRequest(url: server.url("/b.bin"))) { downloads.track($0) }
        #expect(await within { window.sheets.count == 2 })

        window.endSheet(try #require(window.attachedSheet), returnCode: .alertFirstButtonReturn)
        #expect(await within { downloads.items.count == 1 && downloads.items[0].state == .finished })
        #expect(await within { window.sheets.count == 1 && window.attachedSheet != nil })
        window.endSheet(try #require(window.attachedSheet), returnCode: .alertFirstButtonReturn)
        #expect(await within { downloads.items.count == 2 && downloads.items.allSatisfy { $0.state == .finished } })
        #expect(Set(downloads.items.map(\.filename)) == ["a.bin", "b.bin"])
    }

    @Test func attachmentAndTargetBlankAttachmentAndDownloadLinkAllAsk() async throws {
        let page = #"""
        <a id="d" href="/data.bin" download="chosen.bin">d</a>
        <a id="b" href="/att" target="_blank">b</a>
        """#
        let server = try await server([
            "/": .body(Data(page.utf8), headers: ["Content-Type": "text/html"]),
            "/data.bin": .body(Data("x".utf8), headers: Self.binary),
            "/att": .body(Data("hello".utf8), headers: ["Content-Type": "text/plain", "Content-Disposition": "attachment; filename=\"att.txt\""]),
        ])
        defer { server.stop() }
        let tabs = TabManager(profile: .temporary(), keepsSpare: false)
        let tab = tabs.newTab(nil, activate: true)
        let downloads = tab.profile.downloads
        let asked = Asked()
        asked.answer = .alertSecondButtonReturn
        asked.install(on: downloads)
        var clock = Date(timeIntervalSince1970: 1_000)
        downloads.now = { clock }
        await finishLoading(tab) { tab.webView.load(URLRequest(url: server.url("/"))) }

        _ = try await tab.webView.evaluateJavaScript("document.getElementById('d').click()")
        #expect(await within { asked.alerts.count == 1 })
        #expect(asked.alerts.first?.messageText == "Download \"chosen.bin\"?")

        clock += 4
        _ = try await tab.webView.evaluateJavaScript("document.getElementById('b').click()")
        #expect(await within { asked.alerts.count == 2 })
        #expect(asked.alerts.last?.messageText == "Download \"att.txt\"?")

        clock += 4
        tab.webView.load(URLRequest(url: server.url("/att")))
        #expect(await within { asked.alerts.count == 3 })
        #expect(downloads.items.isEmpty)
    }

    @Test func aRowMadeWithoutAQuestionStillAsksOnRetry() async throws {
        let server = try await server(["/hang.bin": .hangUp])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        let asked = Asked()
        asked.install(on: downloads)
        tab.webView.startDownload(using: URLRequest(url: server.url("/hang.bin"))) { downloads.track($0) }
        #expect(await within { downloads.items.first?.state == .failed }) // the row stays, and it was never asked about
        #expect(asked.alerts.isEmpty)
        server.routes["/hang.bin"] = .body(Data("whole".utf8), headers: Self.binary)

        downloads.retry(try #require(downloads.items.first).id, in: tab.webView)

        #expect(await within { downloads.items.contains { $0.state == .finished } })
        #expect(asked.alerts.count == 1)
    }

    @Test func aScriptStartedDownloadWithNoClickAsks() async throws {
        let page = #"<body><script>var a=document.createElement('a');a.href='/data.bin';a.download='x.bin';document.body.appendChild(a);a.click();</script></body>"#
        let server = try await server([
            "/": .body(Data(page.utf8), headers: ["Content-Type": "text/html"]),
            "/data.bin": .body(Data("x".utf8), headers: Self.binary),
        ])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let asked = Asked()
        asked.answer = .alertSecondButtonReturn
        asked.install(on: tab.profile.downloads)

        tab.webView.load(URLRequest(url: server.url("/")))

        #expect(await within { asked.alerts.count == 1 })
        #expect(asked.alerts.first?.messageText == "Download \"x.bin\"?")
    }

    // MARK: Pause, resume and cancel

    /// Starts a download of url through the tab's Downloads, and hands back its row's id once it has a row.
    func startTracked(_ url: URL, in tab: Tab) async throws -> UUID {
        tab.webView.startDownload(using: URLRequest(url: url)) { tab.profile.downloads.track($0) }
        #expect(await within { !tab.profile.downloads.items.isEmpty })
        return try #require(tab.profile.downloads.items.first?.id)
    }

    @Test func pauseThenResumeFinishesWithTheRightBytesInTheSameRow() async throws {
        let server = try await server(["/r.bin": .ranged(Self.payload, stallAt: 40_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        let asked = Asked()
        asked.install(on: downloads)
        var notices: [String] = []
        downloads.onStart = { notices.append($0) }
        let id = try await startTracked(server.url("/r.bin"), in: tab)
        #expect(await within { downloads.items.first?.bytesReceived == 40_000 })

        downloads.pause(id)
        #expect(await within { downloads.items.first?.state == .paused })
        try await Task.sleep(for: .milliseconds(300))
        #expect(downloads.items.count == 1)
        let paused = try #require(downloads.items.first)
        #expect(paused.state == .paused)
        #expect(FileManager.default.fileExists(atPath: paused.destination.path))
        #expect(paused.bytesReceived == 40_000)
        #expect(paused.bytesPerSecond == nil)

        var counts: [Int64?] = []
        downloads.onChange = { counts.append(downloads.items.first?.bytesReceived) }
        downloads.resume(id, in: tab.webView)
        #expect(await within { downloads.items.first?.state == .finished })

        #expect(downloads.items.count == 1)
        let done = try #require(downloads.items.first)
        #expect(done.id == id)
        #expect(try Data(contentsOf: done.destination) == Self.payload)
        #expect(done.bytesReceived == 100_000)
        #expect(done.totalBytes == 100_000)
        #expect(server.requests.contains { LocalServer.header("Range", in: $0) == "bytes=40000-" })
        #expect(asked.alerts.count == 1)
        #expect(notices == ["r.bin"])
        #expect(!counts.isEmpty)
        #expect(counts.allSatisfy { ($0 ?? 0) >= 40_000 }, "\(counts)") // the count never drops back while it carries on
    }

    @Test func pausingTwiceStillResumesWithTheRightBytes() async throws {
        let server = try await server(["/r.bin": .ranged(Self.payload, stallAt: 40_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        let id = try await startTracked(server.url("/r.bin"), in: tab)
        #expect(await within { downloads.items.first?.bytesReceived == 40_000 })
        downloads.pause(id)
        #expect(await within { downloads.items.first?.state == .paused })

        server.routes["/r.bin"] = .ranged(Self.payload, stallAt: 70_000)
        downloads.resume(id, in: tab.webView)
        #expect(await within { downloads.items.first?.bytesReceived == 70_000 })
        downloads.pause(id)
        #expect(await within { downloads.items.first?.state == .paused })
        server.routes["/r.bin"] = .ranged(Self.payload, stallAt: nil)
        downloads.resume(id, in: tab.webView)
        #expect(await within { downloads.items.first?.state == .finished })

        let item = try #require(downloads.items.first)
        #expect(try Data(contentsOf: item.destination) == Self.payload)
        #expect(server.requests.compactMap { LocalServer.header("Range", in: $0) } == ["bytes=40000-", "bytes=70000-"])
    }

    @Test func resumeStartsOverInTheSameRowWhenTheServerCantCarryOn() async throws {
        let server = try await server(["/f.bin": .stall(sent: Data("part".utf8), length: 1_000_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        let asked = Asked()
        asked.install(on: downloads)
        let id = try await startTracked(server.url("/f.bin"), in: tab)
        #expect(await within { (downloads.items.first?.bytesReceived ?? 0) > 0 })
        downloads.pause(id)
        #expect(await within { downloads.items.first?.state == .paused })

        server.routes["/f.bin"] = .body(Data("whole".utf8), headers: Self.binary)
        downloads.resume(id, in: tab.webView)
        #expect(await within { downloads.items.first?.state == .finished })

        #expect(downloads.items.count == 1)
        let item = try #require(downloads.items.first)
        #expect(item.id == id)
        #expect(item.filename == "f.bin")
        #expect(try String(contentsOf: item.destination, encoding: .utf8) == "whole")
        #expect(asked.alerts.count == 1)
        #expect(!FileManager.default.fileExists(atPath: item.destination.deletingLastPathComponent().appending(path: "f 2.bin").path))
    }

    @Test func cancelDeletesThePartialFileAndLeavesOneCancelledRow() async throws {
        let server = try await server(["/f.bin": .stall(sent: Data("part".utf8), length: 1_000_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        var notices: [String] = []
        downloads.onStart = { notices.append($0) }
        let id = try await startTracked(server.url("/f.bin"), in: tab)
        let partial = try #require(downloads.items.first).destination
        #expect(await within { FileManager.default.fileExists(atPath: partial.path) })

        downloads.cancel(id)
        #expect(await within { downloads.items.first?.state == .cancelled })
        #expect(!FileManager.default.fileExists(atPath: partial.path))

        try await Task.sleep(for: .milliseconds(300))
        #expect(downloads.items.count == 1)
        #expect(downloads.items.first?.state == .cancelled)
        #expect(notices == ["f.bin"])
        #expect(downloads.destination(for: "f.bin").lastPathComponent == "f.bin") // the name was released
    }

    @Test func cancellingAPausedDownloadDeletesItsPartialFile() async throws {
        let server = try await server(["/r.bin": .ranged(Self.payload, stallAt: 40_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        let id = try await startTracked(server.url("/r.bin"), in: tab)
        #expect(await within { downloads.items.first?.bytesReceived == 40_000 })
        downloads.pause(id)
        #expect(await within { downloads.items.first?.state == .paused })
        let partial = try #require(downloads.items.first).destination
        #expect(FileManager.default.fileExists(atPath: partial.path))

        downloads.cancel(id)
        #expect(downloads.items.first?.state == .cancelled)
        #expect(!FileManager.default.fileExists(atPath: partial.path))

        let asked = server.requests.count
        downloads.resume(id, in: tab.webView)
        try await Task.sleep(for: .milliseconds(300))
        #expect(downloads.items.first?.state == .cancelled)
        #expect(server.requests.count == asked)
    }

    @Test func cancelWhileThePauseIsOnItsWayWins() async throws {
        let server = try await server(["/r.bin": .ranged(Self.payload, stallAt: 40_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        let id = try await startTracked(server.url("/r.bin"), in: tab)
        #expect(await within { downloads.items.first?.bytesReceived == 40_000 })
        let partial = try #require(downloads.items.first).destination

        downloads.pause(id)
        downloads.cancel(id)
        #expect(await within { downloads.items.first?.state == .cancelled })
        #expect(!FileManager.default.fileExists(atPath: partial.path))

        try await Task.sleep(for: .milliseconds(300))
        #expect(downloads.items.first?.state == .cancelled)
    }

    @Test func retryFromCancelledStartsAgain() async throws {
        let server = try await server(["/f.bin": .stall(sent: Data("part".utf8), length: 1_000_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        let asked = Asked()
        asked.install(on: downloads)
        let id = try await startTracked(server.url("/f.bin"), in: tab)
        downloads.cancel(id)
        #expect(await within { downloads.items.first?.state == .cancelled })

        server.routes["/f.bin"] = .body(Data("whole".utf8), headers: Self.binary)
        downloads.retry(id, in: tab.webView)

        #expect(await within { downloads.items.contains { $0.state == .finished } })
        let done = try #require(downloads.items.first { $0.state == .finished })
        #expect(done.filename == "f.bin")
        #expect(try String(contentsOf: done.destination, encoding: .utf8) == "whole")
        #expect(asked.alerts.count == 1)
    }

    @Test func aResumeThatFailsLeavesAFailedRowAndRetryWorks() async throws {
        let server = try await server(["/r.bin": .ranged(Self.payload, stallAt: 40_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        let id = try await startTracked(server.url("/r.bin"), in: tab)
        #expect(await within { downloads.items.first?.bytesReceived == 40_000 })
        downloads.pause(id)
        #expect(await within { downloads.items.first?.state == .paused })
        let partial = try #require(downloads.items.first).destination

        server.routes["/r.bin"] = .hangUp
        downloads.resume(id, in: tab.webView)
        #expect(await within { downloads.items.first?.state == .failed })
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        #expect(downloads.items.first?.failureReason?.isEmpty == false)
        #expect(downloads.items.count == 1)

        server.routes["/r.bin"] = .ranged(Self.payload, stallAt: nil)
        downloads.retry(id, in: tab.webView)
        #expect(await within { downloads.items.contains { $0.state == .finished } })
        let done = try #require(downloads.items.first { $0.state == .finished })
        #expect(done.filename == "r.bin")
        #expect(try Data(contentsOf: done.destination) == Self.payload)
    }

    @Test func pauseAndCancelDoNothingToRowsThatArentRunning() async throws {
        let server = try await server(["/a.bin": .body(Data("a".utf8), headers: Self.binary)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        let id = try await startTracked(server.url("/a.bin"), in: tab)
        #expect(await within { downloads.items.first?.state == .finished })
        let item = try #require(downloads.items.first)

        downloads.pause(id)
        downloads.cancel(id)
        try await Task.sleep(for: .milliseconds(300))

        #expect(downloads.items.first?.state == .finished)
        #expect(FileManager.default.fileExists(atPath: item.destination.path))
    }

    @Test func aResumedDownloadIsntStalledByItsPause() async throws {
        let server = try await server(["/r.bin": .ranged(Self.payload, stallAt: 40_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        var clock = Date(timeIntervalSince1970: 1_000)
        downloads.now = { clock }
        let id = try await startTracked(server.url("/r.bin"), in: tab)
        #expect(await within { downloads.items.first?.bytesReceived == 40_000 })
        downloads.pause(id)
        #expect(await within { downloads.items.first?.state == .paused })

        clock += 60
        downloads.resume(id, in: tab.webView)

        #expect(downloads.items[0].state == .running)
        #expect(downloads.items[0].lastByteAt == clock)
        #expect(!downloads.items[0].isStalled(at: clock))
    }

    // MARK: Quitting

    @Test func quittingDeletesThePartialFilesOfRunningAndPausedDownloadsAndKeepsFinishedOnes() async throws {
        let server = try await server([
            "/done.bin": .body(Data("done".utf8), headers: Self.binary),
            "/run.bin": .stall(sent: Data(count: 4_000), length: 100_000),
            "/p.bin": .ranged(Self.payload, stallAt: 40_000),
        ])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        func row(_ name: String) -> DownloadItem? { downloads.items.first { $0.filename == name } }

        tab.webView.startDownload(using: URLRequest(url: server.url("/done.bin"))) { downloads.track($0) }
        #expect(await within { row("done.bin")?.state == .finished })
        tab.webView.startDownload(using: URLRequest(url: server.url("/run.bin"))) { downloads.track($0) }
        #expect(await within { (row("run.bin")?.bytesReceived ?? 0) > 0 })
        let running = try #require(row("run.bin")).destination
        #expect(await within { FileManager.default.fileExists(atPath: running.path) })
        tab.webView.startDownload(using: URLRequest(url: server.url("/p.bin"))) { downloads.track($0) }
        #expect(await within { row("p.bin")?.bytesReceived == 40_000 })
        let paused = try #require(row("p.bin"))
        downloads.pause(paused.id)
        #expect(await within { row("p.bin")?.state == .paused })
        let done = try #require(row("done.bin")).destination

        downloads.discardUnfinished()

        #expect(!FileManager.default.fileExists(atPath: running.path))
        #expect(!FileManager.default.fileExists(atPath: paused.destination.path))
        #expect(try String(contentsOf: done, encoding: .utf8) == "done")
        #expect(downloads.items.map(\.state) == [.finished, .cancelled, .cancelled])
        #expect(downloads.items.count == 3)

        try await Task.sleep(for: .milliseconds(500)) // WebKit's late answers change nothing
        #expect(!FileManager.default.fileExists(atPath: running.path))
        #expect(downloads.items.count == 3)
        #expect(downloads.items.map(\.state) == [.finished, .cancelled, .cancelled])
        #expect(downloads.destination(for: "run.bin").lastPathComponent == "run.bin") // the name was released
    }

    @Test func quittingLeavesAFileTheDownloadNeverWroteTo() async throws {
        let server = try await server(["/e.bin": .stall(sent: Data(), length: 1_000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        tab.webView.startDownload(using: URLRequest(url: server.url("/e.bin"))) { downloads.track($0) }
        #expect(await within { downloads.items.first?.state == .running })
        try await Task.sleep(for: .milliseconds(300))
        let item = try #require(downloads.items.first)
        #expect(item.bytesReceived == 0)

        try Data("mine".utf8).write(to: item.destination)
        downloads.discardUnfinished()

        // WebKit may have made or emptied the file itself, so only that it's still there counts.
        #expect(FileManager.default.fileExists(atPath: item.destination.path))
        #expect(downloads.items.first?.state == .cancelled)
    }

    @Test func quittingStopsDownloadsInEveryPreparedProfileIncludingPrivateOnes() async throws {
        let server = try await server([
            "/a.bin": .stall(sent: Data(count: 4_000), length: 100_000),
            "/p.bin": .stall(sent: Data(count: 4_000), length: 100_000),
        ])
        defer { server.stop() }
        let a = Profile.temporary(id: Profile.initialID)
        let app = AppController()
        app.profiles = ProfileList(file: JSONFile(url: a.directory.appending(path: "profiles.json")))
        app.makeProfile = { _ in a }
        app.profile = a
        app.appearance = testAppearance()
        app.openWindow(restoring: nil, in: a)
        app.openWindow(restoring: nil, in: .makePrivate(from: a))
        try #require(app.windows.count == 2)
        #expect(app.windows[1].tabs.profile.isPrivate)

        var partials: [URL] = []
        for (window, path) in zip(app.windows, ["/a.bin", "/p.bin"]) {
            let downloads = window.tabs.profile.downloads
            allowDownloads(downloads)
            let tab = window.tabs.newTab(nil, activate: true)
            tab.webView.startDownload(using: URLRequest(url: server.url(path))) { downloads.track($0) }
            // Only a file with bytes counted goes, and WebKit can make the file before the count arrives.
            #expect(await within { (downloads.items.first?.bytesReceived ?? 0) > 0 })
            let partial = try #require(downloads.items.first).destination
            #expect(await within { FileManager.default.fileExists(atPath: partial.path) })
            partials.append(partial)
        }

        app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))

        #expect(partials.count == 2)
        for partial in partials { #expect(!FileManager.default.fileExists(atPath: partial.path), "\(partial.lastPathComponent)") }
        #expect(app.windows.map { $0.tabs.profile.downloads.items.first?.state } == [.cancelled, .cancelled])
    }

    // MARK: Chrome

    @Test func railHasALabelledDownloadsButton() {
        let rail = Rail()
        #expect(rail.downloadsButton.accessibilityLabel() == "Downloads")
        var pressed = false
        rail.onDownloads = { pressed = true }
        rail.downloadsButton.performClick(nil)
        #expect(pressed)
    }

    @Test func popoverShowsRowsAndOwnsOnChangeWhileOpen() async throws {
        let server = try await server(["/a.bin": .body(Data("a".utf8), headers: ["Content-Type": "application/octet-stream"])])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        tab.webView.startDownload(using: URLRequest(url: server.url("/a.bin"))) { downloads.track($0) }
        #expect(await within { downloads.items.first?.state == .finished })

        let popover = DownloadsPopover(downloads: downloads)
        _ = popover.view
        #expect(texts(in: popover.view).contains("a.bin"))
        popover.viewWillAppear()
        #expect(downloads.onChange != nil)
        popover.viewWillDisappear()
        #expect(downloads.onChange == nil)
    }

    func texts(in view: NSView) -> [String] {
        ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(texts(in:))
    }

    func scrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scrollView(in:)).first
    }

    @Test func emptyPopoverSaysSo() {
        let popover = DownloadsPopover(downloads: Downloads(directory: FileManager.default.temporaryDirectory))
        _ = popover.view
        #expect(texts(in: popover.view).contains("No downloads yet"))
    }

    @Test func manyRowsScrollInsideAShortPopover() async throws {
        let server = try await server(["/a.bin": .body(Data("a".utf8), headers: ["Content-Type": "application/octet-stream"])])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        for _ in 0..<14 {
            tab.webView.startDownload(using: URLRequest(url: server.url("/a.bin"))) { downloads.track($0) }
        }
        #expect(await within { downloads.items.count == 14 && downloads.items.allSatisfy { $0.state == .finished } })

        let popover = DownloadsPopover(downloads: downloads)
        _ = popover.view
        popover.view.layoutSubtreeIfNeeded()
        let scroll = try #require(scrollView(in: popover.view))
        #expect(popover.preferredContentSize.height <= 420)
        #expect(try #require(scroll.documentView).frame.height > popover.preferredContentSize.height)
    }

    @Test func aDownloadWithNoKnownLengthShowsAnIndeterminateBar() async throws {
        let server = try await server(["/u.bin": .stall(sent: Data(count: 10), length: nil)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        tab.webView.startDownload(using: URLRequest(url: server.url("/u.bin"))) { downloads.track($0) }
        #expect(await within { downloads.items.first?.state == .running })
        let popover = DownloadsPopover(downloads: downloads)
        _ = popover.view
        func bar(in view: NSView) -> NSProgressIndicator? {
            (view as? NSProgressIndicator) ?? view.subviews.lazy.compactMap(bar(in:)).first
        }
        #expect(try #require(bar(in: popover.view)).isIndeterminate)
    }

    /// The buttons anywhere in the popover.
    func allButtons(in popover: DownloadsPopover) -> [NSButton] {
        popover.view.subviewsDeep.compactMap { $0 as? NSButton }
    }

    /// The label showing this text.
    func labelShowing(_ text: String, in popover: DownloadsPopover) -> NSTextField? {
        popover.view.subviewsDeep.compactMap { $0 as? NSTextField }.first { $0.stringValue == text }
    }

    func firstBar(in popover: DownloadsPopover) -> NSProgressIndicator? {
        popover.view.subviewsDeep.compactMap { $0 as? NSProgressIndicator }.first
    }

    @Test func aRunningRowShowsItsDetailAndLabelledPauseAndCancelIcons() async throws {
        let server = try await server(["/f.bin": .stall(sent: Data(count: 500), length: 1000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        _ = try await startTracked(server.url("/f.bin"), in: tab)
        #expect(await within { downloads.items.first?.bytesReceived == 500 })

        let popover = DownloadsPopover(downloads: downloads)
        _ = popover.view
        let detail = DownloadText.detail(downloads.items[0], now: downloads.now())
        #expect(texts(in: popover.view).contains(detail))
        let buttons = allButtons(in: popover)
        let pause = try #require(buttons.first { $0.accessibilityLabel() == "Pause f.bin" })
        #expect(pause.toolTip == "Pause")
        let cancel = try #require(buttons.first { $0.accessibilityLabel() == "Cancel f.bin" })
        #expect(cancel.toolTip == "Cancel")
        #expect(buttons.allSatisfy { $0 is HoverButton })
        #expect(try #require(firstBar(in: popover)).accessibilityValue() as? String == detail)
        #expect(try #require(labelShowing(detail, in: popover)).toolTip == detail)
    }

    @Test func theIconsCallTheirActionsWithTheRowsID() async throws {
        let server = try await server(["/f.bin": .stall(sent: Data(count: 500), length: 1000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        let id = try await startTracked(server.url("/f.bin"), in: tab)
        #expect(await within { downloads.items.first?.bytesReceived == 500 })

        var paused: [UUID] = []
        var cancelled: [UUID] = []
        let popover = DownloadsPopover(downloads: downloads, actions: DownloadActions(pause: { paused.append($0) }, cancel: { cancelled.append($0) }))
        _ = popover.view
        let buttons = allButtons(in: popover)
        try #require(buttons.first { $0.accessibilityLabel() == "Pause f.bin" }).performClick(nil)
        try #require(buttons.first { $0.accessibilityLabel() == "Cancel f.bin" }).performClick(nil)
        #expect(paused == [id])
        #expect(cancelled == [id])
    }

    @Test func aPausedRowShowsAFrozenBarWithResumeAndCancel() async throws {
        let server = try await server(["/f.bin": .stall(sent: Data(count: 500), length: 1000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        let id = try await startTracked(server.url("/f.bin"), in: tab)
        #expect(await within { downloads.items.first?.bytesReceived == 500 })
        downloads.pause(id)
        #expect(await within { downloads.items.first?.state == .paused })

        var resumed: [UUID] = []
        let popover = DownloadsPopover(downloads: downloads, actions: DownloadActions(resume: { resumed.append($0) }))
        _ = popover.view
        let detail = DownloadText.detail(downloads.items[0], now: downloads.now())
        #expect(detail.hasPrefix("Paused · "))
        #expect(texts(in: popover.view).contains(detail))
        let bar = try #require(firstBar(in: popover))
        #expect(!bar.isIndeterminate)
        #expect(bar.doubleValue == 0.5)
        let buttons = allButtons(in: popover)
        #expect(!buttons.contains { $0.accessibilityLabel() == "Pause f.bin" })
        #expect(buttons.contains { $0.accessibilityLabel() == "Cancel f.bin" })
        let resume = try #require(buttons.first { $0.accessibilityLabel() == "Resume f.bin" })
        #expect(resume.toolTip == "Resume")
        resume.performClick(nil)
        #expect(resumed == [id])
    }

    @Test func finishedFailedAndCancelledRowsShowTheirDetail() async throws {
        let server = try await server([
            "/a.bin": .body(Data("a".utf8), headers: Self.binary),
            "/b.bin": .stall(sent: Data(count: 500), length: 1000),
            "/c.bin": .stall(sent: Data(count: 500), length: 1000),
        ])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        // One at a time, so that the drop only hits /b.bin.
        tab.webView.startDownload(using: URLRequest(url: server.url("/a.bin"))) { downloads.track($0) }
        #expect(await within { downloads.items.first?.state == .finished })
        tab.webView.startDownload(using: URLRequest(url: server.url("/b.bin"))) { downloads.track($0) }
        #expect(await within { downloads.items.count == 2 && downloads.items[1].bytesReceived == 500 })
        server.dropConnections()
        #expect(await within { downloads.items[1].state == .failed })
        tab.webView.startDownload(using: URLRequest(url: server.url("/c.bin"))) { downloads.track($0) }
        #expect(await within { downloads.items.count == 3 })
        downloads.cancel(downloads.items[2].id)
        #expect(await within { downloads.items[2].state == .cancelled })

        let popover = DownloadsPopover(downloads: downloads)
        _ = popover.view
        let shown = texts(in: popover.view)
        for item in downloads.items {
            #expect(shown.contains(DownloadText.detail(item, now: downloads.now())), "\(item.state)")
        }
        #expect(DownloadText.detail(downloads.items[0], now: downloads.now()).contains("127.0.0.1"))
        let buttons = allButtons(in: popover)
        #expect(buttons.filter { $0.title == "Show in Finder" }.count == 1)
        #expect(buttons.filter { $0.title == "Retry" }.count == 2)
    }

    @Test func aProgressUpdateChangesTheDetailLineWithoutARebuild() async throws {
        let server = try await server(["/f.bin": .stall(sent: Data(count: 500), length: 1000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        let id = try await startTracked(server.url("/f.bin"), in: tab)
        #expect(await within { downloads.items.first?.bytesReceived == 500 })

        let popover = DownloadsPopover(downloads: downloads)
        _ = popover.view
        let bar = try #require(firstBar(in: popover))
        let label = try #require(labelShowing(DownloadText.detail(downloads.items[0], now: downloads.now()), in: popover))

        downloads.updateProgress(id, received: 750, total: 1000)
        popover.refresh()

        let views = popover.view.subviewsDeep
        #expect(views.contains { $0 === bar })
        #expect(views.contains { $0 === label })
        let detail = DownloadText.detail(downloads.items[0], now: downloads.now())
        #expect(label.stringValue == detail)
        #expect(label.toolTip == detail)
        #expect(label.stringValue.contains("75%"))
        #expect(bar.doubleValue == 0.75)
        #expect(bar.accessibilityValue() as? String == label.stringValue)
    }

    @Test func theTickerRunsOnlyWhileOpenAndSomethingIsRunning() async throws {
        let server = try await server(["/f.bin": .stall(sent: Data(count: 500), length: 1000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        let id = try await startTracked(server.url("/f.bin"), in: tab)
        #expect(await within { downloads.items.first?.bytesReceived == 500 })

        let popover = DownloadsPopover(downloads: downloads)
        _ = popover.view
        #expect(!popover.isTicking)
        popover.viewWillAppear()
        #expect(popover.isTicking)
        popover.viewWillDisappear()
        #expect(!popover.isTicking)
        popover.viewWillAppear()
        #expect(popover.isTicking)

        downloads.pause(id)
        #expect(await within { !popover.isTicking }) // the state change reaches it through onChange
        popover.viewWillDisappear()
    }

    @Test func withNothingRunningTheTickerNeverStarts() async throws {
        let server = try await server(["/a.bin": .body(Data("a".utf8), headers: Self.binary)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        _ = try await startTracked(server.url("/a.bin"), in: tab)
        #expect(await within { downloads.items.first?.state == .finished })

        let popover = DownloadsPopover(downloads: downloads)
        _ = popover.view
        popover.viewWillAppear()
        #expect(!popover.isTicking)
        popover.viewWillDisappear()
    }

    @Test func aStalledDownloadSaysSoOnTheNextTick() async throws {
        let server = try await server(["/f.bin": .stall(sent: Data(count: 500), length: 1000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        var clock = Date(timeIntervalSince1970: 1_000)
        downloads.now = { clock }
        _ = try await startTracked(server.url("/f.bin"), in: tab)
        #expect(await within { downloads.items.first?.bytesReceived == 500 })

        let popover = DownloadsPopover(downloads: downloads)
        _ = popover.view
        popover.viewWillAppear()
        #expect(!texts(in: popover.view).contains { $0.hasSuffix("· Stalled") })

        clock += 6 // no change to the model, so only the ticker can show it
        #expect(await within(seconds: 3) { texts(in: popover.view).contains { $0.hasSuffix("· Stalled") } })
        popover.viewWillDisappear()
    }

    @Test func aLongDetailLineStaysOneLineWithItsFullTextInItsTooltip() async throws {
        let server = try await server(["/f.bin": .stall(sent: Data(count: 500), length: 1000)])
        defer { server.stop() }
        let tab = Tab(profile: .temporary())
        let downloads = tab.profile.downloads
        allowDownloads(downloads)
        var clock = Date(timeIntervalSince1970: 1_000)
        downloads.now = { clock }
        let id = try await startTracked(server.url("/f.bin"), in: tab)
        #expect(await within { downloads.items.first?.bytesReceived == 500 })
        // About 851 kB/s, with over an hour left.
        downloads.updateProgress(id, received: 1_230_000_000, total: 4_560_000_000)
        clock += 1
        downloads.updateProgress(id, received: 1_230_850_692, total: 4_560_000_000)

        let popover = DownloadsPopover(downloads: downloads)
        _ = popover.view
        popover.view.layoutSubtreeIfNeeded()
        let detail = DownloadText.detail(downloads.items[0], now: downloads.now())
        #expect(detail.contains("h") && detail.contains("min left"))
        let line = try #require(labelShowing(detail, in: popover))
        #expect(line.toolTip == detail)
        #expect(line.maximumNumberOfLines == 1)
        #expect(line.lineBreakMode == .byTruncatingTail)
        #expect(line.frame.width <= 300 - 28)
        #expect(popover.preferredContentSize.width == 300)
    }

    @Test func theWindowsPopoverPausesAndResumesThroughTheActiveTab() async throws {
        let server = try await server(["/r.bin": .ranged(Self.payload, stallAt: 40_000)])
        defer { server.stop() }
        let tabs = TabManager(profile: .temporary(), keepsSpare: false)
        let tab = tabs.newTab(nil, activate: true)
        let downloads = tabs.profile.downloads
        allowDownloads(downloads)
        let controller = WindowController(appearance: testAppearance(), tabs: tabs)
        let id = try await startTracked(server.url("/r.bin"), in: tab)
        #expect(await within { downloads.items.first?.bytesReceived == 40_000 })

        controller.rail.downloadsButton.performClick(nil)
        let popover = try #require(controller.openPopover?.contentViewController as? DownloadsPopover)
        popover.actions.pause(id)
        #expect(await within { downloads.items.first?.state == .paused })
        server.routes["/r.bin"] = .ranged(Self.payload, stallAt: nil)
        popover.actions.resume(id)
        #expect(await within { downloads.items.first?.state == .finished })
        #expect(try Data(contentsOf: downloads.items[0].destination) == Self.payload)
    }

    @Test func withNoTabResumeAndRetryDoNothing() async throws {
        let server = try await server(["/r.bin": .ranged(Self.payload, stallAt: 40_000)])
        defer { server.stop() }
        let tabs = TabManager(profile: .temporary(), keepsSpare: false)
        let downloads = tabs.profile.downloads
        allowDownloads(downloads)
        let controller = WindowController(appearance: testAppearance(), tabs: tabs)
        #expect(controller.tab == nil)
        let page = Tab(profile: tabs.profile)
        let id = try await startTracked(server.url("/r.bin"), in: page)
        #expect(await within { downloads.items.first?.bytesReceived == 40_000 })

        controller.rail.downloadsButton.performClick(nil)
        let popover = try #require(controller.openPopover?.contentViewController as? DownloadsPopover)
        popover.actions.pause(id)
        #expect(await within { downloads.items.first?.state == .paused })
        popover.actions.resume(id)
        try await Task.sleep(for: .milliseconds(300))
        #expect(downloads.items.first?.state == .paused)

        popover.actions.cancel(id)
        #expect(await within { downloads.items.first?.state == .cancelled })
        popover.actions.retry(id)
        try await Task.sleep(for: .milliseconds(300))
        #expect(downloads.items.count == 1)
        #expect(downloads.items.first?.state == .cancelled)
    }
}
