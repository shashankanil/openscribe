import AVFoundation
import CoreAudio
import CoreMedia
import ScreenCaptureKit
import XCTest
@testable import OpenScribe

/// Meeting capture survives what happens to a Mac mid-call: casting or mirroring a display, headsets
/// and docks coming and going, inputs that open but never deliver, and ScreenCaptureKit dropping or
/// hanging. All hardware here is fake; nothing touches real devices, settings or meetings.
@MainActor
final class MeetingCaptureRecoveryTests: XCTestCase {
    private let builtIn = MicrophoneDevice(id: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", deviceID: 10, kind: .builtIn)
    private let airPods = MicrophoneDevice(id: "AA-BB-CC:input", name: "AirPods Pro", deviceID: 42, kind: .hardware)
    private let usb = MicrophoneDevice(id: "USB-Mic", name: "Yeti", deviceID: 77, kind: .hardware)
    private let castInput = MicrophoneDevice(id: "AirPlay-TV", name: "Living Room TV", deviceID: 90, kind: .remote)
    private let iPhone = MicrophoneDevice(id: "Continuity", name: "iPhone Microphone", deviceID: 91, kind: .remote)

    private var directories: [URL] = []
    override func tearDown() async throws {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        directories = []
    }
    private func scratch(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("openscribe-\(name)-\(UUID().uuidString)", isDirectory: true)
        directories.append(url)
        return url
    }

    // MARK: - Choosing a microphone

    func testFailoverOrderIsChosenThenDefaultThenBuiltInThenHardware() {
        let failover = MicrophoneFailover()
        let all = [airPods, builtIn, castInput, iPhone, usb]
        XCTAssertEqual(failover.candidates(requestedUID: usb.id, available: all, defaultID: airPods.deviceID).map(\.deviceID),
                       [usb.deviceID, airPods.deviceID, builtIn.deviceID])
        // A cast display's input or an iPhone is used when chosen or made the default, never as a fallback.
        XCTAssertEqual(failover.candidates(requestedUID: "", available: all, defaultID: castInput.deviceID).map(\.deviceID),
                       [castInput.deviceID, builtIn.deviceID, airPods.deviceID, usb.deviceID])
        // Only remote inputs present: still record from something rather than nothing.
        XCTAssertEqual(failover.candidates(requestedUID: "", available: [iPhone], defaultID: nil).map(\.deviceID), [iPhone.deviceID])
        // An unlisted default is still tried.
        XCTAssertEqual(failover.candidates(requestedUID: "", available: [builtIn], defaultID: 99).first?.deviceID, 99)
        XCTAssertTrue(failover.candidates(requestedUID: "", available: [], defaultID: nil).isEmpty)
    }

    func testFailedDevicesRestWithGrowingCappedCooldownAndStayAsLastResort() {
        var failover = MicrophoneFailover()
        let now = Date()
        let all = [builtIn, usb]
        XCTAssertEqual(failover.penalize(usb.deviceID, now: now), 5)
        XCTAssertEqual(failover.candidates(requestedUID: usb.id, available: all, defaultID: nil, now: now).map(\.deviceID),
                       [builtIn.deviceID, usb.deviceID], "a failed microphone moves behind working ones but is not dropped")
        XCTAssertEqual(failover.candidates(requestedUID: usb.id, available: all, defaultID: nil, now: now.addingTimeInterval(6)).first?.deviceID,
                       usb.deviceID, "after its rest the chosen microphone is preferred again")
        XCTAssertEqual(failover.penalize(usb.deviceID, now: now), 10)
        XCTAssertEqual(failover.penalize(usb.deviceID, now: now), 20)
        for _ in 0..<10 { failover.penalize(usb.deviceID, now: now) }
        XCTAssertEqual(failover.penalize(usb.deviceID, now: now), 60, "rest is capped so a device is retried at least once a minute")
        failover.clear(usb.deviceID)
        XCTAssertFalse(failover.isResting(usb.deviceID, now: now))
    }

    func testTransportTypesMapToFallbackKinds() {
        XCTAssertEqual(MicrophoneDevice.kind(transportType: kAudioDeviceTransportTypeBuiltIn), .builtIn)
        XCTAssertEqual(MicrophoneDevice.kind(transportType: kAudioDeviceTransportTypeUSB), .hardware)
        XCTAssertEqual(MicrophoneDevice.kind(transportType: kAudioDeviceTransportTypeBluetooth), .hardware)
        XCTAssertEqual(MicrophoneDevice.kind(transportType: kAudioDeviceTransportTypeAirPlay), .remote)
        XCTAssertEqual(MicrophoneDevice.kind(transportType: kAudioDeviceTransportTypeVirtual), .remote)
        XCTAssertEqual(MicrophoneDevice.kind(transportType: kAudioDeviceTransportTypeAggregate), .remote)
        XCTAssertEqual(MicrophoneDevice.kind(transportType: kAudioDeviceTransportTypeContinuityCaptureWireless), .remote)
    }

    // MARK: - Microphone recorder

    func testChosenMicrophoneThatWontOpenFallsBackToBuiltIn() async throws {
        let (recorder, engine, _) = makeRecorder(devices: [builtIn, usb], defaultID: builtIn.deviceID)
        engine.behaviors[usb.deviceID] = .failsToOpen
        try await recorder.start(directoryURL: scratch("mic-fallback"), timelineOrigin: hostNow(), deviceUID: usb.id)
        XCTAssertEqual(recorder.activeDeviceName, builtIn.name)
        XCTAssertNil(recorder.deviceNotice)
        await sleep(0.4)
        let audio = try recorder.stop()
        XCTAssertGreaterThan(try seconds(of: audio.chunkURLs), 0.2)
    }

    func testInputThatNeverDeliversIsAbandonedWithoutLooping() async throws {
        // Casting to a TV made its (silent) input the default.
        let (recorder, engine, _) = makeRecorder(devices: [builtIn, castInput], defaultID: castInput.deviceID)
        engine.behaviors[castInput.deviceID] = .silent
        var switches: [String?] = []
        recorder.onDeviceChange = { switches.append($0) }
        try await recorder.start(directoryURL: scratch("mic-silent"), timelineOrigin: hostNow())
        XCTAssertEqual(recorder.activeDeviceName, castInput.name)
        let moved = await waitUntil(3) { recorder.activeDeviceName == self.builtIn.name }
        XCTAssertTrue(moved, "a silent input must give way to the built-in microphone")
        XCTAssertEqual(switches.compactMap { $0 }, [builtIn.name])
        // Stays put afterwards: the silent device rests instead of being retried in a loop.
        let opensAfterSwitch = engine.opens.count
        await sleep(1.5)
        XCTAssertEqual(engine.opens.count, opensAfterSwitch)
        XCTAssertEqual(recorder.activeDeviceName, builtIn.name)
        let audio = try recorder.stop()
        XCTAssertGreaterThan(try seconds(of: audio.chunkURLs), 1)
    }

    func testUnpluggingTheHeadsetMidMeetingContinuesOnBuiltInOnOneTimeline() async throws {
        let (recorder, engine, catalog) = makeRecorder(devices: [airPods, builtIn], defaultID: airPods.deviceID)
        recorder.waitsForDevice = true
        engine.formats[airPods.deviceID] = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)
        let origin = hostNow()
        try await recorder.start(directoryURL: scratch("mic-unplug"), timelineOrigin: origin, deviceUID: airPods.id)
        await sleep(0.5)
        // The headset disappears; macOS moves the default input to the built-in microphone.
        engine.behaviors[airPods.deviceID] = .failsToOpen
        catalog.devices = [builtIn]
        catalog.defaultID = builtIn.deviceID
        catalog.changed()
        let moved = await waitUntil(2) { recorder.activeDeviceName == self.builtIn.name }
        XCTAssertTrue(moved)
        await sleep(0.5)
        let elapsed = hostNow() - origin
        let audio = try recorder.stop()
        let rates = try audio.chunkURLs.map { try AVAudioFile(forReading: $0).fileFormat.sampleRate }
        XCTAssertEqual(Set(rates), [16_000, 48_000], "each device's audio is kept, in its own format")
        let starts = try audio.chunkURLs.map { try descriptor($0).start }
        XCTAssertEqual(starts, starts.sorted(), "sections continue along the meeting timeline")
        XCTAssertGreaterThan(try seconds(of: audio.chunkURLs) / elapsed, 0.8, "the switch costs a moment, not the recording")
    }

