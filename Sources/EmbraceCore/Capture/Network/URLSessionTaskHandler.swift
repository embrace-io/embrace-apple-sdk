//
//  Copyright © 2024 Embrace Mobile, Inc. All rights reserved.
//

import EmbraceCaptureService
import EmbraceCommonInternal
import EmbraceObjCUtilsInternal
import EmbraceSemantics
import Foundation

extension Notification.Name {
    static let networkRequestCaptured = Notification.Name("networkRequestCaptured")
}

protocol URLSessionTaskHandlerDataSource: AnyObject {
    var serviceState: CaptureServiceState { get }
    var otel: EmbraceOTelSignalsHandler? { get }

    func shouldInjectHeader(for request: URLRequest) -> Bool
    var isNSFEligible: Bool { get }
    var requestsDataSource: URLSessionRequestsDataSource? { get }
    var networkSpanParent: NetworkSpanParentProvider? { get }
    var spanParentSlowCallThreshold: TimeInterval { get }
    func recordSlowSpanParentCall(duration: TimeInterval)
    var ignoredURLs: [String] { get }

    var ignoredTaskTypes: [AnyClass] { get }
}

final class DefaultURLSessionTaskHandler: NSObject, URLSessionTaskHandler {

    private let spans = EmbraceMutex<[URLSessionTask: EmbraceSpan]>([:])
    private let queue: DispatchableQueue
    private let capturedDataQueue: DispatchableQueue
    private let payloadCaptureHandler: NetworkPayloadCaptureHandler
    private let logger: InternalLogger
    private let uptimeNanoseconds: () -> UInt64
    private let didWarnMalformedTraceparent = EmbraceAtomic(false)
    private let didWarnSlowSpanParentCall = EmbraceAtomic(false)
    private let didWarnInvalidSpanParent = EmbraceAtomic(false)
    weak var dataSource: URLSessionTaskHandlerDataSource?

    init(
        processingQueue: DispatchableQueue = DefaultURLSessionTaskHandler.queue(),
        capturedDataQueue: DispatchableQueue = DefaultURLSessionTaskHandler.capturedDataQueue(),
        dataSource: URLSessionTaskHandlerDataSource?,
        payloadCaptureHandler: NetworkPayloadCaptureHandler? = nil,
        logger: InternalLogger = Embrace.logger,
        uptimeNanoseconds: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    ) {
        self.queue = processingQueue
        self.capturedDataQueue = capturedDataQueue
        self.logger = logger
        self.uptimeNanoseconds = uptimeNanoseconds
        self.dataSource = dataSource
        self.payloadCaptureHandler =
            payloadCaptureHandler ?? DefaultNetworkPayloadCaptureHandler(otel: dataSource?.otel)
    }

    func shouldIgnoreTask(_ task: URLSessionTask) -> Bool {
        if let dataSource {
            return dataSource.ignoredTaskTypes.contains(where: { task.isKind(of: $0) })
        }

        return false
    }

