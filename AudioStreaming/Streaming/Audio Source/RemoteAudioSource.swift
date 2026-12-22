//
//  Created by Dimitrios Chatzieleftheriou on 27/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AudioToolbox
import AVFoundation
import Foundation
import Network

enum RemoteAudioSourceError: Error {
    case mp4NotSeekable
    /// A seek the server cannot serve: no range support, and the stream cannot be read from its
    /// start again up to the target (Icecast metadata, a restructured mp4, an invalid offset, or
    /// different content than before)
    case cannotSeek
}

public class RemoteAudioSource: AudioStreamSource {
    /// URLSession's timeout for the requests until the source has received audio data. Long,
    /// because a server that converts the file may need a while before it sends anything.
    static let requestTimeoutInterval: TimeInterval = 60
    /// Time without data, once the open request delivered data, after which it is given up and
    /// retried; also URLSession's timeout for reconnects, once the source has received audio data.
    /// Short enough to detect a dead connection (e.g. after a cell handover) while the buffer still plays.
    static let dataGapTimeoutInterval: TimeInterval = 15
    /// A stream that has not received data for this long is reopened when the network path changes.
    static let stallIntervalForPathChange: TimeInterval = 2
    /// A request that has delivered data for this long counts as recovered: the retry delays start over.
    /// Longer than `dataGapTimeoutInterval`, so a server that keeps stalling keeps its grown delay.
    static let retryBackoffResetInterval: TimeInterval = 30

    public weak var delegate: AudioStreamSourceDelegate?

    public var position: Int {
        return seekOffset + relativePosition
    }

    public var length: Int {
        guard let parsedHeader = parsedHeaderOutput else { return 0 }
        return parsedHeader.fileLength
    }

    private let url: URL
    private let httpMethod: String?
    private let httpBody: Data?
    private let networkingClient: NetworkingClient
    /// Guarded by `requestLock`: opened on the network queue (after the probe), closed on
    /// the player's queue
    private var streamRequest: NetworkDataStream?

    private var additionalRequestHeaders: [String: String]

    private var parsedHeaderOutput: HTTPHeaderParserOutput?
    private var relativePosition: Int
    private var seekOffset: Int
    private var supportsSeek: Bool

    var metadataStreamProcessor: MetadataStreamSource

    private var shouldTryParsingIcycastHeaders: Bool = false
    private let icycastHeadersProcessor: IcycastHeadersProcessor

    public var audioFileHint: AudioFileTypeID {
        guard let output = parsedHeaderOutput, output.typeId != 0 else {
            return audioFileType(fileExtension: url.pathExtension)
        }
        return output.typeId
    }

    private let mp4Restructure: RemoteMp4Restructure

    public let underlyingQueue: DispatchQueue
    let streamOperationQueue: OperationQueue
    let netStatusService: NetStatusProvider
    var waitingForNetwork = false
    let retrierTimeout: Retrier

    private let requestLock = UnfairLock()
    /// The open `bytes=0-1` request before the stream request. Whoever takes it out (its own
    /// answer or `close()`) cancels it and removes it from the client, once.
    private var probeRequest: NetworkDataStream?
    /// The target of a seek turned into a skip; with range support after all (the probe of the
    /// reopen answered 206), it is opened with a range request instead. Read on the network queue.
    private var seekBySkippingTarget: Int?
    /// Detects a dead connection from a gap in the data of the open stream request
    private let dataGapWatch: StreamDataGapWatch
    /// Resumes or seeks a stream without range support; only used on `underlyingQueue`
    private var resumeVerifier = StreamResumeVerifier()