    func testMeetingStartsWithNoMicrophoneAndPicksOneUpWhenItArrives() async throws {
        let (recorder, _, catalog) = makeRecorder(devices: [], defaultID: nil)
        recorder.waitsForDevice = true
        try await recorder.start(directoryURL: scratch("mic-none"), timelineOrigin: hostNow())
        XCTAssertTrue(recorder.isRecording)
        XCTAssertNotNil(recorder.deviceNotice)
        catalog.devices = [builtIn]
        catalog.defaultID = builtIn.deviceID
        catalog.changed()
        let found = await waitUntil(2) { recorder.activeDeviceName == self.builtIn.name }
        XCTAssertTrue(found)
        XCTAssertNil(recorder.deviceNotice)
        await sleep(0.3)
        XCTAssertFalse(try recorder.stop().chunkURLs.isEmpty)
    }

    func testDictationStillFailsFastWithoutAMicrophone() async throws {
        let (recorder, _, _) = makeRecorder(devices: [], defaultID: nil)
        do {
            try await recorder.start()
            XCTFail("dictation must not wait for a microphone")
        } catch RecorderError.noInputDevice {}
        XCTAssertFalse(recorder.isRecording)
    }

    func testConfigurationChangeStormIsThrottled() async throws {
        let (recorder, engine, _) = makeRecorder(devices: [builtIn], defaultID: builtIn.deviceID)
        recorder.waitsForDevice = true
        try await recorder.start(directoryURL: scratch("mic-storm"), timelineOrigin: hostNow())
        // A display being mirrored can make the audio route reset again and again.
        for _ in 0..<25 {
            recorder.simulateConfigurationChange()
            await sleep(0.06)
        }
        let recovered = await waitUntil(2) { engine.isRunning }
        XCTAssertTrue(recovered)
        XCTAssertLessThan(engine.opens.count, 14, "restarts are throttled, not one per notification")
        XCTAssertEqual(recorder.activeDeviceName, builtIn.name)
        _ = try recorder.stop()
    }

