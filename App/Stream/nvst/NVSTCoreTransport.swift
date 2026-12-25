import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import CxxStdlib
import NVSTNative

final class NvstActiveBundleHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: NvstBundle?

    func set(_ bundle: NvstBundle?) {
        lock.lock()
        storage = bundle
        lock.unlock()
    }

    func get() -> NvstBundle? {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

final class NvstInputState: @unchecked Sendable {
    private let lock = NSLock()
    private var sequence: UInt32 = 0
    private var eventsSent: UInt64 = 0
    private var sendTotalMs: Double = 0
    private var sendPeakMs: Double = 0
    private var gamepadSequences: [UInt16: UInt16] = [:]
    private var connectedGamepadBitmap: UInt16 = 0
    private var registeredGamepadBitmap: UInt16?

    var leftStickDeadzone: Float = 0.12
    var rightStickDeadzone: Float = 0.13

    func nextSequence() -> UInt32 {
        lock.lock()
        defer { lock.unlock() }
        sequence &+= 1
        return sequence
    }

    func nextGamepadSequence(padIndex: UInt16) -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        let seq = (gamepadSequences[padIndex] ?? 0) &+ 1
        gamepadSequences[padIndex] = seq
        return seq
    }

    func setConnectedGamepadBitmap(_ bitmap: UInt16) {
        lock.lock()
        connectedGamepadBitmap = bitmap
        lock.unlock()
    }

    func gamepadRegistrationState() -> (connected: UInt16, needsRegistration: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (connectedGamepadBitmap, registeredGamepadBitmap != connectedGamepadBitmap)
    }

    func noteGamepadRegistration(_ bitmap: UInt16, accepted: Bool) {
        guard accepted else { return }
        lock.lock()
        if connectedGamepadBitmap == bitmap { registeredGamepadBitmap = bitmap }
        lock.unlock()
    }

    func resetGamepadRegistration() {
        lock.lock()
        registeredGamepadBitmap = nil
        lock.unlock()
    }

    func noteSend(durationMs: Double) {
        lock.lock()
        defer { lock.unlock() }
        eventsSent &+= 1
        sendTotalMs += durationMs
        if durationMs > sendPeakMs { sendPeakMs = durationMs }
    }

    private var activeHidSlots: Set<Int> = []
    private var hidSequences: [Int: UInt16] = [:]

    func isHidActive(slot: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeHidSlots.contains(slot)
    }

    func setHidActive(slot: Int, active: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if active {
            activeHidSlots.insert(slot)
        } else {
            activeHidSlots.remove(slot)
            hidSequences.removeValue(forKey: slot)
        }
    }

    func resetHidSlots() {
        lock.lock()
        defer { lock.unlock() }
        activeHidSlots.removeAll()
        hidSequences.removeAll()
    }

    func nextHidSequence(slot: Int) -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        let seq = (hidSequences[slot] ?? 0) &+ 1
        hidSequences[slot] = seq
        return seq
    }

    var totalEventsSent: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return eventsSent
    }
}

final class NvstVideoDropCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: UInt64] = [:]

    func record(_ drop: NvstReceiveDrop) {
        let key: String = switch drop {
        case .reassembly: "reassembly"
        case .unprotectFailed: "srtp-authentication"
        case .replayed: "replay"
        case .malformedPacket: "malformed-packet"
        case .unexpectedSSRC: "unexpected-ssrc"
        case .staleSequence: "stale-sequence"
        case .duplicateSequence: "duplicate-sequence"
        }
        lock.lock()
        counts[key, default: 0] &+= 1
        lock.unlock()
    }

    var snapshot: [String: UInt64] {
        lock.lock()
        defer { lock.unlock() }
        return counts
    }
}

