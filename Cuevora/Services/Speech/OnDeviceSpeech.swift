import AVFoundation
import Foundation
import Speech

@MainActor
final class OnDeviceSpeech: NSObject, ObservableObject {
    @Published private(set) var listening = false
    @Published private(set) var lastTranscript = ""
    @Published private(set) var events: [TranscriptEvent] = []
    @Published private(set) var message: String?
    @Published private(set) var commandToken = 0
    @Published private(set) var latestCommand: VoiceCommand = .unknown

    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let audioEngine = AVAudioEngine()
    private var recordingInProgress = false
    private var tapInstalled = false
    private var commandStream = VoiceCommandStream()
    private var settleTask: Task<Void, Never>?
    /// Each start gets a new number, so a cancelled task's late callback cannot stop or restart a newer one.
    private var generation = 0
    private var quickFailures = 0
    private var taskStartedAt = Date()
    private var heardSpeechInTask = false
    private var lastResultAt = Date.distantPast

    var localeIdentifier: String { Locale.current.identifier }

    func setRecordingInProgress(_ recording: Bool) {
        let current: MicrophoneOwner = recordingInProgress ? .recording : (listening ? .speech : .idle)
        let next = MicrophoneOwner.request(recording ? .recording : .idle, while: current)
        recordingInProgress = next == .recording
        if recordingInProgress { stop(reason: SpeechPrivacy.recordingContentionNote) }
    }

    func start() {
        quickFailures = 0
        let gate = SpeechGate(
            onDeviceSupported: SFSpeechRecognizer(locale: .current)?.supportsOnDeviceRecognition == true,
            permissionGranted: SFSpeechRecognizer.authorizationStatus() != .denied && SFSpeechRecognizer.authorizationStatus() != .restricted,
            recordingInProgress: recordingInProgress,
            localeIdentifier: localeIdentifier
        )
        guard gate.onDeviceSupported else {
            message = SpeechGate(onDeviceSupported: false, permissionGranted: true, recordingInProgress: false, localeIdentifier: localeIdentifier).unavailableReason
            return
        }
        guard !recordingInProgress else {
            message = gate.unavailableReason
            return
        }
        SFSpeechRecognizer.requestAuthorization { status in
            Task { @MainActor in
                guard status == .authorized else {
                    self.message = SpeechGate(onDeviceSupported: true, permissionGranted: false, recordingInProgress: false, localeIdentifier: self.localeIdentifier).unavailableReason
                    return
                }
                self.begin()
            }
        }
    }

    func stop(reason: String? = nil) {
        generation += 1
        settleTask?.cancel()
        settleTask = nil
        commandStream.restart()
        if audioEngine.isRunning { audioEngine.stop() }
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        listening = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        if let reason { message = reason }
    }

    func resetTranscript() {
        events = []
        lastTranscript = ""
        latestCommand = .unknown
    }

    private func begin() {
        stop()
        guard let recognizer = SFSpeechRecognizer(locale: .current), recognizer.supportsOnDeviceRecognition else {
            message = SpeechGate(onDeviceSupported: false, permissionGranted: true, recordingInProgress: false, localeIdentifier: localeIdentifier).unavailableReason
            return
        }
        self.recognizer = recognizer
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        self.request = request
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: [.duckOthers])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            let input = audioEngine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0 else {
                message = "The microphone is not available for on-device recognition. Prompting continues at the speed you set."
                return
            }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak request] buffer, _ in
                request?.append(buffer)
            }
            tapInstalled = true
            audioEngine.prepare()
            try audioEngine.start()
        } catch {
            stop(reason: "Speech recognition could not start. Prompting continues at the speed you set.")
            return
        }
        listening = true
        message = "Listening on this device. Say play, pause, faster, slower or go back, then pause for a moment."
        let taskGeneration = generation
        taskStartedAt = Date()
        heardSpeechInTask = false
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, taskGeneration == self.generation else { return }
                if let result {
                    self.heardSpeechInTask = true
                    self.quickFailures = 0
                    let text = result.bestTranscription.formattedString
                    let now = Date()
                    let afterSilence = !result.isFinal && now.timeIntervalSince(self.lastResultAt) > VoiceCommandStream.silenceGap
                    self.lastResultAt = now
                    self.lastTranscript = text
                    self.commandStream.update(text, afterSilence: afterSilence)
                    if result.isFinal {
                        self.recordFinal(text, confidence: Double(result.bestTranscription.segments.last?.confidence ?? 0))
                        self.settleCommand()
                        self.restartAfterTaskEnded()
                        return
                    }
                    self.scheduleSettle(generation: taskGeneration)
                }
                if error != nil {
                    self.settleCommand()
                    if !self.heardSpeechInTask && Date().timeIntervalSince(self.taskStartedAt) < 2 {
                        self.quickFailures += 1
                    }
                    if self.quickFailures >= 3 {
                        let gate = SpeechGate(onDeviceSupported: true, permissionGranted: true, recordingInProgress: false, localeIdentifier: self.localeIdentifier, recognizerAvailable: false)
                        self.stop(reason: gate.unavailableReason)
                    } else {
                        self.restartAfterTaskEnded()
                    }
                }
            }
        }
    }

    private func scheduleSettle(generation taskGeneration: Int) {
        settleTask?.cancel()
        settleTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(VoiceCommandStream.settleDelay))
            guard !Task.isCancelled, taskGeneration == self.generation else { return }
            self.settleCommand()
        }
    }

    private func settleCommand() {
        settleTask?.cancel()
        settleTask = nil
        let command = commandStream.settle()
        guard command != .unknown else { return }
        latestCommand = command
        commandToken += 1
        message = "Heard “\(command.rawValue)”. Still listening."
    }

    private func recordFinal(_ text: String, confidence: Double) {
        events.append(TranscriptEvent(
            transcript: text,
            confidence: confidence,
            isFinal: true,
            timestamp: Date().timeIntervalSince1970 * 1000,
            source: "on-device"
        ))
        if events.count > 50 { events.removeFirst(events.count - 50) }
    }

    /// The recognizer ends a task after silence or at a final result. Listening continues until the person turns it off.
    private func restartAfterTaskEnded() {
        guard listening, !recordingInProgress else { return }
        let restartGeneration = generation
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard restartGeneration == self.generation, self.listening, !self.recordingInProgress else { return }
            self.begin()
        }
    }
}