    // MARK: - System audio recorder

    func testSystemAudioStartsWhileNoDisplayIsAvailableAndConnectsLater() async throws {
        let launcher = FakeLauncher(outcomes: [.fail(MeetingError.unavailableDisplay), .fail(MeetingError.unavailableDisplay), .succeed])
        let system = SystemAudioRecorder(launcher: launcher, launchTimeout: 2, retryDelay: { _ in 0.05 })
        var statuses: [String?] = []
        system.onStatus = { statuses.append($0) }
        try await system.start(directory: scratch("system-nodisplay"), timelineOrigin: 0)
        XCTAssertTrue(system.isRecording)
        let connected = await waitUntil(2) { launcher.launches == 3 && !system.isReconnecting }
        XCTAssertTrue(connected)
        XCTAssertEqual(statuses.last ?? "x", nil)
        await sleep(0.2)
        try await system.stop()
        XCTAssertEqual(launcher.streams.last?.stops, 1)
    }

    func testSystemAudioWithoutPermissionFailsAtOnceAndIsNotRetried() async throws {
        let launcher = FakeLauncher(outcomes: [.fail(scError(.userDeclined))])
        let system = SystemAudioRecorder(launcher: launcher, launchTimeout: 2, retryDelay: { _ in 0.01 })
        do {
            try await system.start(directory: scratch("system-denied"), timelineOrigin: 0)
            XCTFail("a missing permission can't be fixed by retrying")
        } catch {}
        await sleep(0.2)
        XCTAssertEqual(launcher.launches, 1)
        XCTAssertFalse(system.isRecording)
    }