public actor NVSTCoreTransport: NativeNVSTTransport {
    nonisolated let activeBundleHolder = NvstActiveBundleHolder()
    nonisolated let inputState = NvstInputState()
    nonisolated let videoDropCounters = NvstVideoDropCounters()

    public static var forcesLegacyPath: Bool {
        ProcessInfo.processInfo.environment["PIXELNOW_NVST_LEGACY_ANNOUNCE"] == "1"
    }


    public typealias PixelBufferSink = @Sendable (CVPixelBuffer, CMTime, Bool, NvstVideoFrameLifecycle) -> Void

    let pixelBufferSink: PixelBufferSink?

    nonisolated let recorder = StreamRecorder()

    let logger: (@Sendable (String) -> Void)?
    private let controlTimeout: Duration
    var reserver: NvstLocalBundleReserver?
    var session: NvstRtspSession?
    var receiver: NVSTWireReceiver?
    var bundle: NvstBundle?
    var feedbackSender: NvstFeedbackSender?
    var qosManager: NvstQosManager?
    var streamProcessor: NvstStreamProcessor?
    var decoder: NvstVideoToolboxDecoder?

    var videoPipeline: NvstVideoPipeline?
    var displayVsyncMicroseconds: UInt32 = 0
    var presentationConfiguration = NvstClientDJBConfig()

    public func configurePresentation(_ configuration: NvstClientDJBConfig) {
        presentationConfiguration = configuration
        videoPipeline?.configurePresentation(configuration)
    }

    public func updateDisplayInterval(microseconds: UInt32) {
        displayVsyncMicroseconds = microseconds
        videoPipeline?.updateDisplayInterval(microseconds: microseconds)
    }

    nonisolated let clock = NvstSessionClock()

    var mediaFrameContinuation: AsyncStream<NativeNVSTVideoFrame>.Continuation?
    var mediaForwardingTask: Task<Void, Never>?
    private var connection: NativeNVSTTransportConnection?
    var terminationContinuation: AsyncStream<NativeNVSTTransportTermination>.Continuation?
    private var terminationStream: AsyncStream<NativeNVSTTransportTermination>?
    var controlKeepAliveFailureCount = 0
    var lastHandoff: NVSTVideoHandoff?
    var isResumingCloudSession = false
    var didReceiveSeatTermination = false
    var didSendDisconnectNotification = false
    private var heartbeatTask: Task<Void, Never>?
    var controlKeepAliveTask: Task<Void, Never>?
    var qosFeedbackTask: Task<Void, Never>?
    var qosSequence: UInt32 = 0
    var lastNetworkLinkObservation: UInt64?
    var lastQosBytesReceived: UInt64 = 0
    var lastQosDelayMicroseconds: UInt32 = 0
    /// Incremented each time installBundleHandlers is called.  Every callback closure
    /// captures the generation at install time; if the generation has advanced by the
    /// time the closure fires, the bundle that installed it has been torn down and the
    /// callback is silently discarded.
    var bundleGeneration: UInt64 = 0

    static let targetFrameTimeMicroseconds: UInt32 = 16000

    var sessionFrameTimeMicroseconds: UInt32 {
        guard let fps = negotiatedFps, fps > 0 else { return Self.targetFrameTimeMicroseconds }
        return UInt32(1_000_000 / fps)
    }
    var remoteAudioTrackCount = 0

    var microphoneConfiguration: NativeNVSTMicrophoneConfiguration?

    var microphoneNegotiated = false
    var microphoneSenderSsrc: UInt32?

    var microphoneOfferedOnBundle = false

    var negotiatedFps: Int?

    var sessionServerLocation: String?

    var lastAudioJitterSample: (delaySeconds: Double, emitted: UInt64)?

    var lastAudioJitterBufferMilliseconds = -1.0

    var sessionGPUType: String?

    var latestSeatStats: NvstSeatStats?
    private var seatStatsReceived = 0

    func recordSeatStats(_ stats: NvstSeatStats) {
        latestSeatStats = stats
        seatStatsReceived += 1
        if seatStatsReceived <= 5 || seatStatsReceived % 60 == 0 {
            logger?("NVST \(stats.summary) n=\(seatStatsReceived)")
        }
    }
    var textCharactersTyped = 0
    var textBytesDropped = 0

    var gamepadSequences: [UInt16: UInt16] = [:]

    var registeredGamepadBitmap: UInt16?

    var connectedGamepadIndices: Set<Int> = []
    var didRegisterGamepad: Bool { registeredGamepadBitmap != nil }
    var gamepadPacketsSent = 0
    var gamepadSendFailures = 0

    var gamepadPacketsDroppedForUnannouncedPad = 0

    /// Player-index slots for which the seat has confirmed HID device registration via ChangeResponse.
    /// Only slots present here send HID reports; everything else falls through to XInput.
    var hidPassthroughActive: Set<Int> = []

    /// Per-slot HID send sequence counter (UInt16 wrapping). Keyed by player index.
    var hidSequences: [Int: UInt16] = [:]

    /// Slots where a ChangeEvent (.added) has been sent and we are waiting for the ChangeResponse.
    var pendingHidRegistrations: Set<Int> = []

    /// The most recent HID capability advertisement from the seat. nil = seat has not sent one;
    /// the safe-approach gate keeps hidPassthroughActive empty until this is populated.
    var seatHidCapability: NvstHidPassthrough.SeatCapability? = NvstHidPassthrough.SeatCapability(raw: 4)

    var hidReportsSent = 0
    var hidReportFailures = 0

    func seedGamepadSequenceForTesting(pad: UInt16, sequence: UInt16) {
        gamepadSequences[pad] = sequence
    }

    func seedMicrophoneBundleForTesting(negotiated: Bool) {
        if bundle == nil {
            bundle = NvstBundle(
                handoff: NVSTVideoHandoff(
                    clientUDPPort: 0, videoPeerIP: "10.20.30.40", videoPeerPort: 5004,
                    srtpProfile: .aeadAes256Gcm8,
                    srtpAESKey: Data(repeating: 0xab, count: 32), srtpSalt: Data(repeating: 0x9e, count: 12),
                    codec: .h264, rtpPayloadType: 96, rtpSSRC: 0,
                    reorderWindowPackets: 32, maxAccessUnitBytes: 1024, timeoutMilliseconds: 5000,
                    pingVersion: 6, pingPayload: "PING", mjolnirUDPPort: 0,
                    iceCredentials: nil),
                preferredLocalAddress: nil)
        }
        microphoneNegotiated = negotiated
    }
    var didActivateInput = false
    var qosReportsSent = 0
    var qosReportFailures = 0
    var rtpStatsReportsSent = 0
    var controlStatsReportsSent = 0
    var lastRtpStatsFrame: UInt64 = 0
    var controlStatsLastSentAt: Date?
    var lastIdrRequestAt: UInt64?
    var isWaitingForIdr = false
    var idrRequestsSent = 0
    var lastInvalidationAt: UInt64?
    var pendingInvalidationFirst: UInt64?
    var pendingInvalidationLast: UInt64?
    var lastRecoveryFrameIndex: UInt64?
    var invalidationFlushTask: Task<Void, Never>?
    var invalidationsSent = 0
    var inputEventsSent = 0
    var inputSequence: UInt16 = 0
    var didAnnounceClientState = false

    var sessionStartedAt: Date? { clock.startDate }

    var isTornDown = false

    private let configuredFps: Int?

    let configuredMaxBitrateKbps: Int?

    let configuredColorQuality: String?
    let configuredGameVolume: Double?
    let configuredL4SEnabled: Bool
    let configuredLeftStickDeadzone: Float
    let configuredRightStickDeadzone: Float

    var configuredAudioChannels: Int = 2

    public init(pixelBufferSink: PixelBufferSink? = nil,
                configuredFps: Int? = nil,
                configuredMaxBitrateKbps: Int? = nil,
                configuredColorQuality: String? = nil,
                configuredGameVolume: Double? = nil,
                configuredL4SEnabled: Bool = false,
                configuredLeftStickDeadzone: Float = 0.12,
                configuredRightStickDeadzone: Float = 0.13,
                logger: (@Sendable (String) -> Void)? = nil,
                controlTimeout: Duration = .seconds(20)) {
        self.pixelBufferSink = pixelBufferSink
        self.configuredFps = configuredFps
        self.configuredMaxBitrateKbps = configuredMaxBitrateKbps
        self.configuredColorQuality = configuredColorQuality
        self.configuredGameVolume = configuredGameVolume
        self.configuredL4SEnabled = configuredL4SEnabled
        self.configuredLeftStickDeadzone = min(max(configuredLeftStickDeadzone, 0), 0.5)
        self.configuredRightStickDeadzone = min(max(configuredRightStickDeadzone, 0), 0.5)
        self.logger = logger
        self.controlTimeout = controlTimeout
        inputState.leftStickDeadzone = self.configuredLeftStickDeadzone
        inputState.rightStickDeadzone = self.configuredRightStickDeadzone
    }

    public func prepare() async throws {
        let transport = pixelnow.SctpTransport(pixelnow.SctpConfiguration())
        guard transport.valid() else { throw NvstBundle.BundleError.transport(String(transport.errorDescription())) }
    }

    public var isInputActivated: Bool { didActivateInput }
    public func connect(allocation: NativeNVSTSessionAllocation, mediaReceiver: any NativeNVSTMediaReceiver) async throws -> NativeNVSTTransportConnection {
        guard connection == nil else { throw NativeNVSTError.alreadyRunning }
        isTornDown = false
        isResumingCloudSession = allocation.isResume
        didReceiveSeatTermination = false
        didSendDisconnectNotification = false

        let endpoints = NvstRtspEndpoints.collect(
            rawSessionJSON: allocation.rawSessionJSON,
            fallbackHost: Self.host(from: allocation.signalingServer),
            allowsAssumedControlPort: !allocation.isResume
        )
        // On resume the assumed :322 fallback is intentionally suppressed above so that a
        // fresh session does not accidentally land on a stale seat.  However if the session
        // JSON's connectionInfo is absent or incomplete the list will be empty and the
        // transport would fail hard before even attempting RTSP.  Re-collect with the
        // fallback enabled whenever the first pass yields nothing, so a resume that
        // arrives before connectionInfo is fully populated still has a candidate to try.
        let resolvedEndpoints: [String]
        if endpoints.isEmpty && allocation.isResume {
            resolvedEndpoints = NvstRtspEndpoints.collect(
                rawSessionJSON: allocation.rawSessionJSON,
                fallbackHost: Self.host(from: allocation.signalingServer),
                allowsAssumedControlPort: true
            )
            logger?("NVST resume: connectionInfo yielded no endpoints; retrying with assumed :322 fallback")
        } else {
            resolvedEndpoints = endpoints
        }
        guard !resolvedEndpoints.isEmpty else {
            throw NativeNVSTError.transportFailed(allocation.isResume
                ? "This session has not published an RTSPS control endpoint, so the seat has not finished handing it over to this device."
                : "This session provided no RTSPS control endpoint, so NVST cannot be negotiated.")
        }
        sessionServerLocation = Self.sessionServerLocation(for: allocation)
        sessionGPUType = Self.sessionGPUType(for: allocation)
        let profile = Self.resolvedStreamProfile(allocation: allocation,
                                                 configuredFps: configuredFps,
                                                 configuredMaxBitrateKbps: configuredMaxBitrateKbps)
        let audioChannels = Self.sessionAudioChannels(from: allocation)
        self.configuredAudioChannels = audioChannels
        negotiatedFps = profile.fps
        negotiatedResolution = profile.resolution
        negotiatedCodec = profile.codec
        appliedMaximumBitrateKbps = profile.maximumBitrateKbps.map { UInt32(clamping: $0) }

        logger?("NVST profile fps=\(profile.fps.map(String.init) ?? "nil") resolution=\(profile.resolution ?? "nil")"
                + " codec=\(profile.codec ?? "nil") audioChannels=\(audioChannels) pacingTargetUs=\(sessionFrameTimeMicroseconds) maxKbps=\(profile.maximumBitrateKbps.map(String.init) ?? "nil") initKbps=\(profile.bitrateKbps.map(String.init) ?? "nil")")


        let stream = AsyncStream<NativeNVSTTransportTermination>.makeStream()
        terminationStream = stream.stream
        terminationContinuation = stream.continuation

        let reserver = NvstLocalBundleReserver(bundleProvider: { [weak self] handoff, microphoneOfferedOnBundle in
            guard let self else { throw NvstBundle.BundleError.transport("Transport was released during negotiation") }
            return try await self.bringUpBundle(handoff: handoff, microphoneOfferedOnBundle: microphoneOfferedOnBundle)
        })
        self.reserver = reserver
        let logger = self.logger
        let negotiator = NvstRtspNegotiator(reserver: reserver, logger: logger)
        let payload = NativeNVSTSessionPayload(allocation: allocation)
        let input = negotiationInput(sessionID: payload.sessionIdentifier, endpoints: resolvedEndpoints, profile: profile)

        let negotiated: NvstRtspSession
        do {
            negotiated = try await negotiator.negotiate(
                input,
                onVideoReady: { [weak self] handoff in
                    try await self?.startVideo(handoff: handoff, mediaReceiver: mediaReceiver)
                },
                onAnnounceReady: { [weak self] _ in
                    await self?.punchVideoSocketBeforePlay()
                }
            )
        } catch {
            await teardown(reason: "negotiation failed", keepSessionAlive: allocation.isResume)
            throw NativeNVSTError.transportFailed(error.localizedDescription)
        }
        session = negotiated
        logger?("NVST Bifrost-free session established (steps: \(negotiated.steps.joined(separator: " → ")))")

        startHeartbeat()
        try await prepare()
        let established = NativeNVSTTransportConnection(session: allocation.session)
        connection = established
        return established
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                await self.logCounters()
            }
        }
    }

    private func logCountersSync() {
        guard let receiver else { return }
        let stats = receiver.stats

        let mediaNow = Double(stats.lastRtpTimestamp &- (stats.firstRtpTimestamp ?? 0)) / Double(NvstVideoToolboxDecoder.clockRate)
        let dFrames = stats.framesEmitted &- lastSummaryFrames
        let dMedia = mediaNow - lastSummaryMediaSeconds
        if dMedia > 0.25, dFrames > 0 {
            let intervalFps = Double(dFrames) / dMedia
            if intervalFps.isFinite, intervalFps > peakIntervalFps { peakIntervalFps = intervalFps }
        }
        lastSummaryFrames = stats.framesEmitted
        lastSummaryMediaSeconds = mediaNow
        if let maxBucket = stats.frameBytesPerSecond.max() {
            let mbps = Double(maxBucket) * 8 / 1_000_000
            if mbps > peakIntervalMbps { peakIntervalMbps = mbps }
        }

        let meanFrameBytes = stats.framesEmitted > 0 ? Double(stats.bytesReceived) / Double(stats.framesEmitted) : 0
        logger?(String(format: "NVST BITRATE meanFrameBytes=%.0f frames=%llu targetMbps=%@ decoderOutput=%@ bitstream=%@",
                       meanFrameBytes, stats.framesEmitted,
                       configuredMaxBitrateKbps.map { String(format: "%.0f", Double($0) / 1000) } ?? "-",
                       decoder?.outputPixelFormatName ?? "-",
                       decoder?.bitstreamFormat?.summary ?? "-"))
        logger?(String(format: "NVST SESSION SUMMARY peakStreamFps=%.1f peakStreamMbps=%.1f negFps=%@ effectiveMaxKbps=%@",
                       peakIntervalFps, peakIntervalMbps,
                       negotiatedFps.map(String.init) ?? "nil",
                       appliedMaximumBitrateKbps.map(String.init) ?? "unknown"))
        let video = videoPipeline?.snapshot ?? NvstVideoPipeline.Counters()
        logger?("NVST counters auth=\(stats.authenticatedPackets) fec=\(stats.fecPackets) dropped=\(stats.droppedPackets) rtpLoss=\(stats.finalizedLossPackets) frames=\(stats.framesEmitted) keyframes=\(stats.keyframesEmitted) recoveries=\(stats.recoveries) sofFlagged=\(stats.startOfFrameFlagged) sofOk=\(stats.startOfFrameAccepted) abandoned=\(stats.abandonedFrames) rrFail=\(stats.receiverReportFailures)\(stats.lastReceiverReportFailure.map { " rrErr=\($0)" } ?? "") multiBlock=\(stats.multiBlockPackets) maxBlock=\(stats.highestFecLastBlock) decoded=\(decoder?.decodedFrameCount ?? 0) decodeFailed=\(decoder?.failedFrameCount ?? 0) decodeErr=\(decoder?.failureStatusSummary ?? "-") noParamSets=\(video.missingParameterSetFrames) idrOut=\(idrRequestsSent) invalidOut=\(invalidationsSent) inputOut=\(inputEventsSent) padOut=\(gamepadPacketsSent) padFail=\(gamepadSendFailures) padDropped=\(gamepadPacketsDroppedForUnannouncedPad) padReg=\(didRegisterGamepad) textTyped=\(textCharactersTyped) textDroppedBytes=\(textBytesDropped) inputReady=\(bundle?.isInputReady == true) rrOut=\(stats.receiverReportsSent) frac=\(stats.lastFractionLost) lost=\(stats.lastCumulativeLost) jitter=\(stats.lastJitter) seqSpan=\(stats.sequenceSpan) negFps=\(negotiatedFps.map(String.init) ?? "nil") mediaSeconds=\(String(format: "%.2f", Double(stats.lastRtpTimestamp &- (stats.firstRtpTimestamp ?? 0)) / Double(NvstVideoToolboxDecoder.clockRate))) fidxChanges=\(stats.frameIndexChanges) maxFrame=\(stats.maxFrameBytesPerSecond.map { String($0) }.joined(separator: ",")) bytesPerSec=\(stats.frameBytesPerSecond.map { String($0 / 1000) }.joined(separator: ",")) fpsPerSec=\(stats.framesPerSecond.map(String.init).joined(separator: ",")) paceOut=\(video.pacingReportsSent) paceFail=\(video.pacingReportFailures) ackOut=\(video.frameAcksSent) ackFail=\(video.frameAckFailures) qosOut=\(qosReportsSent) qosFail=\(qosReportFailures) rtpStatsOut=\(rtpStatsReportsSent) ccStatsOut=\(controlStatsReportsSent) ssrc=\(stats.boundSSRC.map { String(format: "0x%08x", $0) } ?? "-")")

        logger?(String(format: "NVST frame stages slow=%d frames=%llu lastLatency=%.1fms inputSendTotal=%.0fms inputSendPeak=%.1fms",
                       video.slowFrames, video.framesHandled,
                       video.lastDecodeLatencyMilliseconds,
                       inputSendTotalMs, inputSendPeakMs)
                + " \(video.timingSummary)"
                + " decoderSessions=\(decoder?.sessionCreationCount ?? 0)"
                + " hwDecode=\(decoder?.isHardwareAccelerated == true)"
                + " decode\(decoder?.stageTimingSummary ?? "-")")
    }

    private func logCounters() async {
        guard let receiver else { return }
        logCountersSync()
        let audio = await bundle?.audioReception()
        logger?("NVST audio tracks=\(bundle?.remoteAudioTrackCount ?? 0) pktIn=\(audio?.packets ?? 0) bytesIn=\(audio?.bytes ?? 0)"
                + " samples=\(audio?.samples ?? 0) concealed=\(audio?.concealed ?? 0) discarded=\(audio?.discarded ?? 0) ssrc=\(audio?.ssrc.map(String.init) ?? "-")")
        let stats = receiver.stats
        await logHudCounters(receiver: receiver, stats: stats)
    }

    func logHudCounters(receiver: NVSTWireReceiver, stats: NvstReceiverStats) async {

        bundle?.refreshTransportStatistics()
        let keepAlive = await session?.controlKeepAliveSummary() ?? ""
        let recoveryTiming = qosManager?.snapshot()
        logger?(String(format: "NVST hud rtt=%.1fms rttSource=sctp-srtt rttEma=%.1fms rtdMax=%.1fms nackRtt=%.1fms mjolnirRtt=%.1fms ctrl[%@] jitter=%.1fms decodedRes=%@ negotiatedRes=%@ gameFps=%.1f audioJb=%.1fms",
                       bundle?.roundTripMilliseconds ?? -1,
                       recoveryTiming?.rttEmaMs ?? -1,
                       recoveryTiming?.rtdMs ?? -1,
                       qosManager?.retransmissionRoundTripMilliseconds ?? -1,
                       receiver.roundTripMilliseconds,
                       keepAlive,
                       Double(stats.lastJitter) * 1000 / Double(NvstVideoToolboxDecoder.clockRate),
                       decoder?.decodedResolution ?? "-",
                       negotiatedResolution ?? "-",
                       latestSeatStats?.gameFramesPerSecond ?? -1,
                       lastAudioJitterBufferMilliseconds))

        logger?("NVST mjolnir \(receiver.inbound.summary) rcvbuf=\(receiver.receiveBufferBytes)"
                + " replayRejected=\(stats.replayRejectedPackets) unprotectFailed=\(stats.unprotectFailedPackets) late=\(stats.latePackets) duplicates=\(stats.duplicatePackets)"
                + " perPacket[\(receiver.processStageTimings.summary(packets: stats.authenticatedPackets + stats.droppedPackets))]"
                + " \(receiver.fecFindings.summary)"
                + " nacks=\(receiver.nackSummary.requests)/\(receiver.nackSummary.packets)pkt")
        if let bundle {
            logger?("NVST bundle \(bundle.diagnosticSummary) reportsSent=\(feedbackSender?.sentReportCount ?? 0)")
        }
        if let sender = feedbackSender, let ssrc = receiver.stats.boundSSRC {
            sender.updateMediaSSRC(ssrc)
            sender.updateMediaState(highestExtendedSequence: receiver.stats.highestSequence,
                                    cumulativeLost: receiver.stats.lastCumulativeLost,
                                    fractionLost: receiver.stats.lastFractionLost,
                                    interarrivalJitter: receiver.stats.lastJitter)
        }
    }

    public func startRecording(configuration: StreamRecordingConfiguration) async {
        recorder.start(configuration: configuration)
        logger?("NVST recording started \(configuration.width)x\(configuration.height)@\(configuration.fps)")
    }

    public func stopRecording() async {
        recorder.stop()
    }

    public func setRecordingStatusHandler(_ handler: (@MainActor @Sendable (StreamRecordingStatus) -> Void)?) async {
        recorder.onStatusChanged = handler
    }

    nonisolated public func appendEnhancedPixelBuffer(_ pixelBuffer: CVPixelBuffer) {
        recorder.appendEnhancedPixelBuffer(pixelBuffer)
    }

    public func disconnect() async {
        await disconnect(keepSessionAlive: false)
    }

    public func disconnect(keepSessionAlive: Bool) async {
        recorder.stop()
        await teardown(reason: "disconnect", keepSessionAlive: keepSessionAlive)
    }

    public func disconnectForApplicationTermination() async {
        recorder.stop()
        await teardown(reason: "application termination", keepSessionAlive: true)
    }

    public func disconnectForStartCancellation() async {
        recorder.stop()
        await teardown(reason: "start cancellation", keepSessionAlive: isResumingCloudSession)
    }

    public func resetForRecovery() async {
        recorder.stop()
        await teardown(reason: "recovery", keepSessionAlive: true)
    }

    public func hasReceivedVideoFrame() async -> Bool {
        (receiver?.stats.framesEmitted ?? 0) > 0
    }

    public func terminalEvents() async -> AsyncStream<NativeNVSTTransportTermination> {
        terminationStream ?? AsyncStream { $0.finish() }
    }

    public func diagnosticMetadata() async -> [String: String] {
        let stats = receiver?.stats
        var metadata: [String: String] = [
            "transport": "nvst-bifrost-free",
            "nvidiaLibraries": "none",
            "rtspSession": session?.sessionIdentifier ?? "-",
            "rtspSteps": session?.steps.joined(separator: ",") ?? "-",
            "videoPeer": lastHandoff.map { "\($0.videoPeerIP):\($0.videoPeerPort)" } ?? "-",
            "mjolnirPort": lastHandoff.flatMap { $0.mjolnirUDPPort.map(String.init) } ?? "-",
            "srtpProfile": lastHandoff?.srtpProfile.rawValue ?? "-",
            "codec": lastHandoff?.codec.rawValue ?? "-",
            "authenticatedPackets": String(stats?.authenticatedPackets ?? 0),
            "fecPackets": String(stats?.fecPackets ?? 0),
            "droppedPackets": String(stats?.droppedPackets ?? 0),
            "framesAssembled": String(stats?.framesEmitted ?? 0),
            "keyframes": String(stats?.keyframesEmitted ?? 0),
            "recoveries": String(stats?.recoveries ?? 0),
            "framesDecoded": String(decoder?.decodedFrameCount ?? 0),
            "framesFailed": String(decoder?.failedFrameCount ?? 0),
            "mjolnirInbound": receiver?.inbound.summary ?? "-",
            "hapticEvents": String(hapticEventsReceived),
            "hdrMode": lastHdrMode?.summary ?? "-",
            "bundle": bundle?.diagnosticSummary ?? "-",
        ]
        metadata["unprotectFailedPackets"] = String(stats?.unprotectFailedPackets ?? 0)
        metadata["replayRejectedPackets"] = String(stats?.replayRejectedPackets ?? 0)
        metadata["latePackets"] = String(stats?.latePackets ?? 0)
        metadata["duplicatePackets"] = String(stats?.duplicatePackets ?? 0)
        metadata["abandonedFrames"] = String(stats?.abandonedFrames ?? 0)
        metadata["decodeFailureStatus"] = decoder?.failureStatusSummary ?? "-"
        for (reason, count) in videoDropCounters.snapshot {
            metadata["videoDrop.\(reason)"] = String(count)
        }
        return metadata
    }

    public func sendRecoveryMode(enabled: Bool) async {
        if enabled {
            requestKeyframeOverControlChannel()
        }
    }

    var inputSendTotalMs = 0.0
    var inputSendPeakMs = 0.0
    var appliedMaximumBitrateKbps: UInt32?
    var lastSnapshotAt: UInt64?
    var lastSnapshotFrames: UInt64 = 0
    var lastSnapshotBytes: UInt64 = 0
    var lastSnapshotPackets: UInt64 = 0
    var lastSnapshotLost: UInt64 = 0
    private var peakIntervalFps: Double = 0
    private var peakIntervalMbps: Double = 0
    private var lastSummaryFrames: UInt64 = 0
    private var lastSummaryMediaSeconds: Double = 0
    var negotiatedResolution: String?
    var negotiatedCodec: String?

    public internal(set) var remoteCursorVisible: Bool?
    var didDisableCursorCapture = false

    public internal(set) var onRemoteCursorVisibilityChanged: (@MainActor @Sendable (Bool) -> Void)?
    public internal(set) var onRemoteCursorChanged: (@MainActor @Sendable (NvstRemoteCursor) -> Void)?
    public internal(set) var onRemoteCursorCaptureChanged: (@MainActor @Sendable (Bool) -> Void)?
    var cursorCaptureWatchdogTask: Task<Void, Never>?

    static let cursorCaptureWatchdogDelay: Duration = .seconds(3)

    func startCursorCaptureWatchdog() {
        guard !isTornDown, cursorCaptureWatchdogTask == nil else { return }
        cursorCaptureWatchdogTask = Task { [weak self] in
            try? await Task.sleep(for: Self.cursorCaptureWatchdogDelay)
            guard !Task.isCancelled else { return }
            await self?.disableCursorCaptureAfterSilentSeat()
        }
    }

    func cancelCursorCaptureWatchdog() {
        cursorCaptureWatchdogTask?.cancel()
        cursorCaptureWatchdogTask = nil
    }

    func disableCursorCaptureAfterSilentSeat() {
        cancelCursorCaptureWatchdog()
        guard !isTornDown, !didDisableCursorCapture else { return }
        didDisableCursorCapture = true
        let sent = bundle?.sendControl(NvstInputActivation.mouseCursorCapture(isEnabled: false)) ?? false
        notifySeatCompositesCursor(false)
        let seconds = Self.cursorCaptureWatchdogDelay.components.seconds
        logger?("NVST no seat cursor notification in \(seconds)s; server-composited cursor disabled sent=\(sent)")
    }

    func notifySeatCompositesCursor(_ isCompositing: Bool) {
        guard let notify = onRemoteCursorCaptureChanged else { return }
        Task { @MainActor in notify(isCompositing) }
    }

    public internal(set) var onHapticEvents: (@MainActor @Sendable ([NvstHapticEvent]) -> Void)?
    var hapticEventsReceived: UInt64 = 0

    public internal(set) var onHdrModeChanged: (@MainActor @Sendable (NvstHdrModeNotification) -> Void)?
    public internal(set) var lastHdrMode: NvstHdrModeNotification?

    public internal(set) var onSessionLimitUpdate: (@MainActor @Sendable (StreamSessionLimitUpdate) -> Void)?

    static func resolvedStreamProfile(allocation: NativeNVSTSessionAllocation,
                                              configuredFps: Int?,
                                              configuredMaxBitrateKbps: Int?) -> StreamProfile {
        var profile = Self.streamProfile(from: allocation)

        if let configuredFps, configuredFps > 0 { profile.fps = configuredFps }
        if let configuredMaxBitrateKbps, configuredMaxBitrateKbps > 0 {
            profile.maximumBitrateKbps = configuredMaxBitrateKbps

        }

        if let override = ProcessInfo.processInfo.environment["PIXELNOW_NVST_INITIAL_KBPS"].flatMap(Int.init),
           override > 0 {
            profile.bitrateKbps = override
        }
        if let initial = profile.bitrateKbps, let maximum = profile.maximumBitrateKbps {
            profile.bitrateKbps = min(initial, maximum)
        }
        return profile
    }

}