    init(networking: NetworkingClient,
         metadataStreamSource: MetadataStreamSource,
         icycastHeadersProcessor: IcycastHeadersProcessor,
         netStatusProvider: NetStatusProvider,
         retrier: Retrier,
         url: URL,
         httpMethod: String?,
         httpBody: Data?,
         underlyingQueue: DispatchQueue,
         httpHeaders: [String: String],
         dataGapTimeout: TimeInterval = RemoteAudioSource.dataGapTimeoutInterval,
         retryBackoffResetInterval: TimeInterval = RemoteAudioSource.retryBackoffResetInterval)
    {
        networkingClient = networking
        dataGapWatch = StreamDataGapWatch(timeout: dataGapTimeout,
                                          recoveryInterval: retryBackoffResetInterval,
                                          queue: networking.networkQueue)
        metadataStreamProcessor = metadataStreamSource
        self.url = url
        self.httpMethod = httpMethod
        self.httpBody = httpBody
        additionalRequestHeaders = httpHeaders
        relativePosition = 0
        seekOffset = 0
        supportsSeek = false
        netStatusService = netStatusProvider
        self.icycastHeadersProcessor = icycastHeadersProcessor
        self.underlyingQueue = underlyingQueue
        streamOperationQueue = OperationQueue()
        streamOperationQueue.underlyingQueue = underlyingQueue
        streamOperationQueue.maxConcurrentOperationCount = 1
        streamOperationQueue.isSuspended = true
        streamOperationQueue.name = "remote.audio.source.data.stream.queue"
        retrierTimeout = retrier
        mp4Restructure = RemoteMp4Restructure(url: url, networking: networkingClient)
        dataGapWatch.onGap = { [weak self] in
            // As a URLSession timeout would: retry (or wait for the network). The reopen closes the
            // stalled request; cancelling it here would race `close()` on another queue.
            self?.handleFailedStreamEvent(error: URLError(.timedOut))
        }
        startNetworkService()
    }
    
    convenience init(networking: NetworkingClient,
                     url: URL,
                     httpMethod: String?,
                     httpBody: Data?,
                     underlyingQueue: DispatchQueue,
                     httpHeaders: [String: String])
    {
        let metadataParser = MetadataParser()
        let metadataProcessor = MetadataStreamProcessor(parser: metadataParser.eraseToAnyParser())
        let netStatusProvider = NetStatusService(network: NWPathMonitor())
        let icyheaderProcessor = IcycastHeadersProcessor()
        // On the source's queue, where the player calls it too: the retry reopens the source
        let retrierTimeout = Retrier(interval: .seconds(1), maxInterval: 5, underlyingQueue: underlyingQueue)
        self.init(networking: networking,
                  metadataStreamSource: metadataProcessor,
                  icycastHeadersProcessor: icyheaderProcessor,
                  netStatusProvider: netStatusProvider,
                  retrier: retrierTimeout,
                  url: url,
                  httpMethod: httpMethod,
                  httpBody: httpBody,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: httpHeaders)
    }

    convenience init(networking: NetworkingClient,
                     url: URL,
                     underlyingQueue: DispatchQueue,
                     httpHeaders: [String: String])
    {
        self.init(networking: networking,
                  url: url,
                  httpMethod: nil,
                  httpBody: nil,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: httpHeaders)
    }

    convenience init(networking: NetworkingClient,
                     url: URL,
                     underlyingQueue: DispatchQueue)
    {
        self.init(networking: networking,
                  url: url,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: [:])
    }

    public func close() {
        dataGapWatch.stop()
        cancelProbe()
        retrierTimeout.cancel()
        streamOperationQueue.isSuspended = false
        streamOperationQueue.cancelAllOperations()
        let streamTask = requestLock.withLock { () -> NetworkDataStream? in
            defer { streamRequest = nil }
            return streamRequest
        }
        if let streamTask { endOnNetworkQueue(streamTask) }
    }

    /// A seek by the player: a new position, so the retry delays start over
    public func seek(at offset: Int) {
        retrierTimeout.reset()
        reopen(at: offset, skipping: 0)
    }

    /// - Parameter bytesToSkip: Bytes at the start of the stream the player has already read
    private func reopen(at offset: Int, skipping bytesToSkip: Int) {
        close()

        var offset = offset
        var bytesToSkip = bytesToSkip
        var isSeek = false
        if !supportsSeek, offset != 0 {
            // Without range support the server only sends the file from its start: read it from
            // there and drop the bytes before the target. Opening nothing would leave the player
            // waiting for data that never comes, so a seek that cannot be served is an error.
            guard offset > 0, canSkip(to: offset) else {
                dataGapWatch.setSkippingReadBytes(false)
                requestLock.withLock { seekBySkippingTarget = nil }
                resumeVerifier.cancel()
                delegate?.errorOccurred(source: self, error: RemoteAudioSourceError.cannotSeek)
                return
            }
            bytesToSkip = offset
            offset = 0
            isSeek = true
        }

        resumeVerifier.reopen(at: offset, skipping: bytesToSkip, length: length, isSeek: isSeek)
        relativePosition = bytesToSkip
        seekOffset = offset
        dataGapWatch.setSkippingReadBytes(bytesToSkip > 0)
        requestLock.withLock { seekBySkippingTarget = isSeek ? bytesToSkip : nil }

        mp4Restructure.clear()
        metadataStreamProcessor.reset()
        icycastHeadersProcessor.reset()
        shouldTryParsingIcycastHeaders = false

        performOpen(seek: offset)
    }