    /// Starts capturing the given task, creating a network span for it.
    ///
    /// This is called synchronously from the swizzled task creation and `resume` methods, on whatever
    /// thread the app uses, so it never blocks on an internal queue. Calls into the requests data source,
    /// OpenTelemetry and header injection are made without holding any lock, which allows them to
    /// safely create or resume other tasks (re-entering this method).
    ///
    /// The network span's parent is, in order of precedence: the one chosen by the requests data source,
    /// the span named in the request's `traceparent` header, the network span parent set by the app, or none.
    ///
    /// - Returns: `true` if the task was captured by this call.
    @discardableResult
    func create(task: URLSessionTask) -> Bool {

        // check for ignored task types
        guard shouldIgnoreTask(task) == false else {
            return false
        }

        // Only tasks that haven't started yet are captured.
        // Every capture point (task creation and `resume`) runs before the task starts, so the span is
        // always stored before the task can finish. A task that is already running when first seen
        // (e.g. a redundant `resume()` call) would get an inaccurate span that could also miss its finish.
        guard task.state == .suspended else {
            return false
        }

        // save start time for payload capture
        if task.embraceCaptured == false {
            task.embraceStartTime = Date()
        }

        // don't capture if the service is not active
        guard dataSource?.serviceState == .active else {
            return false
        }

        // validate task
        guard
            var request = task.originalRequest,
            let url = request.url,
            let otel = dataSource?.otel
        else {
            return false
        }

        // check ignored urls
        guard shouldCapture(url: url) else {
            return false
        }

        // flag as captured, unless it was already handled.
        // This happens before calling the requests data source so it's only called once per task,
        // even if the task is created or resumed again from inside it.
        let isFirstCapture = spans.withLock { _ -> Bool in
            guard task.embraceCaptured == false else {
                return false
            }
            task.embraceCaptured = true
            return true
        }

        guard isFirstCapture else {
            return false
        }

        // get modified request from data source
        request = dataSource?.requestsDataSource?.modifiedRequest(for: request) ?? request

        // Probably this could be moved to a separate class
        var attributes: [String: String] = [:]
        attributes[SpanSemantics.NetworkRequest.keyUrl] = request.url?.absoluteString ?? "N/A"

        let httpMethod = request.httpMethod?.uppercased() ?? ""
        if !httpMethod.isEmpty {
            attributes[SpanSemantics.NetworkRequest.keyMethod] = httpMethod
        }

        // This should be modified if we start doing this for streaming tasks.
        if let bodySize = request.httpBody {
            attributes[SpanSemantics.NetworkRequest.keyBodySize] = String(bodySize.count)
        }

        /*
         Note: According to the OpenTelemetry specification, the attribute name should be ' {method} {http.route}.
         The `{http.route}` corresponds to the template of the path so it's necessary to understand the templating system being employed.
         For instance, a template for a request such as http://embrace.io/users/12345?hello=world
         would be reported as /users/:userId (or /users/:userId? in other templating system).
         Until a decision is made regarding the method to convey this information and the heuristics to extract it,
         the `.path` method will be utilized temporarily. This approach may introduce higher cardinality on the backend,
         which is less than optimal.
         It will be important to address this in the near future to enhance performance for the backend.
         Additional information can be found at:
         - HTTP Name attribute: https://opentelemetry.io/docs/specs/semconv/http/http-spans/#name
         - HTTP Attributes: https://opentelemetry.io/docs/specs/semconv/attributes-registry/http/
         */
        let path = request.url?.path ?? url.path
        let name = httpMethod.isEmpty ? path : "\(httpMethod) \(path)"

        // resolve the parent
        let networkSpanParent = dataSource?.networkSpanParent?.currentContext()
        let traceparent = parseTraceparent(of: request)
        let decision = spanParentDecision(for: request, networkSpanParent: networkSpanParent)
        let parent = NetworkSpanParentResolver.resolve(
            decision: decision,
            header: traceparent,
            networkSpanParent: networkSpanParent
        )
        if let invalid = parent.ignoredInvalidParent, didWarnInvalidSpanParent.exchange(true) == false {
            logger.warning(
                "Ignoring invalid network span parent returned by the requests data source: span id '\(invalid.spanId)', trace id '\(invalid.traceId)'. The default parent is used instead. Further invalid parents won't be logged."
            )
        }

        let span = try? otel.createInternalSpan(
            name: name,
            parentContext: parent.context,
            type: .networkRequest,
            attributes: attributes
        )

        if let span {
            // tracing header
            if let tracingHeader = addTracingHeader(task: task, span: span, traceparent: traceparent),
                dataSource?.isNSFEligible == true
            {
                span.setInternalAttribute(
                    key: SpanSemantics.NetworkRequest.keyTracingHeader,
                    value: tracingHeader
                )
            }

            spans.withLock { $0[task] = span }
        }

        return true
    }

    private func finish(task: URLSessionTask, data: Data?, bodySize: Int, error: (any Error)?) {

        // check for ignored task types
        guard shouldIgnoreTask(task) == false else {
            return
        }

        // save a local copy of the task in case it gets released
        guard let taskCopy = task.copy() as? URLSessionTask else {
            return
        }

        // save end time for payload capture
        let embraceEndTime = Date()

        queue.async {
            var capturedBodySize = data?.count ?? bodySize

            // process payload capture
            if self.payloadCaptureHandler.isEnabled() {
                var capturedData = data
                if capturedData == nil {
                    self.capturedDataQueue.sync {
                        capturedData = taskCopy.embraceData
                    }
                }
                capturedBodySize = capturedData?.count ?? bodySize

                self.payloadCaptureHandler.process(
                    request: taskCopy.currentRequest ?? taskCopy.originalRequest,
                    response: taskCopy.response,
                    data: data,
                    error: error,
                    startTime: taskCopy.embraceStartTime,
                    endTime: embraceEndTime
                )
            }

            self.handleTaskFinished(taskCopy, bodySize: capturedBodySize, error: error)
        }
    }

    func finish(task: URLSessionTask, bodySize: Int, error: (any Error)?) {
        finish(task: task, data: nil, bodySize: bodySize, error: error)
    }

    func finish(task: URLSessionTask, data: Data?, error: (any Error)?) {
        finish(task: task, data: data, bodySize: 0, error: error)
    }

    private func handleTaskFinished(_ task: URLSessionTask, bodySize: Int?, error: (any Error)?) {
        // stop if the service is disabled
        guard self.dataSource?.serviceState == .active else {
            return
        }

        // stop if there was no span for this task
        guard let span = self.spans.withLock({ $0.removeValue(forKey: task) }) else {
            return
        }

        // generate attributes from response
        if let response = task.response as? HTTPURLResponse {
            span.setInternalAttribute(
                key: SpanSemantics.NetworkRequest.keyStatusCode,
                value: String(response.statusCode)
            )
        }

        if let bodySize {
            span.setInternalAttribute(
                key: SpanSemantics.NetworkRequest.keyResponseSize,
                value: String(bodySize)
            )
        }

        if let error = error ?? task.error {
            // Should this be something else?
            let nsError = error as NSError
            span.setInternalAttribute(
                key: SpanSemantics.NetworkRequest.keyErrorType,
                value: nsError.domain
            )
            span.setInternalAttribute(
                key: SpanSemantics.NetworkRequest.keyErrorCode,
                value: String(nsError.code)
            )
            span.setInternalAttribute(
                key: SpanSemantics.NetworkRequest.keyErrorMessage,
                value: error.localizedDescription
            )
        }

        span.end()

        // internal notification with the captured request
        Embrace.notificationCenter.post(name: .networkRequestCaptured, object: task)

    }

