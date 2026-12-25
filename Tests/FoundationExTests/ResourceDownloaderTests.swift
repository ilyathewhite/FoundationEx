//
//  ResourceDownloaderTests.swift
//
//  Created by Codex on 4/11/26.
//

import Foundation
import Testing
import FoundationEx

@Suite(.serialized)
struct ResourceDownloaderTests {
    @Test
    func offlineErrorRemainsAvailableToTheCaller() async throws {
        let url = URL(string: "https://foundationex.test/offline")!
        let offline = MockURLProtocol.MockResponse(data: Data(), error: URLError(.notConnectedToInternet))
        try await withRegisteredMockURLProtocol(responses: [url: offline]) {
            let downloader = ResourceDownloader<Data>(maxConcurrentCount: 1)
            do {
                _ = try await downloader.download(url: url) { $0 }
                Issue.record("Expected a transport error")
            }
            catch let error as URLError {
                #expect(error.code == .notConnectedToInternet)
            }
        }
    }

    @Test
    func httpFailureDoesNotProcessOrCacheTheErrorPage() async throws {
        let url = URL(string: "https://foundationex.test/unavailable")!
        let failure = MockURLProtocol.MockResponse(data: Data("unavailable".utf8), statusCode: 503)
        try await withRegisteredMockURLProtocol(responses: [url: failure]) {
            let downloader = ResourceDownloader<String>(maxConcurrentCount: 1)
            await #expect(throws: (any Error).self) {
                try await downloader.download(url: url) { _ in
                    Issue.record("Processed the error page")
                    return "error"
                }
            }
            MockURLProtocol.reset(responses: [url: .init(data: Data("recovered".utf8))])
            let result = try await downloader.download(url: url) { String(decoding: $0, as: UTF8.self) }
            #expect(result == "recovered")
            #expect(MockURLProtocol.requestCount(for: url) == 1)
        }
    }

    @Test
    func returnsCachedProcessedValueWithoutRepeatingRequest() async throws {
        let url = URL(string: "https://foundationex.test/cached")!
        try await withRegisteredMockURLProtocol(responses: [url: .init(data: Data("hello".utf8))]) {
            let downloader = ResourceDownloader<String>(maxConcurrentCount: 1)

            let first = try await downloader.download(url: url) { data in
                String(decoding: data, as: UTF8.self).uppercased()
            }
            let second = try await downloader.download(url: url) { _ in
                "should not run"
            }

            #expect(first == "HELLO")
            #expect(second == "HELLO")
            #expect(MockURLProtocol.requestCount(for: url) == 1)
        }
    }

    @Test
    func respectsMaximumConcurrentDownloads() async throws {
        let urls = (1...3).map { URL(string: "https://foundationex.test/item-\($0)")! }
        let responses = Dictionary(
            uniqueKeysWithValues: urls.enumerated().map { index, url in
                (url, MockURLProtocol.MockResponse(data: Data("\(index + 1)".utf8), delay: 20_000_000))
            }
        )

        try await withRegisteredMockURLProtocol(responses: responses) {
            let downloader = ResourceDownloader<Int>(maxConcurrentCount: 1)
            let values = try await withThrowingTaskGroup(of: Int.self) { group in
                for url in urls {
                    group.addTask {
                        try await downloader.download(url: url) { data in
                            Int(String(decoding: data, as: UTF8.self))!
                        }
                    }
                }

                var values: [Int] = []
                for try await value in group {
                    values.append(value)
                }
                return values.sorted()
            }

            #expect(values == [1, 2, 3])
            #expect(MockURLProtocol.maxActiveRequestCount() == 1)
        }
    }

    @Test
    func failedProcessingCanBeRetriedAndTheSuccessfulRetryIsCached() async throws {
        let url = URL(string: "https://foundationex.test/process")!
        try await withRegisteredMockURLProtocol(responses: [url: .init(data: Data("retry".utf8))]) {
            let downloader = ResourceDownloader<String>(maxConcurrentCount: 1)
            await #expect(throws: CocoaError.self) {
                try await downloader.download(url: url) { _ in throw CocoaError(.fileReadCorruptFile) }
            }
            let retried = try await downloader.download(url: url) { String(decoding: $0, as: UTF8.self) }
            let cached = try await downloader.download(url: url) { _ in "unexpected" }
            #expect(retried == "retry")
            #expect(cached == retried)
            #expect(MockURLProtocol.requestCount(for: url) == 2)
        }
    }

    @Test
    func concurrentCallersShareOnePendingRequest() async throws {
        let url = URL(string: "https://foundationex.test/shared")!
        try await withRegisteredMockURLProtocol(responses: [url: .init(data: Data("one".utf8), delay: 10_000_000)]) {
            let downloader = ResourceDownloader<String>(maxConcurrentCount: 1)
            try await withThrowingTaskGroup(of: String.self) { group in
                for _ in 0..<10 {
                    group.addTask {
                        try await downloader.download(url: url) { String(decoding: $0, as: UTF8.self) }
                    }
                }
                for try await value in group { #expect(value == "one") }
            }
            #expect(MockURLProtocol.requestCount(for: url) == 1)
        }
    }

    @Test
    func propagatesDownloadFailuresAndAllowsRetry() async throws {
        enum Failure: Error {
            case failed
        }

        let url = URL(string: "https://foundationex.test/failure")!
        try await withRegisteredMockURLProtocol(responses: [url: .init(data: Data(), error: Failure.failed)]) {
            let downloader = ResourceDownloader<String>(maxConcurrentCount: 1)
            var didThrow = false

            do {
                _ = try await downloader.download(url: url) { data in
                    String(decoding: data, as: UTF8.self)
                }
            }
            catch {
                didThrow = true
            }

            #expect(didThrow)
            #expect(MockURLProtocol.requestCount(for: url) == 1)
            MockURLProtocol.reset(responses: [url: .init(data: Data("back online".utf8))])
            let recovered = try await downloader.download(url: url) { String(decoding: $0, as: UTF8.self) }
            #expect(recovered == "back online")
            #expect(MockURLProtocol.requestCount(for: url) == 1)
        }
    }
}