    public func suspend() {
        streamOperationQueue.isSuspended = true
    }

    public func resume() {
        streamOperationQueue.isSuspended = false
    }

    // MARK: Private

    private func startNetworkService() {
        netStatusService.start { [weak self] connection in
            guard let self = self else { return }
            guard connection.isConnected else { return }
            // On the source's queue, where the player and the retrier reopen it too
            self.underlyingQueue.async { [weak self] in
                guard let self else { return }
                // A new path: the delays grown on the old one do not apply
                if self.waitingForNetwork {
                    self.retrierTimeout.reset()
                    self.reopenAtCurrentPosition()
                    self.waitingForNetwork = false
                } else if self.dataGapWatch.isStalled(for: Self.stallIntervalForPathChange) {
                    // The path changed (new cell, interface or address) while no data arrived:
                    // the open connection is most likely dead, so reopen it instead of waiting for the timeout
                    self.retrierTimeout.reset()
                    self.reopenAtCurrentPosition()
                }
            }
        }
    }

    /// URLSession's timeout for a new request: short for a reconnect to a server with range
    /// support (it sends a file, so a dead path must not hold the reconnect for long), long
    /// otherwise: without range support a reconnect makes a converting server start over.
    var requestTimeout: TimeInterval {
        dataGapWatch.hasReceivedAnyData && supportsSeek ? dataGapWatch.timeout : Self.requestTimeoutInterval
    }

    private func performOpen(seek seekOffset: Int) {
        if seekOffset == 0 {
            initialRequest { [weak self] generation in
                guard let self else { return }
                if self.supportsSeek, let target = self.requestLock.withLock(body: { self.seekBySkippingTarget }) {
                    // The server supports ranges after all: ask for the target instead of
                    // reading everything before it. On the source's queue, like every reopen.
                    self.underlyingQueue.async {
                        guard generation == self.dataGapWatch.currentGeneration else { return }
                        self.reopen(at: target, skipping: 0)
                    }
                    return
                }
                if self.parsedHeaderOutput?.isMp4 == true {
                    self.handleMp4Files(generation: generation)
                } else {
                    self.doPerfomOpen(seek: 0, ifCurrent: generation)
                }
            }
        } else {
            if mp4Restructure.dataOptimized {
                let adjustedOffset = mp4Restructure.seekAdjusted(offset: seekOffset)
                doPerfomOpen(seek: adjustedOffset)
            } else {
                doPerfomOpen(seek: seekOffset)
            }
        }
    }

    /// - Parameter expected: For an open that follows the probe (on the network queue): the
    ///   generation it belongs to. A `close()` in between wins and nothing opens.
    private func doPerfomOpen(seek seekOffset: Int, ifCurrent expected: Int? = nil) {
        let urlRequest = buildUrlRequest(with: url, seekIfNeeded: seekOffset)
        guard let generation = dataGapWatch.start(ifCurrent: expected) else { return }
        let request = networkingClient.stream(request: urlRequest)
        request.responseStream { [weak self, unowned request] event in
            guard let self = self else { return }
            // `close()` cancels on the network queue later: events of the closed request already
            // queued there must not reach a source that was reopened meanwhile
            guard self.requestLock.withLock(body: { self.streamRequest === request }) else { return }
            if self.dataGapWatch.record(event, generation: generation) {
                self.retrierTimeout.reset()
            }
            self.handleResponse(event: event)
        }
        let isCurrent = dataGapWatch.perform(ifCurrent: generation) {
            requestLock.withLock { streamRequest = request }
        }
        guard isCurrent else {
            // Closed while it was set up: it never started
            endOnNetworkQueue(request)
            return
        }
        // On the network queue, like the cancel of `close()`, so the two run in order
        networkingClient.networkQueue.async { request.resume() }

        metadataStreamProcessor.delegate = self
    }

