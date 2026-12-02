import Darwin
import Foundation
import Testing
@testable import SeqDeckApp

// Example UTF-8 appcast used to check the release-feed parser.
private let writerSample = #"""
<?xml version='1.0' encoding='utf-8'?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:seqdeck="urn:seqdeck:appcast"><channel><title>SeqDeck</title><link>https://github.com/chasekayrouz/SeqDeck/releases</link><description>SeqDeck releases</description><item><title>SeqDeck 0.8.0</title><link>https://github.com/chasekayrouz/SeqDeck/releases/tag/v0.8.0</link><sparkle:version>11</sparkle:version><sparkle:shortVersionString>0.8.0</sparkle:shortVersionString><sparkle:minimumSystemVersion>14.0.0</sparkle:minimumSystemVersion><seqdeck:libraryFormat>7</seqdeck:libraryFormat></item></channel></rss>
"""#

private let item = """
<item><s:version>11</s:version><s:shortVersionString>0.8.0</s:shortVersionString>
<s:minimumSystemVersion>14.2.1</s:minimumSystemVersion><q:libraryFormat>5</q:libraryFormat>
<link>https://github.com/chasekayrouz/SeqDeck/releases/tag/v0.8.0</link></item>
"""
private func feed(_ items: String = item) -> Data {
    Data("""
    <rss version="2.0" xmlns:s="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:q="urn:seqdeck:appcast">
    <channel><title>SeqDeck</title>\(items)</channel></rss>
    """.utf8)
}

private actor FeedStub: UpdateFetching {
    let response: Data?
    private(set) var count = 0
    init(_ response: Data?) { self.response = response }
    func fetch(version: String) throws -> Data {
        count += 1
        guard let response else { throw URLError(.notConnectedToInternet) }
        return response
    }
}

@MainActor private final class UpdateDelay {
    let waiting = AsyncStream<Void>.makeStream()
    let ticks = AsyncStream<Void>.makeStream()
    let cancelled = AsyncStream<Void>.makeStream()
    private(set) var intervals: [TimeInterval] = []

    func sleep(_ seconds: TimeInterval) async throws {
        intervals.append(seconds)
        waiting.continuation.yield(())
        var iterator = ticks.stream.makeAsyncIterator()
        _ = await iterator.next()
        if Task.isCancelled {
            cancelled.continuation.yield(())
            throw CancellationError()
        }
    }
}

private actor HeldFeed: UpdateFetching {
    let started = AsyncStream<Void>.makeStream()
    private var hold: CheckedContinuation<Void, Never>?
    private(set) var wasCancelled = false

    func fetch(version: String) async -> Data {
        await withCheckedContinuation {
            hold = $0
            started.continuation.yield(())
        }
        wasCancelled = Task.isCancelled
        return feed() // Deliver late bytes even if the caller already cancelled.
    }

    func finish() { hold?.resume(); hold = nil }
}

@Suite struct UpdateNoticeTests {
    @Test func parsesReleaseWriterOutput() throws {
        let release = try UpdateRelease.parse(Data((writerSample + "\n").utf8))
        #expect(release == UpdateRelease(build: 11, version: "0.8.0", minimumSystem: [14, 0, 0], libraryFormat: 7))
    }

    @Test func releaseAndMinimumSystem() throws {
        let release = try UpdateRelease.parse(feed())
        #expect(release.build == 11 && release.version == "0.8.0" && release.libraryFormat == 5)
        for (patch, expected) in [(0, false), (1, true), (2, true)] {
            let system = OperatingSystemVersion(majorVersion: 14, minorVersion: 2, patchVersion: patch)
            #expect(release.isAvailable(after: 9, on: system) == expected)
            #expect(!release.isAvailable(after: 11, on: system))
            #expect(!release.isAvailable(after: 100, on: system))
        }
    }

    @Test func malformedAndOversized() {
        let badItems = ["", item + item, item.replacingOccurrences(of: "q:libraryFormat", with: "s:libraryFormat"),
                        item.replacingOccurrences(of: "<s:version>11</s:version>", with: ""),
                        item.replacingOccurrences(of: "11", with: "-1"),
                        item.replacingOccurrences(of: "0.8.0", with: String(repeating: "0", count: 500) + ".8.0"),
                        item.replacingOccurrences(of: "11", with: String(repeating: "9", count: 40)),
                        item.replacingOccurrences(of: "14.2.1", with: "14..1"),
                        item.replacingOccurrences(of: "v0.8.0", with: "v1.0.0"),
                        item.replacingOccurrences(of: "https://github.com/", with: "https://example.org/"),
                        item.replacingOccurrences(of: "</item>", with: "<s:version>12</s:version></item>"),
                        item.replacingOccurrences(of: "11", with: "<child>11</child>")]
        let badXML = [Data("<rss>".utf8), Data("<?xml version='1.0' encoding='UTF-7'?>".utf8) + feed(), feed() + Data("<extra/>".utf8),
                      Data("<!DOCTYPE rss [<!ENTITY test 'thing'>]>".utf8) + feed(),
                      Data(repeating: 32, count: UpdateRelease.byteLimit + 1),
                      feed(String(repeating: "<deep>", count: 13) + String(repeating: "</deep>", count: 13) + item)]
        for data in badItems.map(feed) + badXML {
            #expect(throws: UpdateRelease.InvalidFeed.self) { try UpdateRelease.parse(data) }
        }
    }

    @Test func olderMinimumVersionSpellings() throws {
        for (text, expected) in [("14", [14, 0, 0]), ("14.2", [14, 2, 0])] {
            let parsed = try UpdateRelease.parse(feed(item.replacingOccurrences(of: "14.2.1", with: text)))
            #expect(parsed.minimumSystem == expected)
        }
    }

    @Test func eligibility() {
        for id in [LibraryLocation.dailyBundleIdentifier, LibraryLocation.dailyBundleIdentifier + ".development",
                   LibraryLocation.dailyBundleIdentifier + ".acceptance.fixture", nil] {
            for prefs: LibraryLocation.Preferences in [.standard, .isolated(key: "fixture")] {
                for releaseSignature in [false, true] {
                    #expect(UpdateEligibility.allows(bundleID: id, preferences: prefs, verifySignature: { releaseSignature }) ==
                            (id == LibraryLocation.dailyBundleIdentifier && prefs == .standard && releaseSignature))
                }
            }
        }
    }

    @Test func realSignatureCheckRejectsTestRunner() {
        #expect(!UpdateEligibility.allows(bundleID: LibraryLocation.dailyBundleIdentifier, preferences: .standard))
    }

    @MainActor @Test func firstScheduledRequestFollowsAcknowledgment() async throws {
        let suite = "UpdateNoticeTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let stub = FeedStub(feed())
        let delay = UpdateDelay()
        let updates = UpdateNotice(eligible: true, version: "0.7.1", build: "9", defaults: defaults, fetcher: stub,
                                   now: { Date(timeIntervalSince1970: 1_000_000) }, sleep: delay.sleep)
        defer { updates.automatic = false }
        updates.workspaceAppeared()
        await updates.check(manual: false)
        #expect(updates.introduction && delay.intervals.isEmpty)
        updates.acknowledgeIntroduction()
        try await nextEvent(of: delay.waiting.stream, "initial update delay")
        #expect(delay.intervals == [10])
        #expect(await stub.count == 0)
        delay.ticks.continuation.yield(())
        try await nextEvent(of: delay.waiting.stream, "daily update delay")
        #expect(delay.intervals == [10, UpdateNotice.interval])
        #expect(await stub.count == 1)
    }

    @MainActor @Test func manualResultWaitsBehindUnacknowledgedNoteAcrossAppearances() async throws {
        let suite = "UpdateNoticeTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "updates.introductionShown")
        let stub = FeedStub(feed())
        func open() -> UpdateNotice {
            UpdateNotice(eligible: true, version: "0.7.1", build: "9", defaults: defaults, fetcher: stub)
        }
        var updates = open()
        updates.workspaceAppeared()
        updates = open()
        updates.workspaceAppeared()
        await updates.check(manual: false)
        #expect(await stub.count == 0)
        await updates.check(manual: true)
        #expect(await stub.count == 1)
        #expect(updates.introduction && updates.result == nil)
        updates.acknowledgeIntroduction()
        let release = try UpdateRelease.parse(feed())
        #expect(!updates.introduction && updates.result == .available(release))
        #expect(!open().introduction)
    }

    @MainActor @Test func disablingCancelsPendingTimer() async throws {
        let suite = "UpdateNoticeTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let delay = UpdateDelay()
        let stub = FeedStub(feed())
        let updates = UpdateNotice(eligible: true, version: "0.7.1", build: "9", defaults: defaults, fetcher: stub,
                                   sleep: delay.sleep)
        updates.workspaceAppeared()
        updates.acknowledgeIntroduction()
        try await nextEvent(of: delay.waiting.stream, "pending automatic check")
        updates.automatic = false
        try await nextEvent(of: delay.cancelled.stream, "cancelled automatic check")
        #expect(await stub.count == 0)
    }

    @MainActor @Test func disablingDiscardsEvenALateReplyAfterReenabling() async throws {
        let suite = "UpdateNoticeTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let held = HeldFeed()
        let updates = UpdateNotice(eligible: true, version: "0.7.1", build: "9", defaults: defaults, fetcher: held,
                                   sleep: { _ in throw CancellationError() })
        updates.workspaceAppeared()
        updates.acknowledgeIntroduction()
        let check = Task { await updates.check(manual: false) }
        try await nextEvent(of: held.started.stream, "automatic fetch")
        updates.automatic = false
        updates.automatic = true
        await held.finish()
        await check.value
        #expect(await held.wasCancelled)
        #expect(updates.result == nil)
    }

    @MainActor @Test func futureAttemptIsRebasedOnceToCurrentTime() async throws {
        let suite = "UpdateNoticeTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let stub = FeedStub(feed())
        var date = Date(timeIntervalSince1970: 1_000_000)
        defaults.set(date.addingTimeInterval(90 * UpdateNotice.interval), forKey: "updates.lastAttempt")
        func open() -> UpdateNotice {
            let updates = UpdateNotice(eligible: true, version: "0.7.1", build: "9", defaults: defaults,
                                       fetcher: stub, now: { date })
            updates.workspaceAppeared()
            return updates
        }
        var updates = open()
        updates.acknowledgeIntroduction()
        await updates.check(manual: false)
        #expect(defaults.object(forKey: "updates.lastAttempt") as? Date == date)
        updates = open()
        date.addTimeInterval(UpdateNotice.interval - 1)
        await updates.check(manual: false)
        #expect(await stub.count == 0)
        date.addTimeInterval(1)
        await updates.check(manual: false)
        #expect(await stub.count == 1)
    }

    @MainActor @Test func isolatedManualCheckAndSkipCannotAffectDailyNotice() async throws {
        let suite = "UpdateNoticeTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let stub = FeedStub(feed())
        let dailyID = LibraryLocation.dailyBundleIdentifier
        let allowed = UpdateEligibility.allows(bundleID: dailyID, preferences: .isolated(key: "path"), verifySignature: { true })
        let copy = UpdateNotice(eligible: allowed, version: "0.7.1", build: "9", defaults: defaults, fetcher: stub)
        await copy.check(manual: true)
        let release = try UpdateRelease.parse(feed())
        #expect(copy.result == .available(release))
        copy.skip(release)
        #expect(defaults.object(forKey: "updates.lastAttempt") == nil && defaults.object(forKey: "updates.skippedBuild") == nil)

        let daily = UpdateNotice(eligible: true, version: "0.7.1", build: "9", defaults: defaults, fetcher: stub)
        daily.workspaceAppeared()
        daily.acknowledgeIntroduction()
        await daily.check(manual: false)
        #expect(daily.result == .available(release))
    }

    @MainActor @Test func introductionIntervalSkipAndManualChecks() async throws {
        let suite = "UpdateNoticeTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FeedStub(feed())
        var date = Date(timeIntervalSince1970: 1_000_000)
        func open() -> UpdateNotice {
            UpdateNotice(eligible: true, version: "0.7.1", build: "9", defaults: defaults, fetcher: fetcher,
                         now: { date }, system: .init(majorVersion: 15, minorVersion: 0, patchVersion: 0))
        }
        var updates = open()
        #expect(updates.automatic && updates.introduction)
        updates.workspaceAppeared()
        await updates.check(manual: false)
        #expect(await fetcher.count == 0)
        updates.acknowledgeIntroduction()
        await updates.check(manual: false)
        let release = try UpdateRelease.parse(feed())
        #expect(updates.result == .available(release))
        updates.skip(release)
        updates = open()
        #expect(!updates.introduction)
        updates.workspaceAppeared()
        date.addTimeInterval(UpdateNotice.interval - 1)
        await updates.check(manual: false)
        #expect(await fetcher.count == 1)
        date.addTimeInterval(1)
        await updates.check(manual: false)
        #expect(await fetcher.count == 2)
        #expect(updates.result == nil)
        await updates.check(manual: true)
        #expect(updates.result == .available(release))
        updates.automatic = false
        updates = open()
        updates.workspaceAppeared()
        date.addTimeInterval(UpdateNotice.interval)
        await updates.check(manual: false)
        #expect(await fetcher.count == 3)
        await updates.check(manual: true)
        #expect(await fetcher.count == 4)
    }

    @MainActor @Test func turningOffAutomaticChecksBeforeAcknowledgingAllowsAManualCheck() async throws {
        let suite = "UpdateNoticeTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FeedStub(feed())
        let updates = UpdateNotice(eligible: true, version: "0.7.1", build: "9", defaults: defaults, fetcher: fetcher)
        updates.workspaceAppeared()
        try #require(updates.introduction)
        updates.automatic = false
        #expect(!updates.introduction)
        await updates.check(manual: false)
        #expect(await fetcher.count == 0)
        await updates.check(manual: true)
        #expect(await fetcher.count == 1 && updates.result != nil)
        updates.automatic = true
        #expect(updates.introduction)
    }

    @MainActor @Test func failuresAndIneligibleManualCheck() async throws {
        let suite = "UpdateNoticeTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let failing = FeedStub(nil)
        let updates = UpdateNotice(eligible: true, version: "0.8.0", build: "11", defaults: defaults, fetcher: failing)
        updates.workspaceAppeared()
        updates.acknowledgeIntroduction()
        await updates.check(manual: false)
        await updates.check(manual: false)
        #expect(await failing.count == 1 && updates.result == nil)
        await updates.check(manual: true)
        #expect(updates.result == .failed)

        let waiting = UpdateNotice(eligible: true, version: "0.8.0", build: "11", defaults: defaults, fetcher: failing,
                                   now: { Date.distantFuture })
        #expect(!waiting.introduction)
        await waiting.check(manual: false)
        #expect(await failing.count == 2)

        let cases: [(Data, UpdateNotice.Result)] = [(Data(), .malformed), (feed(), .current)]
        for (data, expected) in cases {
            let stub = FeedStub(data)
            let copy = UpdateNotice(eligible: false, version: "0.8.0", build: "11", defaults: defaults, fetcher: stub)
            #expect(!copy.automatic && !copy.introduction)
            await copy.check(manual: false)
            #expect(await stub.count == 0)
            await copy.check(manual: true)
            #expect(copy.result == expected)
        }
    }

    @Test func refusedRedirectDoesNotFetchAnotherURL() async throws {
        let server = try LoopbackServer()
        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/appcast.xml"))
        let response = "HTTP/1.1 302 Found\r\nLocation: \(url.absoluteString)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        let capture = Task.detached { try server.serve(response: Data(response.utf8)) }
        do {
            _ = try await AppcastFetcher(url: url).fetch(version: "0.8.0")
            Issue.record("Expected the redirect to be refused")
        } catch let error as URLError {
            #expect(error.code == .badServerResponse)
        }
        _ = try await capture.value
    }

    @Test func loopbackRequestHeaders() async throws {
        let server = try LoopbackServer()
        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/appcast.xml"))
        let capture = Task.detached { try server.serve() }
        let data = try await AppcastFetcher(url: url).fetch(version: "0.8.0")
        #expect(data == feed())
        let raw = try await capture.value
        let lines = raw.components(separatedBy: "\r\n")
        #expect(lines.first == "GET /appcast.xml HTTP/1.1")
        let headers = lines.dropFirst().filter { !$0.isEmpty }.map { $0.lowercased() }.sorted()
        let expected = ["Host: 127.0.0.1:\(server.port)", "User-Agent: SeqDeck/0.8.0", "Accept: application/xml",
                        "Accept-Language: *", "Accept-Encoding: identity", "Connection: keep-alive"]
        #expect(headers == expected.map { $0.lowercased() }.sorted())
        print("Update check loopback request:\n" + raw)
    }
}

/// Accept exactly one connection on the IPv4 loopback interface. Bound both accept and reads.
private final class LoopbackServer: @unchecked Sendable {
    let fd: Int32
    let port: UInt16

    init() throws {
        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        guard socketFD >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(address.sin_len)
        let ready = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socketFD, $0, size) == 0 && listen(socketFD, 1) == 0 && getsockname(socketFD, $0, &size) == 0
            }
        }
        guard ready else { close(socketFD); throw POSIXError(.EADDRNOTAVAIL) }
        fd = socketFD
        port = UInt16(bigEndian: address.sin_port)
    }

    deinit { close(fd) }

    func serve(response: Data? = nil) throws -> String {
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&event, 1, 10000) == 1 else { throw POSIXError(.ETIMEDOUT) }
        let client = accept(fd, nil, nil)
        guard client >= 0 else { throw POSIXError(.ECONNABORTED) }
        let socket = FileHandle(fileDescriptor: client, closeOnDealloc: true)
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        guard setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0
        else { throw POSIXError(.EIO) }
        var request = Data()
        while request.range(of: Data("\r\n\r\n".utf8)) == nil {
            guard request.count < 8192, let chunk = try socket.read(upToCount: 1), !chunk.isEmpty else { throw POSIXError(.EIO) }
            request.append(chunk)
        }
        let body = feed()
        let success = Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
        try socket.write(contentsOf: response ?? success)
        return String(decoding: request, as: UTF8.self)
    }
}