private func withRegisteredMockURLProtocol<T>(
    responses: [URL: MockURLProtocol.MockResponse],
    operation: () async throws -> T
) async throws -> T {
    MockURLProtocol.reset(responses: responses)
    URLProtocol.registerClass(MockURLProtocol.self)
    defer {
        URLProtocol.unregisterClass(MockURLProtocol.self)
        MockURLProtocol.reset(responses: [:])
    }
    return try await operation()
}

// Instances add no mutable state. The loading task only reads URLProtocol's
// request/client and delivers callbacks; shared bookkeeping is locked below.
private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    struct MockResponse: Sendable {
        let data: Data
        let statusCode: Int
        let error: Error?
        let delay: UInt64

        init(data: Data, statusCode: Int = 200, error: Error? = nil, delay: UInt64 = 0) {
            self.data = data
            self.statusCode = statusCode
            self.error = error
            self.delay = delay
        }
    }

    // URLProtocol callbacks run outside actor isolation. All shared mock state is
    // private to this container and can only be accessed while holding its lock.
    private final class LockedState: @unchecked Sendable {
        struct Values {
            var responses: [URL: MockResponse] = [:]
            var requestCounts: [URL: Int] = [:]
            var activeRequestCount = 0
            var highestActiveRequestCount = 0
        }

        private let lock = NSLock()
        private var values = Values()

        func withLock<T: Sendable>(_ operation: (inout Values) -> T) -> T {
            lock.lock()
            defer {
                lock.unlock()
            }
            return operation(&values)
        }
    }

    private static let state = LockedState()

    static func reset(responses: [URL: MockResponse]) {
        state.withLock { state in
            state.responses = responses
            state.requestCounts = [:]
            state.activeRequestCount = 0
            state.highestActiveRequestCount = 0
        }
    }

    static func requestCount(for url: URL) -> Int {
        state.withLock { state in
            state.requestCounts[url, default: 0]
        }
    }

    static func maxActiveRequestCount() -> Int {
        state.withLock { state in
            state.highestActiveRequestCount
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url else { return false }
        return state.withLock { state in
            state.responses[url] != nil
        }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            return
        }

        let response = Self.beginRequest(for: url)
        Task {
            defer {
                Self.finishRequest()
            }

            if response.delay > 0 {
                try? await Task.sleep(nanoseconds: response.delay)
            }

            if let error = response.error {
                client?.urlProtocol(self, didFailWithError: error)
                return
            }

            let urlResponse = HTTPURLResponse(
                url: url,
                statusCode: response.statusCode,
                httpVersion: nil,
                headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: urlResponse, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: response.data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}

    private static func beginRequest(for url: URL) -> MockResponse {
        state.withLock { state in
            state.requestCounts[url, default: 0] += 1
            state.activeRequestCount += 1
            state.highestActiveRequestCount = max(state.highestActiveRequestCount, state.activeRequestCount)
            return state.responses[url] ?? MockResponse(data: Data(), error: URLError(.unsupportedURL))
        }
    }

    private static func finishRequest() {
        state.withLock { state in
            state.activeRequestCount -= 1
        }
    }
}
