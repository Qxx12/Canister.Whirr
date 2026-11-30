import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

/// Low-latency playback of short pre-rendered buffers.
///
/// One AVAudioEngine feeds a fixed pool of player nodes that are connected
/// once and kept playing; a trigger only schedules a buffer on the next voice.
/// The engine starts on the first sound and pauses after `idleTimeout`
/// seconds of silence, because a running output keeps the CPU waking every
/// IO cycle and makes coreaudiod hold a sleep-preventing power assertion
/// (verified with `pmset -g assertions`: held while running, released on pause).
///
/// When the output device changes (AirPods connect, headphones plugged in)
/// the engine is rebuilt the next time a sound plays.
///
/// Whirr plays only while the built-in speaker is the default output. On any
/// other output it stays silent and keeps no engine open on that device.
///
/// A device can also accept a start and then never run an IO cycle (seen when
/// the output came back from AirPods). `AVAudioPlayerNode` waits 5 seconds for
/// one before giving up, so a failed start isn't repeated on the caller's
/// queue: while starts keep failing, sounds are dropped and new engines are
/// tried in the background, at growing intervals, until one plays.
///
/// All methods must be called on the queue passed to `init`.
final class AudioOutput {
    private let queue: DispatchQueue
    private let format: AVAudioFormat
    private let voiceCount: Int
    private let idleTimeout: TimeInterval
    private let log: (String) -> Void

    private var engine: AVAudioEngine?
    private var players: [AVAudioPlayerNode] = []
    private var nextVoice = 0
    private var needsRebuild = true
    /// Whether the default output is the built-in speaker (see the type's doc).
    private var speakerSelected = AudioOutput.defaultOutputIsBuiltInSpeaker()
    private var startedAt: UInt64 = 0
    private var builtAt: UInt64 = 0
    /// Bumped by `stop()`, so sounds deferred before a mute don't play after it.
    private var generation = 0
    private var configObserver: NSObjectProtocol?
    private var idleTimer: DispatchSourceTimer?
    private var deviceListener: AudioObjectPropertyListenerBlock?

    // Recovery after a failed start (see `startFailed`).
    private let retryQueue = DispatchQueue(label: "whirr.audio.retry", qos: .utility)
    /// Failed starts in a row; 0 while audio works.
    private var failedStarts = 0
    private var failingSince = Date()
    private var retryDelay = AudioOutput.firstRetryDelay
    private var retryAt: UInt64 = 0
    private var retrying = false
    /// Bumped when a retry under way must not be used any more (mute, device change).
    private var retryToken = 0

    private static let firstRetryDelay: TimeInterval = 0.5
    private static let maxRetryDelay: TimeInterval = 60

    /// IO buffer size requested from the output device: 256 frames is about
    /// 5 ms at 48 kHz. Smaller buffers cost more CPU wake-ups; larger ones
    /// add delay.
    private let bufferFrames: UInt32 = 256

    /// Mixer gain at volume 100%. Full digital level is far louder than a real
    /// drive (about 2% of it sounds realistic), so the user's 0-100% range is
    /// scaled down to this cap, leaving the useful levels room to adjust.
    static let fullScaleGain = 0.2

    /// The user's volume, 0-1 (see `fullScaleGain`).
    var volume: Float = 0.25 {
        didSet { engine?.mainMixerNode.outputVolume = volume * Float(Self.fullScaleGain) }
    }

    var isRunning: Bool { engine?.isRunning ?? false }

    /// Seconds from a sound's scheduled time to when it's heard, as the
    /// output device reports it (a few ms on built-in speakers, far more on
    /// Bluetooth). Used to line haptics up with what the user hears.
    var outputLatency: TimeInterval {
        min(max(engine?.outputNode.presentationLatency ?? 0, 0), 0.5)
    }

