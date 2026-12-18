import AppKit
import AVFoundation
import CoreMedia
import ScreenCaptureKit

/// One running system-audio capture.
@MainActor
protocol SystemAudioStream: AnyObject {
    func stop() async throws
}

/// Starts system-audio captures. `ScreenCaptureAudioLauncher` is the real one; tests substitute a fake.
@MainActor
protocol SystemAudioLauncher: AnyObject {
    /// Starts capture into `receiver` (on `receiver.queue`). `onStop` is called on the main actor if the
    /// stream later stops by itself.
    func launch(into receiver: SystemAudioReceiver, onStop: @escaping @MainActor (Error) -> Void) async throws -> SystemAudioStream
}

/// Records everything the Mac plays (the other side of a call) through ScreenCaptureKit.
///
/// ScreenCaptureKit stops a stream for many ordinary reasons during a meeting: a display is connected,
/// mirrored or cast with AirPlay, the screen locks, another app starts sharing the screen. None of these
/// should end the recording, so the stream is rebuilt on the same files until capture works again; a
/// stream that can't start at all yet (no display while casting or reconfiguring) is retried the same
/// way rather than failing the meeting. Only the user stopping it from the macOS menu bar, a missing
/// permission, or a storage failure stop for good.
@MainActor
final class SystemAudioRecorder {
    private let launcher: SystemAudioLauncher
    private let retryDelay: (Int) -> TimeInterval
    private let launchTimeout: TimeInterval
    private var stream: SystemAudioStream?
    private var receiver: SystemAudioReceiver?
    private var recoveryTask: Task<Void, Never>?
    /// Between `start` and `stop`, including while reconnecting and after a failure (so `stop` still
    /// closes the files written so far).
    private(set) var isActive = false
    /// A final error ended capture; nothing more will be recorded until the next `start`.
    private(set) var hasFailed = false
    /// Capturing, or reconnecting: the track is still part of the recording.
    var isRecording: Bool { isActive && !hasFailed }
    var isReconnecting: Bool { recoveryTask != nil }
    /// Stops in a row that came soon after a (re)start. Only a stream that ran for a while resets it,
    /// so a stream that keeps dying right away is retried less and less often instead of every second.
    private var failureStreak = 0
    private var streamStartedAt = Date.distantPast
    /// Identifies the current launch; streams from older launches are stopped and their events ignored.
    private var generation = 0
    /// A stream that stopped while its launch was still being awaited.
    private var stoppedDuringLaunch: (generation: Int, error: Error)?
    /// The recording cannot continue (see the type's notes).
    var onFailure: ((Error) -> Void)?
    /// A notice while capture is being restored, nil once it works again.
    var onStatus: ((String?) -> Void)?

    init(launcher: SystemAudioLauncher? = nil, launchTimeout: TimeInterval = 20,
         retryDelay: @escaping (Int) -> TimeInterval = SystemAudioRecorder.defaultRetryDelay) {
        self.launcher = launcher ?? ScreenCaptureAudioLauncher()
        self.launchTimeout = launchTimeout
        self.retryDelay = retryDelay
    }

    /// Give the display change or screen share that caused a stop a moment to settle, then back off.
    nonisolated static func defaultRetryDelay(_ attempt: Int) -> TimeInterval { attempt == 0 ? 0.5 : min(10, Double(attempt)) }

    func start(directory: URL, timelineOrigin: TimeInterval, liveSink: LiveAudioSink? = nil) async throws {
        guard !isActive else { return }
        let receiver = SystemAudioReceiver(directory: directory, origin: timelineOrigin, liveSink: liveSink)
        receiver.onFailure = { [weak self] error in
            Task { @MainActor in self?.fail(error) }
        }
        self.receiver = receiver
        isActive = true
        hasFailed = false
        failureStreak = 0
        do { try await startStream(receiver) }
        catch {
            // Permission missing, or stopped while starting: there is nothing to wait for.
            if Self.isFinal(error) || error is CancellationError || !isActive {
                if self.receiver === receiver { isActive = false; self.receiver = nil }
                throw error
            }
            // Display reconfiguring (casting, mirroring, clamshell): keep going and connect once it settles.
            recover(after: error)
        }
    }

    private func startStream(_ receiver: SystemAudioReceiver) async throws {
        generation += 1
        let token = generation
        stoppedDuringLaunch = nil
        let launched = try await launchWithTimeout(receiver, token: token)
        // Stopped (or replaced) while starting: don't leave this stream running.
        guard isActive, !hasFailed, token == generation, !Task.isCancelled else {
            try? await launched.stop()
            throw CancellationError()
        }
        if let early = stoppedDuringLaunch, early.generation == token {
            stoppedDuringLaunch = nil
            try? await launched.stop()
            throw early.error
        }
        stream = launched
        streamStartedAt = Date()
    }