extension NVSTCoreTransport {

    func negotiationInput(sessionID: String, endpoints: [String], profile: StreamProfile) -> NvstRtspNegotiationInput {
        NvstRtspNegotiationInput(
            sessionID: sessionID,
            rtspsEndpoints: endpoints,
            resolution: profile.resolution,
            fps: profile.fps,
            codec: profile.codec,
            bitrateKbps: profile.bitrateKbps,
            maximumBitrateKbps: profile.maximumBitrateKbps,
            colorQuality: configuredColorQuality,
            audioChannels: configuredAudioChannels,
            timeout: controlTimeout,

            rtcpOnSctp: false,
            forcesLegacyPath: Self.forcesLegacyPath,
            disablesOwdCongestionControl: !Self.usesOwdCongestionControl,
            announcesExtendedSettings: Self.announcesExtendedSettings,
            echoesOfferedAttributes: Self.echoesOfferedAttributes,
            announceOverrides: Self.announceOverridesFromEnvironment(logger: logger)
        )
    }

    static func announceOverridesFromEnvironment(logger: (@Sendable (String) -> Void)?) -> [(String, String)] {
        guard let raw = ProcessInfo.processInfo.environment["PIXELNOW_NVST_ANNOUNCE_OVERRIDES"], !raw.isEmpty else { return [] }
        let pairs = raw.split(separator: ";").compactMap { entry -> (String, String)? in
            let parts = entry.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, !parts[0].isEmpty else { return nil }
            let name = parts[0].hasPrefix("x-nv-") ? parts[0] : "x-nv-" + parts[0]
            return (name, parts[1])
        }
        logger?("NVST announce overrides (harness): " + pairs.map { "\($0.0)=\($0.1)" }.joined(separator: " "))
        return pairs
    }