    /// - Parameter completion: Called with the probe's generation when it answered with a usable
    ///   status, on the network queue
    private func initialRequest(completion: @escaping (Int) -> Void) {
        let urlRequest = fetchUrlForPartialContent(with: url)
        let task: NetworkDataStream = networkingClient.stream(request: urlRequest)
        // `close()` (a seek, a skip or a reconnect) advances the generation: an answer after it
        // must not open the stream of a source that was closed
        let generation = dataGapWatch.currentGeneration
        requestLock.withLock { probeRequest = task }
        task.responseStream { [weak self] event in
            guard let self else { return }
            switch event {
            case let .response(urlResponse):
                guard self.takeProbe(task, ifCurrent: generation) else { return }
                // An error status was reported to the delegate already: open nothing
                guard self.parseResponseHeader(response: urlResponse) else { return }
                completion(generation)
            case let .stream(.failure(error)):
                guard self.takeProbe(task, ifCurrent: generation) else { return }
                // Every reconnect starts with this request, so its failure must reach the retry path.
                self.handleFailedStreamEvent(error: error)
            case .complete:
                // Ended without an answer header: nothing was opened, so retry as on a failure
                guard self.takeProbe(task, ifCurrent: generation) else { return }
                self.handleFailedStreamEvent(error: URLError(.zeroByteResource))
            case .stream(.success):
                break
            }
        }.resume()
    }

    /// Takes the probe out, cancels it and removes it from the client.
    /// - Returns: Whether it was still the open probe of the current generation; an answer of a
    ///   probe that was taken out already (by `close()`) is ignored
    private func takeProbe(_ task: NetworkDataStream, ifCurrent generation: Int) -> Bool {
        let taken = requestLock.withLock { () -> Bool in
            guard probeRequest === task else { return false }
            probeRequest = nil
            return true
        }
        // Taken out by `close()` already, which cancelled and removed it
        guard taken else { return false }
        // Runs in the probe's own callback, on the network queue
        task.cancel()
        networkingClient.remove(task: task)
        return generation == dataGapWatch.currentGeneration
    }

    /// Cancels the open probe, if any (`close()`)
    private func cancelProbe() {
        let task = requestLock.withLock { () -> NetworkDataStream? in
            defer { probeRequest = nil }
            return probeRequest
        }
        guard let task else { return }
        endOnNetworkQueue(task)
    }

    /// Cancels a request and removes it from the client on the network queue, where its events
    /// are read: `NetworkDataStream` is not safe to cancel from another thread
    private func endOnNetworkQueue(_ task: NetworkDataStream) {
        let networkingClient = networkingClient
        networkingClient.networkQueue.async {
            task.cancel()
            networkingClient.remove(task: task)
        }
    }

    private func handleMp4Files(generation: Int) {
        mp4Restructure.optimizeIfNeeded { [weak self] result in
            guard let self else { return }
            // Closed while the restructure ran (a skip or seek): open nothing
            guard generation == self.dataGapWatch.currentGeneration else { return }
            switch result {
            case let .success(value):
                if let value {
                    // Checked and enqueued in one locked step: `close()` advances the generation
                    // before it cancels the queued operations, so a close either comes first and
                    // nothing is queued, or comes after and cancels it
                    let isCurrent = self.dataGapWatch.perform(ifCurrent: generation) {
                        self.addStreamOperation {
                            let audioCount = self.processAudio(data: value.initialData)
                            self.relativePosition += audioCount
                        }
                    }
                    guard isCurrent else { return }
                    self.doPerfomOpen(seek: value.mdatOffset, ifCurrent: generation)
                } else {
                    self.doPerfomOpen(seek: 0, ifCurrent: generation)
                }
            case let .failure(failure):
                self.delegate?.errorOccurred(source: self, error: failure)
            }
        }
    }

    // MARK: - Network Handle Methods

    private func handleResponse(event: NetworkDataStream.ResponseEvent) {
        switch event {
        case let .response(urlResponse):
            parseResponseHeader(response: urlResponse)
            streamOperationQueue.isSuspended = false
        case let .stream(.success(response)):
            handleSuccessfulStreamEvent(response: response)
        case let .stream(.failure(error)):
            handleFailedStreamEvent(error: error)
        case let .complete(event):
            if let error = event.error {
                delegate?.errorOccurred(source: self, error: error)
            } else {
                addCompletionOperation { [weak self] in
                    guard let self = self else { return }
                    self.delegate?.endOfFileOccurred(source: self)
                }
            }
        }
    }