    func testDroppedStreamIsRebuiltOnTheSameFiles() async throws {
        let launcher = FakeLauncher(outcomes: [.succeed, .succeed])
        let system = SystemAudioRecorder(launcher: launcher, launchTimeout: 2, retryDelay: { _ in 0.05 })
        let directory = scratch("system-drop")
        try await system.start(directory: directory, timelineOrigin: 0)
        await sleep(0.3)
        // Mirroring a display: ScreenCaptureKit stops the stream (-3821, systemStoppedStream).
        launcher.streams[0].die(NSError(domain: SCStreamErrorDomain, code: -3821))
        let rebuilt = await waitUntil(2) { launcher.launches == 2 && !system.isReconnecting }
        XCTAssertTrue(rebuilt)
        await sleep(0.3)
        try await system.stop()
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.pathExtension == "wav" }
        XCTAssertGreaterThan(try seconds(of: files), 0.4, "audio from before and after the drop is kept")
    }

    func testHungLaunchTimesOutRetriesAndItsLateStreamIsStopped() async throws {
        let launcher = FakeLauncher(outcomes: [.hang(0.6), .succeed])
        let system = SystemAudioRecorder(launcher: launcher, launchTimeout: 0.2, retryDelay: { _ in 0.05 })
        let began = Date()
        try await system.start(directory: scratch("system-hang"), timelineOrigin: 0)
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.5, "a hung ScreenCaptureKit call can't hold the meeting's start")
        XCTAssertTrue(system.isReconnecting)
        let connected = await waitUntil(2) { launcher.launches == 2 && !system.isReconnecting }
        XCTAssertTrue(connected)
        let lateStopped = await waitUntil(2) { launcher.streams.first?.stops == 1 }
        XCTAssertTrue(lateStopped, "the stream that arrived after its timeout must not be left running")
        try await system.stop()
    }

    func testStoppedFromTheMenuBarIsFinal() async throws {
        let launcher = FakeLauncher(outcomes: [.succeed])
        let system = SystemAudioRecorder(launcher: launcher, launchTimeout: 2, retryDelay: { _ in 0.01 })
        var failures = 0
        system.onFailure = { _ in failures += 1 }
        try await system.start(directory: scratch("system-userstop"), timelineOrigin: 0)
        launcher.streams[0].die(scError(.userStopped))
        await sleep(0.2)
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(launcher.launches, 1)
        XCTAssertFalse(system.isRecording)
        try await system.stop()
    }

    func testStreamThatKeepsDyingBacksOffAndStopEndsRetriesPromptly() async throws {
        let launcher = FakeLauncher(outcomes: Array(repeating: .fail(NSError(domain: SCStreamErrorDomain, code: -3821)), count: 50))
        var attempts: [Int] = []
        let system = SystemAudioRecorder(launcher: launcher, launchTimeout: 2, retryDelay: { attempts.append($0); return 0.02 })
        try await system.start(directory: scratch("system-backoff"), timelineOrigin: 0)
        await sleep(0.3)
        XCTAssertGreaterThan(attempts.count, 3)
        XCTAssertEqual(attempts, attempts.sorted(), "each failure waits at least as long as the last")
        let began = Date()
        try await system.stop()
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.3)
        let launches = launcher.launches
        await sleep(0.2)
        XCTAssertEqual(launcher.launches, launches, "no retries after stop")
    }

    // MARK: - Meetings

    func testMeetingRecordsMicrophoneWhenSystemAudioIsDenied() async throws {
        let launcher = FakeLauncher(outcomes: [.fail(scError(.userDeclined))])
        let (controller, store, _, _) = makeMeeting(launcher: launcher)
        controller.start(title: "Denied", microphone: true, systemAudio: true, settings: AppSettings(), summarizeOnStop: false)
        await controller.waitUntilIdle()
        XCTAssertTrue(controller.isRecording)
        XCTAssertTrue(controller.microphone.isRecording)
        XCTAssertTrue(controller.captureNotice?.contains("System audio isn’t recording") == true, controller.captureNotice ?? "nil")
        await sleep(0.3)
        let id = try XCTUnwrap(controller.activeID)
        controller.finish(summarize: false)
        await controller.waitUntilIdle()
        XCTAssertEqual(store.record(id)?.status, .saved)
        XCTAssertNil(store.record(id)?.lastError)
        XCTAssertFalse(try store.audioInventory(for: id).chunks.filter { $0.track == "microphone" }.isEmpty)
    }

    func testMeetingRecordsSystemAudioWhenMicrophoneIsDenied() async throws {
        let launcher = FakeLauncher(outcomes: [.succeed])
        let (controller, store, _, _) = makeMeeting(launcher: launcher, micPermission: false)
        controller.start(title: "No mic", microphone: true, systemAudio: true, settings: AppSettings(), summarizeOnStop: false)
        await controller.waitUntilIdle()
        XCTAssertTrue(controller.isRecording)
        XCTAssertTrue(controller.captureNotice?.contains("Microphone isn’t recording") == true, controller.captureNotice ?? "nil")
        await sleep(0.3)
        let id = try XCTUnwrap(controller.activeID)
        controller.finish(summarize: false)
        await controller.waitUntilIdle()
        XCTAssertEqual(store.record(id)?.status, .saved)
        XCTAssertFalse(try store.audioInventory(for: id).chunks.filter { $0.track == "system" }.isEmpty)
    }

    func testMeetingFailsOnlyWhenNoSourceCanStart() async throws {
        let launcher = FakeLauncher(outcomes: [.fail(scError(.userDeclined))])
        let (controller, store, _, _) = makeMeeting(launcher: launcher, micPermission: false)
        controller.start(title: "Nothing", microphone: true, systemAudio: true, settings: AppSettings(), summarizeOnStop: false)
        await controller.waitUntilIdle()
        XCTAssertFalse(controller.isRecording)
        XCTAssertNil(controller.activeID)
        XCTAssertNotNil(controller.error)
        XCTAssertTrue(store.meetings.isEmpty, "a meeting that recorded nothing isn't kept as a failed entry")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.root.path).isEmpty)
    }

    func testCastingWithNoDisplayStillStartsTheMeetingAndSystemAudioJoinsLater() async throws {
        let launcher = FakeLauncher(outcomes: [.fail(MeetingError.unavailableDisplay), .succeed])
        let (controller, store, _, _) = makeMeeting(launcher: launcher, systemRetry: 0.1)
        controller.start(title: "Casting", microphone: true, systemAudio: true, settings: AppSettings(), summarizeOnStop: false)
        await controller.waitUntilIdle()
        XCTAssertTrue(controller.isRecording)
        let joined = await waitUntil(2) { launcher.launches == 2 && controller.captureNotice == nil }
        XCTAssertTrue(joined, controller.captureNotice ?? "nil")
        await sleep(0.3)
        let id = try XCTUnwrap(controller.activeID)
        controller.finish(summarize: false)
        await controller.waitUntilIdle()
        let tracks = Set(try store.audioInventory(for: id).chunks.map(\.track))
        XCTAssertEqual(tracks, ["microphone", "system"])
    }

    func testSystemAudioStorageFailureRestartsThatTrackWhileMicrophoneKeepsRecording() async throws {
        let launcher = FakeLauncher(outcomes: [.succeed, .succeed])
        let (controller, store, _, _) = makeMeeting(launcher: launcher)
        controller.start(title: "Disk hiccup", microphone: true, systemAudio: true, settings: AppSettings(), summarizeOnStop: false)
        await controller.waitUntilIdle()
        await sleep(0.3)
        launcher.streams[0].failStorage()
        let restarted = await waitUntil(2) { launcher.launches == 2 && controller.captureNotice == "System audio recording again" }
        XCTAssertTrue(restarted, controller.captureNotice ?? "nil")
        XCTAssertTrue(controller.isRecording, "the meeting never paused")
        XCTAssertTrue(controller.microphone.isRecording)
        await sleep(0.3)
        let id = try XCTUnwrap(controller.activeID)
        controller.finish(summarize: false)
        await controller.waitUntilIdle()
        let systemParts = Set(try store.audioInventory(for: id).chunks.filter { $0.track == "system" }.map { $0.id.split(separator: "/")[0] })
        XCTAssertEqual(systemParts.count, 2, "audio before the failure is kept; the retry writes to a new folder")
    }

    func testPausingDuringATrackRetryLeavesNothingRecording() async throws {
        let launcher = FakeLauncher(outcomes: [.succeed, .succeed])
        let (controller, _, _, _) = makeMeeting(launcher: launcher, trackRetry: 0.3)
        controller.start(title: "Pause", microphone: true, systemAudio: true, settings: AppSettings(), summarizeOnStop: false)
        await controller.waitUntilIdle()
        launcher.streams[0].failStorage()
        await sleep(0.05)
        controller.userPause()
        await controller.waitUntilIdle()
        await sleep(0.5)
        XCTAssertTrue(controller.isPaused)
        XCTAssertEqual(launcher.launches, 1, "the cancelled retry must not start system audio while paused")
        XCTAssertFalse(controller.microphone.isRecording)
        controller.finish(summarize: false)
        await controller.waitUntilIdle()
    }

    func testLosingEveryMicrophoneKeepsTheMeetingRecording() async throws {
        let launcher = FakeLauncher(outcomes: [.succeed])
        let (controller, _, engine, catalog) = makeMeeting(launcher: launcher)
        controller.start(title: "Dock unplugged", microphone: true, systemAudio: true, settings: AppSettings(), summarizeOnStop: false)
        await controller.waitUntilIdle()
        engine.behaviors[builtIn.deviceID] = .failsToOpen
        catalog.devices = []
        catalog.defaultID = nil
        catalog.changed()
        let noticed = await waitUntil(2) { controller.captureNotice?.contains("Microphone disconnected") == true }
        XCTAssertTrue(noticed)
        XCTAssertTrue(controller.isRecording)
        XCTAssertFalse(controller.isPaused)
        engine.behaviors[builtIn.deviceID] = .works
        catalog.devices = [builtIn]
        catalog.defaultID = builtIn.deviceID
        catalog.changed()
        let back = await waitUntil(2) { controller.microphone.activeDeviceName == self.builtIn.name }
        XCTAssertTrue(back)
        controller.finish(summarize: false)
        await controller.waitUntilIdle()
    }

    // MARK: - Helpers

    private static var fastTiming: MicrophoneRecoveryTiming {
        var timing = MicrophoneRecoveryTiming()
        timing.stallInterval = 0.3
        timing.freshDeviceGrace = 0.5
        timing.freshDeviceMax = 2
        timing.watchdogTick = 0.05
        timing.settle = 0.05
        timing.trustedAfter = 1
        timing.retryStep = 0.05
        timing.retryMax = 0.2
        timing.dictationGrace = 0.5
        timing.burstLimit = 4
        timing.burstWindow = 3
        timing.burstDelay = 0.5
        return timing
    }

    private func makeRecorder(devices: [MicrophoneDevice], defaultID: AudioDeviceID?, permission: Bool = true) -> (AudioRecorder, FakeMicrophoneEngine, FakeCatalog) {
        let engine = FakeMicrophoneEngine()
        let catalog = FakeCatalog(devices: devices, defaultID: defaultID)
        let recorder = AudioRecorder(engine: engine, catalog: catalog.catalog, permission: { permission }, timing: Self.fastTiming)
        return (recorder, engine, catalog)
    }

    private func makeMeeting(launcher: FakeLauncher, micPermission: Bool = true, systemRetry: TimeInterval = 0.05,
                             trackRetry: TimeInterval = 0.05) -> (MeetingController, MeetingStore, FakeMicrophoneEngine, FakeCatalog) {
        let (recorder, engine, catalog) = makeRecorder(devices: [builtIn], defaultID: builtIn.deviceID, permission: micPermission)
        let system = SystemAudioRecorder(launcher: launcher, launchTimeout: 2, retryDelay: { _ in systemRetry })
        let root = scratch("meeting")
        let store = MeetingStore(root: root)
        let controller = MeetingController(store: store, credentialRootURL: root, microphone: recorder, systemAudio: system,
                                           trackRetryDelays: [trackRetry])
        return (controller, store, engine, catalog)
    }

    private func scError(_ code: SCStreamError.Code) -> Error { NSError(domain: SCStreamErrorDomain, code: code.rawValue) }

    private func sleep(_ seconds: TimeInterval) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            await sleep(0.02)
        }
        return condition()
    }

    private func seconds(of urls: [URL]) throws -> TimeInterval {
        try urls.reduce(0) { total, url in
            let file = try AVAudioFile(forReading: url)
            return total + Double(file.length) / file.fileFormat.sampleRate
        }
    }

    private func descriptor(_ url: URL) throws -> AudioChunkDescriptor {
        try JSONDecoder().decode(AudioChunkDescriptor.self, from: Data(contentsOf: url.appendingPathExtension("json")))
    }
}