    func teardown(reason: String, keepSessionAlive: Bool) async {
        if !didSendDisconnectNotification, let bundle {
            didSendDisconnectNotification = true
            if !didReceiveSeatTermination {
                let sent = bundle.sendControl(.disconnectNotification(keepSessionAlive: keepSessionAlive))
                logger?("NVST disconnect notification keepSessionAlive=\(keepSessionAlive) sent=\(sent) reason=\(reason)")
            }
        }
        isTornDown = true
        cancelCursorCaptureWatchdog()
        heartbeatTask?.cancel()
        heartbeatTask = nil
        invalidationFlushTask?.cancel()
        invalidationFlushTask = nil
        pendingInvalidationFirst = nil
        pendingInvalidationLast = nil

        didActivateInput = false
        didAnnounceClientState = false
        registeredGamepadBitmap = nil
        inputState.resetGamepadRegistration()
        hidPassthroughActive.removeAll()
        hidSequences.removeAll()
        pendingHidRegistrations.removeAll()
        seatHidCapability = nil
        inputState.resetHidSlots()
        hidReportsSent = 0
        hidReportFailures = 0
        didDisableCursorCapture = false
        remoteCursorVisible = nil
        lastSnapshotAt = nil
        lastSnapshotFrames = 0
        lastSnapshotBytes = 0
        lastSnapshotPackets = 0
        lastSnapshotLost = 0
        lastAudioJitterSample = nil
        latestSeatStats = nil
        qosSequence = 0
        lastNetworkLinkObservation = nil
        lastQosBytesReceived = 0
        lastQosDelayMicroseconds = 0
        qosReportsSent = 0
        qosReportFailures = 0
        rtpStatsReportsSent = 0
        controlStatsReportsSent = 0
        lastRtpStatsFrame = 0
        controlStatsLastSentAt = nil
        lastIdrRequestAt = nil
        isWaitingForIdr = false
        lastRecoveryFrameIndex = nil
        idrRequestsSent = 0
        lastInvalidationAt = nil
        invalidationsSent = 0
        inputEventsSent = 0
        inputSequence = 0
        inputSendTotalMs = 0.0
        inputSendPeakMs = 0.0
        gamepadPacketsSent = 0
        gamepadSendFailures = 0
        gamepadPacketsDroppedForUnannouncedPad = 0
        lastHandoff = nil
        negotiatedFps = nil
        negotiatedResolution = nil
        negotiatedCodec = nil
        sessionServerLocation = nil
        sessionGPUType = nil
        controlKeepAliveTask?.cancel()
        controlKeepAliveTask = nil
        qosFeedbackTask?.cancel()
        qosFeedbackTask = nil
        logCountersSync()
        bundle?.refreshTransportStatistics()
        feedbackSender?.flush()
        feedbackSender?.stop()
        feedbackSender = nil

        receiver?.stop()
        receiver = nil

        videoPipeline?.stop()
        videoPipeline = nil
        bundle?.close()
        bundle = nil
        activeBundleHolder.set(nil)
        microphoneNegotiated = false
        microphoneSenderSsrc = nil
        microphoneOfferedOnBundle = false
        mediaFrameContinuation?.finish()
        mediaFrameContinuation = nil
        mediaForwardingTask?.cancel()
        mediaForwardingTask = nil
        decoder?.invalidate()
        decoder = nil
        if let session {
            await session.release(reason)
        }
        session = nil
        isResumingCloudSession = false
        reserver?.release()
        reserver = nil
        connection = nil
        terminationContinuation?.finish()
        terminationContinuation = nil
        terminationStream = nil
    }
}

public typealias NvstBifrostFreeTransport = NVSTCoreTransport