    private func handleSuccessfulStreamEvent(response: NetworkDataStream.Response) {
        guard let audioData = response.data else {
            delegate?.errorOccurred(source: self, error: NetworkError.missingData)
            return
        }
        addStreamOperation { [weak self] in
            guard let self = self else { return }
            if self.shouldTryParsingIcycastHeaders {
                let (header, extractedAudio) = self.icycastHeadersProcessor.process(data: audioData)
                if let header = header {
                    self.shouldTryParsingIcycastHeaders = false
                    let parser = IcycastHeaderParser()
                    self.parsedHeaderOutput = parser.parse(input: header)
                    if let metadataStep = self.parsedHeaderOutput?.metadataStep {
                        self.metadataStreamProcessor.metadataAvailable(step: metadataStep)
                    }
                }
                let audioCount = self.processAudio(data: extractedAudio)
                self.relativePosition += audioCount
                return
            }
            let unreadData: Data
            switch self.resumeVerifier.process(audioData, length: self.length) {
            case let .read(data):
                unreadData = data
            case .dropped:
                return
            case let .differs(data):
                // Different content (e.g. a live stream): play the new stream from its start
                self.relativePosition = 0
                unreadData = data
            case .differsAfterDropping:
                // Its start was dropped already: request it again. Not a seek of the player, so
                // the retry delays keep growing.
                self.reopen(at: 0, skipping: 0)
                return
            case .cannotSeek:
                // The player waits for data at the target, which this stream cannot provide
                self.close()
                self.delegate?.errorOccurred(source: self, error: RemoteAudioSourceError.cannotSeek)
                return
            }
            // Data for the player again (the skip is done, or the content differed)
            self.dataGapWatch.setSkippingReadBytes(false)
            if self.seekOffset == 0 {
                // Kept to verify a later resume or seek without range support
                self.resumeVerifier.record(unreadData, at: self.relativePosition, keepingTail: !self.supportsSeek)
            }
            let audioCount = self.processAudio(data: unreadData)
            self.relativePosition += audioCount
        }
    }

    private func handleFailedStreamEvent(error _: Error) {
        if !netStatusService.isConnected {
            waitingForNetwork = true
            return
        }
        waitingForNetwork = false
        retryOnError()
    }

    /// Processing audio data, extracting metadata if needed.
    /// - Parameter data: The audio to be processed
    /// - Returns: An `Int` value representing the amount of audio data bytes.
    private func processAudio(data: Data) -> Int {
        if metadataStreamProcessor.canProcessMetadata {
            let extractedAudioData = metadataStreamProcessor.processMetadata(data: data)
            delegate?.dataAvailable(source: self, data: extractedAudioData)
            return extractedAudioData.count
        } else {
            delegate?.dataAvailable(source: self, data: data)
            return data.count
        }
    }

    /// - Returns: Whether the status is usable; an unusable one was reported to the delegate
    @discardableResult
    private func parseResponseHeader(response: HTTPURLResponse?) -> Bool {
        guard let response = response else { return true }
        let httpStatusCode = response.statusCode
        let parser = HTTPHeaderParser()
        parsedHeaderOutput = parser.parse(input: response)

        if parsedHeaderOutput == nil {
            shouldTryParsingIcycastHeaders = true
            return checkHTTP(statusCode: httpStatusCode)
        }

        if httpStatusCode == 206 {
            supportsSeek = true
        } else if let acceptRanges = parser.value(forHTTPHeaderField: HeaderField.acceptRanges, in: response) {
            supportsSeek = acceptRanges != "none"
        }

        // check to see if we have metadata to process
        if let metadataStep = parsedHeaderOutput?.metadataStep {
            metadataStreamProcessor.metadataAvailable(step: metadataStep)
        }
        return checkHTTP(statusCode: httpStatusCode)
    }

    /// - Returns: Whether the status is usable; an unusable one is reported to the delegate
    @discardableResult
    private func checkHTTP(statusCode: Int) -> Bool {
        // check for error
        if statusCode == 416 { // range not satisfied error
            if length >= 0 { seekOffset = length }
            delegate?.endOfFileOccurred(source: self)
            return false
        } else if statusCode >= 300 {
            delegate?.errorOccurred(
                source: self,
                error: NetworkError.serverError
            )
            return false
        }
        return true
    }