func hostNow() -> TimeInterval { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

// MARK: - Fakes

/// Microphones that open, fail, or open and stay silent, delivering 20 ms buffers in real time.
@MainActor
final class FakeMicrophoneEngine: MicrophoneEngine {
    enum Behavior { case works, failsToOpen, failsToStart, silent }
    var behaviors: [AudioDeviceID: Behavior] = [:]
    var formats: [AudioDeviceID: AVAudioFormat?] = [:]
    private(set) var opens: [AudioDeviceID] = []
    private(set) var isRunning = false
    private(set) var inputFormat: AVAudioFormat?
    private var opened: AudioDeviceID?
    private var configurationChange: (@MainActor () -> Void)?
    private var delivery: Task<Void, Never>?

    func open(deviceID: AudioDeviceID, onConfigurationChange: @escaping @MainActor () -> Void) throws -> AVAudioFormat {
        close()
        opens.append(deviceID)
        guard behaviors[deviceID, default: .works] != .failsToOpen else { throw RecorderError.noInputDevice }
        let format = (formats[deviceID] ?? nil) ?? AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        opened = deviceID
        inputFormat = format
        configurationChange = onConfigurationChange
        return format
    }

    func start(format: AVAudioFormat, onBuffer: @escaping @Sendable (AVAudioPCMBuffer, TimeInterval) -> Void) throws {
        guard let device = opened else { throw RecorderError.noInputDevice }
        guard behaviors[device, default: .works] != .failsToStart else { throw RecorderError.audioEngine("fake start failure") }
        isRunning = true
        delivery = Task { @MainActor [weak self] in
            var next = hostNow()
            while !Task.isCancelled {
                guard let self, self.isRunning, self.opened == device else { return }
                if self.behaviors[device, default: .works] == .works {
                    let frames = AVAudioFrameCount(format.sampleRate * 0.02)
                    if let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) {
                        buffer.frameLength = frames
                        for index in 0..<Int(frames) { buffer.floatChannelData?[0][index] = 0.05 }
                        onBuffer(buffer, next)
                    }
                }
                next += 0.02
                let wait = max(0.001, next - hostNow())
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                // A real device runs on its own clock; don't fall behind after a busy moment.
                if hostNow() - next > 0.25 { next = hostNow() }
            }
        }
    }

    func close() {
        delivery?.cancel()
        delivery = nil
        isRunning = false
        opened = nil
        inputFormat = nil
    }

    func simulateConfigurationChange() {
        isRunning = false
        delivery?.cancel()
        configurationChange?()
    }
}

