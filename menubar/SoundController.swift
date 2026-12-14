import AppKit
import AVFoundation
import AudioToolbox
import Combine
import CoreAudio

struct InputLevel: Equatable {
    var rmsDB: Double = -60
    var peakDB: Double = -60
    var clipping = false
    var fraction: Double { max(0, min(1, (rmsDB + 60) / 60)) }
    static func measure(_ samples: UnsafeBufferPointer<Float>) -> InputLevel {
        guard !samples.isEmpty else { return InputLevel() }
        var sum: Double = 0, peak: Double = 0
        for value in samples { if value.isFinite { let v = Double(value); sum += v * v; peak = max(peak, abs(v)) } }
        return from(sum: sum, count: samples.count, peak: peak)
    }
    static func from(sum: Double, count: Int, peak: Double) -> InputLevel {
        guard count > 0, sum.isFinite, peak.isFinite else { return InputLevel() }
        let rms = sqrt(max(0, sum) / Double(count))
        return InputLevel(
            rmsDB: max(-60, min(0, 20 * log10(max(rms, 0.000001)))),
            peakDB: max(-60, min(0, 20 * log10(max(peak, 0.000001)))), clipping: peak >= 0.99)
    }
}
private final class LevelAccumulator {
    private let lock = NSLock()
    private var latest = InputLevel()
    private var at: TimeInterval = 0
    func receive(_ buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let frames = Int(buffer.frameLength), count = Int(buffer.format.channelCount)
        guard !buffer.format.isInterleaved, count > 0 else { return }
        var sum: Double = 0, peak: Double = 0
        for channel in 0..<count {
            for frame in 0..<frames {
                let v = Double(channels[channel][frame]); if v.isFinite { sum += v * v; peak = max(peak, abs(v)) }
            }
        }
        let value = InputLevel.from(sum: sum, count: count * frames, peak: peak)
        lock.lock(); latest = value; at = ProcessInfo.processInfo.systemUptime; lock.unlock()
    }
    func read() -> (InputLevel, Bool) {
        lock.lock(); defer { lock.unlock() }
        return (latest, ProcessInfo.processInfo.systemUptime - at < 1)
    }
}