    private func buildUrlRequest(with url: URL, seekIfNeeded seekOffset: Int) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.networkServiceType = .avStreaming
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.timeoutInterval = requestTimeout
        urlRequest.httpMethod = httpMethod
        urlRequest.httpBody = httpBody

        for header in additionalRequestHeaders {
            urlRequest.addValue(header.value, forHTTPHeaderField: header.key)
        }
        urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.addValue("1", forHTTPHeaderField: "Icy-MetaData")
        urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")

        if supportsSeek, seekOffset > 0 {
            urlRequest.addValue("bytes=\(seekOffset)-", forHTTPHeaderField: "Range")
        }
        return urlRequest
    }

    private func fetchUrlForPartialContent(with url: URL) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.networkServiceType = .avStreaming
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.timeoutInterval = requestTimeout
        urlRequest.httpMethod = httpMethod
        urlRequest.httpBody = httpBody

        for header in additionalRequestHeaders {
            urlRequest.addValue(header.value, forHTTPHeaderField: header.key)
        }
        urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.addValue("1", forHTTPHeaderField: "Icy-MetaData")
        urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")
        urlRequest.addValue("bytes=0-1", forHTTPHeaderField: "Range")
        return urlRequest
    }

    private func retryOnError() {
        retrierTimeout.retry { [weak self] in
            self?.scheduleReopenAtCurrentPosition()
        }
    }

    /// Reopens the stream on `underlyingQueue`, where the player reads and seeks it too, so the read
    /// position doesn't change meanwhile. Does nothing if the source was closed or reopened by then.
    private func scheduleReopenAtCurrentPosition() {
        let generation = dataGapWatch.currentGeneration
        underlyingQueue.async { [weak self] in
            guard let self, self.dataGapWatch.currentGeneration == generation else { return }
            self.reopenAtCurrentPosition()
        }
    }

    /// Reopens the stream after a network failure or stall, continuing where the player stopped reading
    /// A reconnect, not a seek: the retry delays keep growing
    private func reopenAtCurrentPosition() {
        if supportsSeek {
            reopen(at: position, skipping: 0)
        } else if canResumeBySkipping {
            // Without range support the stream starts over: drop the bytes already read.
            // The trade-off: everything played so far is downloaded again, which far into a long file
            // on a weak connection can take longer than the buffer lasts. The alternative is to feed
            // the start of the file to the parser in the middle of playback.
            reopen(at: 0, skipping: position)
        } else {
            reopen(at: 0, skipping: 0)
        }
    }

    private var canResumeBySkipping: Bool {
        position > 0 && canSkip(to: position)
    }

    /// Whether the stream can be read from its start again up to `offset`, for a resume and a seek
    /// alike: bytes from the start of the response are bytes of the file (no Icecast metadata or
    /// headers in between, no restructured mp4), and enough of its start is kept to check that the
    /// server sends the same content again.
    private func canSkip(to offset: Int) -> Bool {
        // Only a file, not a live stream (no `Content-Length`): a live stream that repeats the same
        // header on every connection (Ogg Vorbis, FLAC) would pass the head check, and dropping
        // up to the read position would wait in real time for as long as it had been played
        length > 0
            && !metadataStreamProcessor.canProcessMetadata
            && !shouldTryParsingIcycastHeaders
            && !mp4Restructure.dataOptimized
            && resumeVerifier.canVerify(resumeAt: offset)
    }

    // MARK: - Network Stream Operation Queue

    /// Schedules the given block on the stream operation queue
    ///
    /// - Parameter block: A closure to be executed
    private func addStreamOperation(_ block: @escaping () -> Void) {
        let operation = BlockOperation(block: block)
        operation.qualityOfService = .userInitiated
        streamOperationQueue.addOperation(operation)
    }

    /// Schedules the given block on the stream operation queue as a completion
    ///
    /// - Parameter block: A closure to be executed
    private func addCompletionOperation(_ block: @escaping () -> Void) {
        let operation = BlockOperation(block: block)
        operation.queuePriority = .veryLow
        streamOperationQueue.addOperation(operation)
    }
}

extension RemoteAudioSource: MetadataStreamSourceDelegate {
    func didReceiveMetadata(metadata: Result<[String: String], MetadataParsingError>) {
        guard case let .success(data) = metadata else { return }
        delegate?.metadataReceived(data: data)
    }
}