/// A device list the test edits, announcing changes as Core Audio would.
@MainActor
final class FakeCatalog {
    var devices: [MicrophoneDevice]
    var defaultID: AudioDeviceID?
    private var observers: [UUID: @MainActor () -> Void] = [:]

    init(devices: [MicrophoneDevice], defaultID: AudioDeviceID?) {
        self.devices = devices
        self.defaultID = defaultID
    }

    func changed() { for observer in observers.values { observer() } }

    nonisolated var catalog: MicrophoneCatalog {
        MicrophoneCatalog(
            available: { MainActor.assumeIsolated { self.devices } },
            defaultID: { MainActor.assumeIsolated { self.defaultID } },
            observe: { onChange in
                MainActor.assumeIsolated {
                    let id = UUID()
                    self.observers[id] = onChange
                    return { MainActor.assumeIsolated { _ = self.observers.removeValue(forKey: id) } }
                }
            })
    }
}

/// ScreenCaptureKit stand-in: each launch follows the next scripted outcome.
@MainActor
final class FakeLauncher: SystemAudioLauncher {
    enum Outcome { case succeed, fail(Error), hang(TimeInterval) }
    private var outcomes: [Outcome]
    private(set) var launches = 0
    private(set) var streams: [FakeSystemStream] = []

    init(outcomes: [Outcome]) { self.outcomes = outcomes }