    /// ScreenCaptureKit can take a long time, or never answer, while displays are being reconfigured.
    /// A launch that takes too long counts as failed (and is retried); if it finishes later, its stream
    /// is stopped. Cancelling the caller (stopping the recording) doesn't wait for it either.
    private func launchWithTimeout(_ receiver: SystemAudioReceiver, token: Int) async throws -> SystemAudioStream {
        let gate = LaunchGate()
        let launcher = launcher
        let timeout = launchTimeout
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SystemAudioStream, Error>) in
                gate.install(continuation)
                let work = Task { @MainActor [weak self] in
                    do {
                        let stream = try await launcher.launch(into: receiver, onStop: { error in self?.streamStopped(token, error) })
                        if !gate.resume(with: .success(stream)) { try? await stream.stop() }
                    } catch {
                        gate.resume(with: .failure(error))
                    }
                }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    if gate.resume(with: .failure(SystemAudioLaunchTimeout())) { work.cancel() }
                }
            }
        } onCancel: {
            gate.resume(with: .failure(CancellationError()))
        }
    }

    func stop() async throws {
        guard isActive || receiver != nil else { return }
        isActive = false
        generation += 1
        recoveryTask?.cancel()
        await recoveryTask?.value
        recoveryTask = nil
        var stopError: Error?
        if let stream {
            self.stream = nil
            do { try await stream.stop() } catch { stopError = error }
        }
        let receiver = self.receiver
        self.receiver = nil
        let writeError = receiver.map { receiver in receiver.queue.sync { receiver.finish() } } ?? false
        onStatus?(nil)
        if let stopError, !Self.alreadyStopped(stopError) { throw stopError }
        if writeError { throw RecorderError.audioWriteFailed }
    }

    private func streamStopped(_ token: Int, _ error: Error) {
        guard token == generation, isActive else { return }
        guard stream != nil else {
            // Still launching: `startStream` handles it when the launch returns.
            stoppedDuringLaunch = (token, error)
            return
        }
        stream = nil
        if Self.isFinal(error) { fail(error) }
        else { recover(after: error) }
    }

    private func fail(_ error: Error) {
        guard isActive, !hasFailed else { return }
        hasFailed = true
        recoveryTask?.cancel()
        recoveryTask = nil
        generation += 1
        // Nothing more can be stored; stop capturing now rather than whenever the meeting next stops.
        // `isActive` stays set so `stop()` still closes the files written so far.
        if let stream {
            self.stream = nil
            Task { try? await stream.stop() }
        }
        onStatus?(nil)
        onFailure?(error)
    }

    private func recover(after error: Error) {
        guard isActive, !hasFailed, recoveryTask == nil, let receiver else { return }
        failureStreak = Date().timeIntervalSince(streamStartedAt) > 10 ? 0 : failureStreak + 1
        NSLog("OpenScribe system audio stopped (%@); restarting", (error as NSError).description)
        onStatus?("System audio interrupted. Reconnecting…")
        let streak = failureStreak
        let retryDelay = retryDelay
        recoveryTask = Task { [weak self] in
            var attempt = streak
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(max(0, retryDelay(attempt)) * 1_000_000_000))
                guard let self, self.isActive, !self.hasFailed, !Task.isCancelled else { return }
                do {
                    try await self.startStream(receiver)
                    self.recoveryTask = nil
                    self.onStatus?(nil)
                    return
                } catch {
                    if Task.isCancelled || !self.isActive || self.hasFailed { return }
                    if Self.isFinal(error) { self.recoveryTask = nil; self.fail(error); return }
                    NSLog("OpenScribe system audio restart failed: %@", (error as NSError).description)
                }
                attempt += 1
            }
        }
    }

    /// Errors that restarting can't fix, or that the user chose.
    nonisolated static func isFinal(_ error: Error) -> Bool {
        if error is RecorderError { return true }
        let error = error as NSError
        guard error.domain == SCStreamErrorDomain else { return false }
        return [SCStreamError.Code.userStopped.rawValue, SCStreamError.Code.userDeclined.rawValue].contains(error.code)
    }

    /// Permission problems: retrying would only raise the system prompt again.
    nonisolated static func isPermissionError(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == SCStreamErrorDomain && error.code == SCStreamError.Code.userDeclined.rawValue
    }

    nonisolated private static func alreadyStopped(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == SCStreamErrorDomain && error.code == SCStreamError.Code.attemptToStopStreamState.rawValue
    }
}

struct SystemAudioLaunchTimeout: LocalizedError {
    var errorDescription: String? { "System audio capture didn’t start in time." }
}