    func addData(_ data: Data, dataTask: URLSessionDataTask) {
        if payloadCaptureHandler.isEnabled() {
            capturedDataQueue.sync {
                if var previousData = dataTask.embraceData {
                    previousData.append(data)
                    dataTask.embraceData = previousData
                } else {
                    dataTask.embraceData = data
                }
            }
        }
    }

    /// Parses the `traceparent` header of the given request.
    /// A header that isn't well formed is treated as no header, and the first one is logged.
    private func parseTraceparent(of request: URLRequest) -> W3C.ParsedTraceparent? {
        guard let value = request.value(forHTTPHeaderField: W3C.traceparentHeaderName) else {
            return nil
        }

        if let parsed = W3C.parseTraceparent(value) {
            return parsed
        }

        // A broken header usually repeats on every request to the same host, so only the first one is logged.
        if didWarnMalformedTraceparent.exchange(true) == false {
            logger.warning(
                "Ignoring malformed traceparent header on a request to '\(request.url?.host ?? "unknown host")'. Further malformed headers won't be logged."
            )
        }

        return nil
    }

    /// Asks the requests data source for the network span's parent. Every slow call is recorded, and the first one is logged.
    private func spanParentDecision(
        for request: URLRequest,
        networkSpanParent: EmbraceSpanContext?
    ) -> EmbraceNetworkSpanParent {
        guard let requestsDataSource = dataSource?.requestsDataSource else {
            return .default
        }

        let start = uptimeNanoseconds()
        let decision = requestsDataSource.spanParent(for: request, currentParentContext: networkSpanParent)
        let duration = TimeInterval(uptimeNanoseconds() - start) / TimeInterval(NSEC_PER_SEC)

        guard let dataSource, duration > dataSource.spanParentSlowCallThreshold else {
            return decision
        }

        dataSource.recordSlowSpanParentCall(duration: duration)

        if didWarnSlowSpanParentCall.exchange(true) == false {
            logger.warning(
                "URLSessionRequestsDataSource.spanParent(for:currentParentContext:) took \(Int(duration * 1000)) ms for a request to '\(request.url?.host ?? "unknown host")\(request.url?.path ?? "")'. It is called before every captured request starts, so it should return quickly. Further slow calls won't be logged."
            )
        }

        return decision
    }

    /// Writes the network span's `traceparent` header to the task, when injection applies to the request.
    ///
    /// An existing header is replaced. When the network span is in the trace the existing header names,
    /// that header's trace-flags are kept, so the sampling decision made upstream is respected.
    ///
    /// - Returns: The header value written, or `nil` if the header wasn't written.
    func addTracingHeader(task: URLSessionTask, span: EmbraceSpan, traceparent: W3C.ParsedTraceparent?) -> String? {
        guard let request = task.originalRequest else { return nil }
        guard dataSource?.shouldInjectHeader(for: request) == true else { return nil }

        var flags = "01"
        if let traceparent, traceparent.traceId == span.context.traceId {
            flags = traceparent.flags
        }

        let value = W3C.traceparent(traceId: span.context.traceId, spanId: span.context.spanId, flags: flags)
        guard
            EMBRURLSessionTaskHeaderInjector.injectHeader(
                withKey: W3C.traceparentHeaderName,
                value: value,
                into: task
            )
        else {
            return nil
        }
        return value
    }

    func shouldCapture(url: URL) -> Bool {
        guard let list = dataSource?.ignoredURLs else {
            return true
        }

        for str in list {
            if url.absoluteString.contains(str) {
                return false
            }
        }

        return true
    }
}

extension DefaultURLSessionTaskHandler {
    fileprivate static func queue() -> DispatchableQueue {
        .with(label: "com.embrace.URLSessionTaskHandler", qos: .utility)
    }

    fileprivate static func capturedDataQueue() -> DispatchableQueue {
        .with(label: "com.embrace.URLSessionTask.embraceData", qos: .utility)
    }
}

extension URLSessionTaskHandler {
    /// Starts capturing a task created through one of the swizzled `URLSession` task creation methods.
    ///
    /// On watchOS, `URLSession` performs the app's requests through internal sessions, and creates
    /// internal copies of the app's tasks through the same swizzled methods. Those copies are flagged
    /// as ignored here, so they're never captured: the app's own task already has a span.
    ///
    /// - Parameters:
    ///   - task: The task that was just created.
    ///   - session: The session that created it.
    /// - Returns: `true` if the task was captured by this call.
    @discardableResult
    func create(task: URLSessionTask, createdBy session: URLSession) -> Bool {
        #if os(watchOS)
            if session.isWatchOSInternalSession {
                task.embraceIgnored = true
                return false
            }
        #endif

        return create(task: task)
    }
}