    func launch(into receiver: SystemAudioReceiver, onStop: @escaping @MainActor (Error) -> Void) async throws -> SystemAudioStream {
        launches += 1
        let outcome = outcomes.isEmpty ? .succeed : outcomes.removeFirst()
        switch outcome {
        case .fail(let error): throw error
        case .hang(let seconds):
            let stream = FakeSystemStream(receiver: receiver, onStop: onStop)
            streams.append(stream)
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            stream.begin()
            return stream
        case .succeed:
            let stream = FakeSystemStream(receiver: receiver, onStop: onStop)
            streams.append(stream)
            stream.begin()
            return stream
        }
    }
}

@MainActor
final class FakeSystemStream: SystemAudioStream {
    private let receiver: SystemAudioReceiver
    private let onStop: @MainActor (Error) -> Void
    private var delivery: Task<Void, Never>?
    private(set) var stops = 0

    init(receiver: SystemAudioReceiver, onStop: @escaping @MainActor (Error) -> Void) {
        self.receiver = receiver
        self.onStop = onStop
    }

    func begin() {
        let receiver = receiver
        delivery = Task { @MainActor in
            while !Task.isCancelled {
                if let sample = Self.sample(at: hostNow()) { receiver.queue.async { receiver.append(sample) } }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
    }

    func stop() async throws {
        stops += 1
        delivery?.cancel()
        delivery = nil
    }

    /// ScreenCaptureKit stopped the stream by itself.
    func die(_ error: Error) {
        delivery?.cancel()
        delivery = nil
        onStop(error)
    }

    /// The receiver's files can't be written.
    func failStorage() { receiver.onFailure?(RecorderError.audioWriteFailed) }

    private static func sample(at seconds: TimeInterval) -> CMSampleBuffer? {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2),
              let audio = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960) else { return nil }
        audio.frameLength = 960
        for channel in 0..<2 { for frame in 0..<960 { audio.floatChannelData![channel][frame] = 0.1 } }
        var description: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: format.streamDescription, layoutSize: 0, layout: nil,
                                             magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description) == noErr else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                        presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 48_000), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
                                   formatDescription: description, sampleCount: 960, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                   sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr,
              let sample,
              CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
                                                             flags: 0, bufferList: audio.audioBufferList) == noErr,
              CMSampleBufferSetDataReady(sample) == noErr else { return nil }
        return sample
    }
}