/// Resumes a launch's continuation exactly once, from whichever finishes first: the launch, its
/// timeout, or cancellation (which can arrive on any thread).
private final class LaunchGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<SystemAudioStream, Error>?
    private var pending: Result<SystemAudioStream, Error>?
    private var done = false

    func install(_ continuation: CheckedContinuation<SystemAudioStream, Error>) {
        lock.lock()
        if let pending { lock.unlock(); continuation.resume(with: pending); return }
        if done { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
        self.continuation = continuation
        lock.unlock()
    }

    /// Returns false when something else already finished the launch.
    @discardableResult
    func resume(with result: Result<SystemAudioStream, Error>) -> Bool {
        lock.lock()
        guard !done else { lock.unlock(); return false }
        done = true
        guard let continuation else { pending = result; lock.unlock(); return true }
        self.continuation = nil
        lock.unlock()
        continuation.resume(with: result)
        return true
    }
}

/// System audio through ScreenCaptureKit.
@MainActor
final class ScreenCaptureAudioLauncher: SystemAudioLauncher {
    func launch(into receiver: SystemAudioReceiver, onStop: @escaping @MainActor (Error) -> Void) async throws -> SystemAudioStream {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        // Audio is the same whichever display is filtered; the main one is the least likely to vanish.
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            throw MeetingError.unavailableDisplay
        }
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        // No screen output is registered or stored. ScreenCaptureKit still requires a display filter.
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let relay = StreamStopRelay(onStop: onStop)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: relay)
        try stream.addStreamOutput(receiver, type: .audio, sampleHandlerQueue: receiver.queue)
        let running = ScreenCaptureAudioStream(stream: stream, relay: relay)
        try await stream.startCapture()
        return running
    }
}

@MainActor
private final class ScreenCaptureAudioStream: SystemAudioStream {
    private let stream: SCStream
    /// SCStream holds its delegate weakly.
    private let relay: StreamStopRelay
    init(stream: SCStream, relay: StreamStopRelay) { self.stream = stream; self.relay = relay }
    func stop() async throws { try await stream.stopCapture() }
}

private final class StreamStopRelay: NSObject, SCStreamDelegate {
    private let onStop: @MainActor (Error) -> Void
    init(onStop: @escaping @MainActor (Error) -> Void) { self.onStop = onStop }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let onStop = onStop
        Task { @MainActor in onStop(error) }
    }
}

final class SystemAudioReceiver: NSObject, SCStreamOutput {
    /// Sample buffers are appended, and the files finished, on this queue.
    let queue = DispatchQueue(label: "OpenScribe.meeting.system-audio")
    private let store = AudioChunkStore()
    private let directory: URL
    private let origin: TimeInterval
    private var started = false
    private var failed = false
    var onFailure: ((Error) -> Void)?

    init(directory: URL, origin: TimeInterval, liveSink: LiveAudioSink? = nil) {
        self.directory = directory
        self.origin = origin
        super.init()
        store.liveSink = liveSink
        // Any storage error is reported as one, so the recorder treats it as final.
        store.onError = { [weak self] _ in self?.failed = true; self?.onFailure?(RecorderError.audioWriteFailed) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard outputType == .audio else { return }
        append(sampleBuffer)
    }

    func append(_ sampleBuffer: CMSampleBuffer) {
        guard sampleBuffer.isValid, !failed,
              let description = sampleBuffer.formatDescription else { return }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        let list = AudioBufferList.allocate(maximumBuffers: Int(format.channelCount))
        defer { free(list.unsafeMutablePointer) }
        var block: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sampleBuffer,
            bufferListSizeNeededOut: nil, bufferListOut: list.unsafeMutablePointer,
            bufferListSize: MemoryLayout<AudioBufferList>.size + max(0, Int(format.channelCount) - 1) * MemoryLayout<AudioBuffer>.size,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: &block)
        guard status == noErr,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: list.unsafePointer, deallocator: nil) else {
            failed = true
            onFailure?(RecorderError.audioWriteFailed)
            return
        }
        do {
            if !started { try store.begin(format: format, directoryURL: directory); started = true; currentFormat = format }
            else if let currentFormat, !currentFormat.isEqual(format) {
                // A restarted stream may deliver another layout; keep each WAV section in one format.
                store.changeFormat(format)
                self.currentFormat = format
            }
            store.append(buffer, at: sampleBuffer.presentationTimeStamp.seconds - origin)
        } catch { failed = true; onFailure?(RecorderError.audioWriteFailed) }
        withExtendedLifetime(block) {}
    }
    private var currentFormat: AVAudioFormat?

    func finish() -> Bool {
        guard started else { return failed }
        return store.finish().hadWriteError || failed
    }
}
