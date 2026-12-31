//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import TestSupport
import XCTest

@testable import EmbraceCommonInternal
@testable import EmbraceCore

/// Installs the creation and resume swizzlers together, as the capture service does, and checks
/// that each request the app sends reaches the handler as a single task.
///
/// On watchOS the system creates extra tasks of its own to carry out a request, which also go
/// through the swizzled methods. Those must never reach the handler, or each request would be
/// captured more than once.
class URLSessionSwizzlersSingleTaskTests: SwizzlerTestCase {
    private var handler: MockURLSessionTaskHandler!
    private var swizzlers: [any URLSessionSwizzler] = []
    private var session: URLSession!

    override func setUpWithError() throws {
        try super.setUpWithError()
        handler = MockURLSessionTaskHandler()
        swizzlers = [
            DataTaskWithURLRequestSwizzler(handler: handler),
            DataTaskWithURLRequestAndCompletionSwizzler(handler: handler),
            UploadTaskWithRequestFromDataSwizzler(handler: handler),
            UploadTaskWithRequestFromDataWithCompletionSwizzler(handler: handler),
            DownloadTaskWithURLRequestWithCompletionSwizzler(handler: handler),
            SessionTaskResumeSwizzler(handler: handler)
        ]
        try swizzlers.forEach { try $0.install() }
        session = ProxiedURLSessionProvider.default()
    }

    override func tearDownWithError() throws {
        session.invalidateAndCancel()
        swizzlers.forEach { try? $0.unswizzleInstanceMethod() }
        try super.tearDownWithError()
    }

    func test_asyncGet_reachesHandlerAsSingleTask() async throws {
        let url = mockedURL("async-get")
        _ = try await session.data(for: URLRequest(url: url))
        thenHandlerReceivedASingleTask()
    }

    func test_getWithCompletion_reachesHandlerAsSingleTask() {
        let url = mockedURL("get-completion")
        let finished = expectation(description: "request finished")
        let task = session.dataTask(with: URLRequest(url: url)) { _, _, _ in finished.fulfill() }
        task.resume()
        wait(for: [finished], timeout: 5)
        thenHandlerReceivedASingleTask(task)
    }

    func test_uploadWithCompletion_reachesHandlerAsSingleTask() {
        var request = URLRequest(url: mockedURL("upload-completion"))
        request.httpMethod = "POST"
        let finished = expectation(description: "request finished")
        let task = session.uploadTask(with: request, from: Data("body".utf8)) { _, _, _ in finished.fulfill() }
        task.resume()
        wait(for: [finished], timeout: 5)
        thenHandlerReceivedASingleTask(task)
    }

    func test_downloadWithCompletion_reachesHandlerAsSingleTask() {
        let url = mockedURL("download-completion")
        let finished = expectation(description: "request finished")
        let task = session.downloadTask(with: URLRequest(url: url)) { _, _, _ in finished.fulfill() }
        task.resume()
        wait(for: [finished], timeout: 5)
        thenHandlerReceivedASingleTask(task)
    }
}

extension URLSessionSwizzlersSingleTaskTests {
    fileprivate func mockedURL(_ path: String) -> URL {
        var url = URL(string: "https://embrace.io/\(path)/\(UUID().uuidString)")!
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        url.mockResponse = .successful(withData: Data("Mock Data".utf8), response: response)
        return url
    }

    /// The handler can see the same task twice, once when it's created and once when it's resumed,
    /// so only distinct tasks are counted.
    fileprivate func thenHandlerReceivedASingleTask(
        _ expected: URLSessionTask? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var distinct: [URLSessionTask] = []
        for task in handler.createInvocations where !distinct.contains(where: { $0 === task }) {
            distinct.append(task)
        }
        XCTAssertEqual(distinct.count, 1, "expected one task, got \(distinct)", file: file, line: line)
        if let expected {
            XCTAssertTrue(distinct.first === expected, "expected \(expected), got \(distinct)", file: file, line: line)
        }
    }
}