    init(queue: DispatchQueue, format: AVAudioFormat, voices: Int = 32, idleTimeout: TimeInterval = 3,
         log: @escaping (String) -> Void) {
        self.queue = queue
        self.format = format
        self.voiceCount = voices
        self.idleTimeout = idleTimeout
        self.log = log
        listenForDefaultDeviceChanges()
    }

    deinit {
        if let block = deviceListener {
            var address = Self.defaultOutputAddress
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
        }
        teardown()
    }

    /// Plays `buffer` on the next voice, `delay` seconds from now.
    func play(_ buffer: AVAudioPCMBuffer, gain: Float, delay: TimeInterval = 0) {
        guard speakerSelected, ensureRunning() else { return }
        armIdleTimer()

        var when: AVAudioTime?
        if delay > 0.002 {
            // Right after a (re)start the nodes' clocks may not be valid yet, so
            // host-time scheduling is unreliable. Keep the timing anyway by
            // waiting on our own queue, then playing at once.
            let settled = mach_absolute_time() - startedAt > Self.hostTicks(0.05)
            guard settled else {
                let scheduledIn = generation
                queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.generation == scheduledIn else { return }
                    self.play(buffer, gain: gain, delay: 0)
                }
                return
            }
            when = AVAudioTime(hostTime: mach_absolute_time() + Self.hostTicks(delay))
        }
        let player = players[nextVoice]
        nextVoice = (nextVoice + 1) % players.count
        player.volume = gain
        player.scheduleBuffer(buffer, at: when, options: .interrupts, completionHandler: nil)
    }

    /// Stops the engine now (used when muting).
    func stop() {
        generation += 1
        retryToken += 1
        idleTimer?.cancel()
        idleTimer = nil
        if let engine, engine.isRunning {
            engine.stop()
            log("audio: stopped")
        }
    }

    // MARK: - Engine lifecycle

    private func ensureRunning() -> Bool {
        // A start that fails can block for seconds, so retries run elsewhere.
        if failedStarts > 0 {
            retryIfDue()
            return false
        }
        if needsRebuild {
            teardown()
            do {
                let (engine, players) = try Self.makeEngine(format: format, voices: voiceCount, gain: mixerGain)
                adopt(engine, players)
                log("audio: engine ready on \(Self.describeDefaultOutput())")
            } catch {
                startFailed(error)
                return false
            }
        }
        guard let engine else { return false }
        if engine.isRunning { return true }

        do {
            let status = try Self.start(engine, players, bufferFrames: bufferFrames)
            if status != noErr { log("audio: could not set buffer size (\(status))") }
        } catch {
            startFailed(error)
            return false
        }
        startedAt = mach_absolute_time()
        return true
    }

    private var mixerGain: Float { volume * Float(Self.fullScaleGain) }

    private enum StartError: LocalizedError {
        case stoppedAfterStart

        var errorDescription: String? { "engine stopped right after starting" }
    }

    /// Static, like `start`, so retries can run off the queue without touching state.
    private static func makeEngine(format: AVAudioFormat, voices: Int, gain: Float) throws
        -> (AVAudioEngine, [AVAudioPlayerNode])
    {
        let engine = AVAudioEngine()
        let players = (0..<voices).map { _ in AVAudioPlayerNode() }
        for player in players {
            engine.attach(player)
            try engine.connectNode(player, to: engine.mainMixerNode, format: format)
        }
        engine.mainMixerNode.outputVolume = gain
        engine.prepare()
        return (engine, players)
    }

    /// Starts the engine and its players. Returns the status of the buffer
    /// size request; the engine plays even if that was refused.
    private static func start(_ engine: AVAudioEngine, _ players: [AVAudioPlayerNode], bufferFrames: UInt32) throws
        -> OSStatus
    {
        let status = applyBufferSize(engine, frames: bufferFrames)
        try engine.start()
        // start() can succeed while the engine stops again straight away.
        guard engine.isRunning else { throw StartError.stoppedAfterStart }
        // Not play(): on a device that runs no IO cycle it raises an
        // Objective-C exception, which Swift can't catch. This throws instead.
        for player in players where !player.isPlaying { try player.playAudio() }
        return status
    }

    // MARK: - Recovery

    /// Drops the engine and schedules the next try. Only the first failure in
    /// a row is logged, so a long outage doesn't fill the agent's log.
    private func startFailed(_ error: Error) {
        if failedStarts == 0 {
            failingSince = Date()
            log("audio: engine failed to start: \(Self.describe(error)); retrying in the background")
        }
        failedStarts += 1
        // Stopping may wait on the same stalled device, so it isn't done here.
        teardown(on: retryQueue)
        idleTimer?.cancel()
        idleTimer = nil
        retryAt = mach_absolute_time() + Self.hostTicks(retryDelay)
        retryDelay = min(retryDelay * 2, Self.maxRetryDelay)
    }

    /// Tries a new engine in the background if the last try was long enough
    /// ago. Called when there's a sound to play, so an idle disk never opens
    /// the device.
    private func retryIfDue() {
        guard !retrying, mach_absolute_time() >= retryAt else { return }
        retrying = true
        let token = retryToken
        let (format, voices, gain, frames) = (format, voiceCount, mixerGain, bufferFrames)
        retryQueue.async { [weak self] in
            let result = Result {
                let (engine, players) = try Self.makeEngine(format: format, voices: voices, gain: gain)
                do {
                    _ = try Self.start(engine, players, bufferFrames: frames)
                } catch {
                    engine.stop()
                    throw error
                }
                return (engine, players)
            }
            self?.queue.async { self?.retryFinished(result, token: token) }
        }
    }

    private func retryFinished(_ result: Result<(AVAudioEngine, [AVAudioPlayerNode]), Error>, token: Int) {
        retrying = false
        guard token == retryToken else {
            // Muted or on another device since: says nothing about the output
            // as it is now, so don't use it or count it.
            if case .success(let (engine, _)) = result { retryQueue.async { engine.stop() } }
            return
        }
        switch result {
        case .failure(let error):
            startFailed(error)
        case .success(let (engine, _)) where !engine.isRunning:
            retryQueue.async { engine.stop() }
            startFailed(StartError.stoppedAfterStart)
        case .success(let (engine, players)):
            adopt(engine, players)
            startedAt = builtAt
            log("audio: working again on \(Self.describeDefaultOutput()) after \(failedStarts) failed "
                + "\(failedStarts == 1 ? "start" : "starts") in \(Int(Date().timeIntervalSince(failingSince))) s")
            failedStarts = 0
            retryDelay = Self.firstRetryDelay
            armIdleTimer()
        }
    }

    /// AVFAudio puts the useful text under "Reason"; the standard description
    /// is only a code.
    private static func describe(_ error: Error) -> String {
        let text = (error as NSError).userInfo["Reason"] as? String ?? error.localizedDescription
        return text.hasSuffix(".") ? String(text.dropLast()) : text
    }

    /// Takes a new engine into use.
    private func adopt(_ engine: AVAudioEngine, _ players: [AVAudioPlayerNode]) {
        engine.mainMixerNode.outputVolume = mixerGain
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self, weak engine] _ in
            self?.queue.async {
                guard let self, let engine, engine === self.engine else { return }
                // A device switch rebuilds the engine straight away (see the
                // HAL listener); the new engine often reports a configuration
                // change while it settles. Rebuilding again would cut off
                // sounds for nothing: if the engine did stop, ensureRunning()
                // restarts it, and rebuilds only if that fails.
                guard mach_absolute_time() - self.builtAt > Self.hostTicks(0.5) else { return }
                self.log("audio: output configuration changed; will rebuild")
                self.needsRebuild = true
            }
        }
        self.engine = engine
        self.players = players
        builtAt = mach_absolute_time()
        needsRebuild = false
        nextVoice = 0
    }

    /// Lets go of the engine, stopping it on `other` if given.
    private func teardown(on other: DispatchQueue? = nil) {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        if let engine {
            let stop = { [players] in
                engine.stop()
                for player in players { engine.detach(player) }
            }
            if let other { other.async(execute: stop) } else { stop() }
        }
        players = []
        engine = nil
        needsRebuild = true
    }

    private func armIdleTimer() {
        if idleTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in self?.idle() }
            timer.schedule(deadline: .now() + idleTimeout, leeway: .milliseconds(300))
            timer.resume()
            idleTimer = timer
        } else {
            idleTimer?.schedule(deadline: .now() + idleTimeout, leeway: .milliseconds(300))
        }
    }

    private func idle() {
        idleTimer?.cancel()
        idleTimer = nil
        // pause() releases coreaudiod's sleep assertion just like stop(), but
        // keeps the engine prepared, so the next start() is faster (measured
        // on macOS 27.2: ~6-9 ms after pause vs ~7-16 ms after stop).
        if let engine, engine.isRunning {
            // Not logged: this happens every few seconds in normal use and
            // would grow the agent's log without bound.
            engine.pause()
        }
    }

    private static func applyBufferSize(_ engine: AVAudioEngine, frames: UInt32) -> OSStatus {
        guard let unit = engine.outputNode.audioUnit else { return noErr }
        var frames = frames
        return AudioUnitSetProperty(
            unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0,
            &frames, UInt32(MemoryLayout<UInt32>.size)
        )
    }

    // MARK: - Output device

    private static var defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    private func listenForDefaultDeviceChanges() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.log("audio: default output changed to \(Self.describeDefaultOutput())")
            self.needsRebuild = true
            // Another output deserves a try at once, if starts were failing.
            self.retryToken += 1
            self.retryDelay = Self.firstRetryDelay
            self.retryAt = 0
            self.speakerSelected = Self.defaultOutputIsBuiltInSpeaker()
            if self.speakerSelected {
                // Rebuild now if sound is playing, so the next click isn't lost.
                if self.isRunning { _ = self.ensureRunning() }
            } else {
                // Let go of the engine at once, and drop deferred sounds.
                self.generation += 1
                self.idleTimer?.cancel()
                self.idleTimer = nil
                self.teardown()
            }
        }
        var address = Self.defaultOutputAddress
        let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
        if status == noErr { deviceListener = block }
    }

    private static func defaultOutputDevice() -> AudioDeviceID? {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = defaultOutputAddress
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr
        else { return nil }
        return device
    }

    private static func uint32Property(_ device: AudioDeviceID, _ selector: AudioObjectPropertySelector,
                                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    /// True when the default output is the Mac's own speaker: a built-in
    /// device whose output data source, where it reports one, is the speaker
    /// ('ispk') rather than the headphone jack.
    static func defaultOutputIsBuiltInSpeaker() -> Bool {
        guard let device = defaultOutputDevice(),
              uint32Property(device, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn
        else { return false }
        let speakerSource: UInt32 = 0x6973_706B  // 'ispk'
        guard let source = uint32Property(device, kAudioDevicePropertyDataSource, scope: kAudioObjectPropertyScopeOutput)
        else { return true }
        return source == speakerSource
    }

    static func describeDefaultOutput() -> String {
        guard let device = defaultOutputDevice() else { return "unknown output" }
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let nameStatus = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name)
        let label = nameStatus == noErr ? (name?.takeRetainedValue() as String? ?? "output") : "output"
        return defaultOutputIsBuiltInSpeaker() ? label : "\(label) (silent: Whirr plays only on the built-in speaker)"
    }

    // MARK: - Time

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func hostTicks(_ seconds: TimeInterval) -> UInt64 {
        UInt64(seconds * 1_000_000_000 * Double(timebase.denom) / Double(timebase.numer))
    }
}