final class SoundController: ObservableObject {
    @Published var snapshot = SoundSnapshot()
    @Published var error: String?
    @Published var changingMode = false
    @Published var metering = false
    @Published var meterPending = false
    @Published var level = InputLevel()
    @Published var receivingAudio = false
    @Published var permission = AVCaptureDevice.authorizationStatus(for: .audio)
    private var visible = false
    private var timer: Timer?
    private var levelTimer: Timer?
    private var engine: AVAudioEngine?
    private var accumulator: LevelAccumulator?
    private var restartTimes: [TimeInterval] = []
    private var recovering = false
    private var meterDevice: AudioDeviceID = 0
    private var permissionGeneration = 0
    private let preview: Bool
    init(snapshot: SoundSnapshot? = nil) {
        preview = snapshot != nil
        if let snapshot { self.snapshot = snapshot }
        NotificationCenter.default.addObserver(
            self, selector: #selector(audioConfigurationChanged), name: .AVAudioEngineConfigurationChange, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(sleeping), name: NSWorkspace.willSleepNotification, object: nil)
    }
    deinit {
        timer?.invalidate(); levelTimer?.invalidate(); engine?.stop(); NotificationCenter.default.removeObserver(self);
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }
    func setVisible(_ value: Bool) {
        visible = value
        timer?.invalidate(); timer = nil
        if !value { stopMeter(); return }
        guard !preview else { return }
        refresh()
        // Runs only while the Sound tab is on screen; tolerance lets macOS
        // coalesce the wakeup with other timers.
        let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
        timer.tolerance = 0.25; self.timer = timer
    }
    func refresh() {
        guard !preview else { return }
        var next = SoundHardware.read()
        if changingMode && next.output == snapshot.output { next.noiseMode = snapshot.noiseMode }
        if metering && next.input != meterDevice {
            stopMeter(); error = "The microphone changed. Start the meter again for the new input."
        }
        // Publish only real changes so an idle tab does not re-render every second.
        if next != snapshot { snapshot = next }
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status != permission { permission = status }
        if metering && permission != .authorized { stopMeter() }
    }
    private func perform(_ action: () throws -> Void) {
        guard !preview else { return }
        error = nil
        do { try action() } catch { self.error = error.localizedDescription }
        refresh()
    }
    func select(_ id: AudioDeviceID, input: Bool) {
        let restart = input && metering
        if input { stopMeter() }
        perform { try SoundHardware.select(id, input: input) }
        if restart && snapshot.input == id { startMeter() }
    }
    func volume(_ value: Double, input: Bool) {
        perform { try SoundHardware.setVolume(input ? snapshot.input : snapshot.output, input: input, value: value) }
    }
    func mute() {
        perform {
            guard let muted = snapshot.muted,
                SoundHardware.uint(1, kAudioHardwarePropertyDefaultOutputDevice) == snapshot.output
            else { throw SoundFailure("The active output changed. Try again.") }
            try SoundHardware.writeUInt(
                snapshot.output, SoundHardware.address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput),
                muted ? 0 : 1)
            guard
                SoundHardware.uint(snapshot.output, kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
                    == (muted ? 0 : 1)
            else { throw SoundFailure("Mute change was not confirmed.") }
        }
    }
    func noise(_ mode: NoiseMode) {
        guard !preview, !changingMode, snapshot.noiseWritable, snapshot.noiseModes.contains(mode) else { return }
        let device = snapshot.output
        changingMode = true; error = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var failure: String?
            do {
                guard SoundHardware.uint(1, kAudioHardwarePropertyDefaultOutputDevice) == device,
                    NoiseMode.available(mask: SoundHardware.uint(device, SoundHardware.listeningSupport) ?? 0).contains(
                        mode)
                else { throw SoundFailure("The AirPods output changed. Try again.") }
                try SoundHardware.writeUInt(device, SoundHardware.address(SoundHardware.listening), mode.rawValue)
                // HAL can report an optimistic cached value. Allow one second of system
                // reconciliation, especially when Off is disabled by the user's AirPods preferences.
                Thread.sleep(forTimeInterval: 1)
                guard SoundHardware.uint(1, kAudioHardwarePropertyDefaultOutputDevice) == device,
                    SoundHardware.uint(device, SoundHardware.listening) == mode.rawValue
                else {
                    throw SoundFailure(
                        mode == .off
                            ? "Off was not confirmed. Enable Off Listening Mode in your AirPods settings if available."
                            : "macOS did not confirm the listening mode. Try again.")
                }
            } catch { failure = error.localizedDescription }
            DispatchQueue.main.async {
                self?.changingMode = false; self?.error = failure; self?.refresh()
            }
        }
    }
    func startMeter() {
        guard visible, !preview, !metering, !meterPending, snapshot.input != 0 else { return }
        error = nil; permission = AVCaptureDevice.authorizationStatus(for: .audio)
        if permission == .notDetermined {
            meterPending = true; permissionGeneration += 1; let generation = permissionGeneration
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] allowed in
                DispatchQueue.main.async {
                    guard let self, self.permissionGeneration == generation else { return }
                    self.meterPending = false; self.permission = AVCaptureDevice.authorizationStatus(for: .audio)
                    if allowed && self.visible { self.startMeter() }
                }
            }
            return
        }
        guard permission == .authorized else {
            error = "Enable Microphone access for AIUsageBar in System Settings to use the level meter."; return
        }
        refresh()
        let target = snapshot.input
        guard target != 0 else { return }
        let engine = AVAudioEngine(), accumulator = LevelAccumulator()
        let node = engine.inputNode
        guard let unit = node.audioUnit else { error = "This input cannot be metered."; return }
        var actual: UInt32 = 0, size: UInt32 = 4
        guard
            AudioUnitGetProperty(
                unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &actual, &size) == noErr
        else { error = "Microphone selection could not be read."; return }
        // Setting even the current device forces an asynchronous I/O rebuild on
        // Bluetooth. Keep the engine's existing default when it already matches.
        if actual != target {
            var device = target
            guard
                AudioUnitSetProperty(
                    unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, 4) == noErr
            else { error = "Could not attach the meter to the selected microphone."; return }
            guard
                AudioUnitGetProperty(
                    unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &actual, &size) == noErr,
                actual == target
            else { error = "Microphone selection could not be verified."; return }
        }
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0, format.commonFormat == .pcmFormatFloat32,
            !format.isInterleaved
        else { error = "This microphone's audio format is not supported by the meter."; return }
        node.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in accumulator.receive(buffer) }
        do {
            try engine.start()
            self.engine = engine; self.accumulator = accumulator; restartTimes = []; meterDevice = target;
            metering = true; receivingAudio = false
            let levelTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                guard let self, self.metering else { return }
                let (level, fresh) = self.accumulator?.read() ?? (InputLevel(), false)
                if level != self.level { self.level = level }
                if fresh != self.receivingAudio { self.receivingAudio = fresh }
            }
            levelTimer.tolerance = 0.02; self.levelTimer = levelTimer
        } catch {
            node.removeTap(onBus: 0); engine.stop();
            self.error = "Could not start the microphone meter: " + error.localizedDescription
        }
    }
    func stopMeter() {
        // Bumping the generation cancels a pending permission callback.
        permissionGeneration += 1
        // Hiding the tab calls this even when idle; skip republishing unchanged state.
        guard metering || meterPending || engine != nil || levelTimer != nil || receivingAudio || level != InputLevel()
        else { return }
        meterPending = false
        levelTimer?.invalidate(); levelTimer = nil
        if let engine { engine.inputNode.removeTap(onBus: 0); engine.stop() }
        engine = nil; accumulator = nil; recovering = false; meterDevice = 0; metering = false; receivingAudio = false;
        level = InputLevel()
    }
    @objc private func audioConfigurationChanged(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.metering, let source = note.object as? AVAudioEngine, source === self.engine else {
                return
            }
            // A notification queued during input-node construction can arrive
            // after a successful start. Only a stopped engine needs intervention.
            if source.isRunning && SoundHardware.uint(1, kAudioHardwarePropertyDefaultInputDevice) == self.meterDevice {
                return
            }
            guard !self.recovering else { return }
            self.recovering = true
            let now = ProcessInfo.processInfo.systemUptime
            self.restartTimes = self.restartTimes.filter { now - $0 < 10 }
            guard self.restartTimes.count < 3 else {
                self.stopMeter();
                self.error = "The microphone keeps changing format. Select another input and test again."; return
            }
            self.restartTimes.append(now)
            self.receivingAudio = false; self.level = InputLevel()
            let generation = self.permissionGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self, weak source] in
                guard let self, let source, self.visible, self.metering, self.engine === source,
                    self.permissionGeneration == generation
                else { return }
                guard SoundHardware.uint(1, kAudioHardwarePropertyDefaultInputDevice) == self.meterDevice,
                    AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
                else { self.stopMeter(); self.refresh(); return }
                defer { self.recovering = false }
                let node = source.inputNode, format = source.inputNode.outputFormat(forBus: 0)
                guard format.sampleRate > 0, format.channelCount > 0 else {
                    self.stopMeter(); self.error = "The microphone disconnected."; return
                }
                node.removeTap(onBus: 0)
                let accumulator = LevelAccumulator(); self.accumulator = accumulator
                node.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in accumulator.receive(buffer) }
                do { try source.start() } catch {
                    self.stopMeter(); self.error = "Could not restart the microphone after its format changed."
                }
            }
        }
    }
    @objc private func sleeping() { stopMeter() }
    func microphoneModes() { AVCaptureDevice.showSystemUserInterface(.microphoneModes) }
    func openSettings(microphone: Bool = false) {
        let url =
            microphone
            ? "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
            : "x-apple.systempreferences:com.apple.Sound-Settings.extension"
        if let url = URL(string: url) { NSWorkspace.shared.open(url) }
    }
}
