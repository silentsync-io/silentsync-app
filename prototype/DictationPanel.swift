import AppKit
import SwiftUI

@MainActor
final class DictationSession: ObservableObject {
    enum Mode: String, CaseIterable, Identifiable {
        case savedPhrases = "Saved Phrases"
        case openDictation = "Open Dictation"
        var id: Self { self }
    }

    private enum Purpose {
        case openDictation, matchPhrase, practice(String), check(String?)
        case contribute(ContributionPrompt), calibrate(ContributionPrompt), calibrationCheck
    }

    @Published var mode = Mode.savedPhrases
    @Published var practiceText = ""
    @Published var transcript = ""
    @Published private(set) var result: CompactDecoding?
    @Published private(set) var error: String?
    @Published private(set) var message: String?
    @Published private(set) var pendingPractice: PhraseTemplate?
    @Published private(set) var suggestion: String?
    @Published private(set) var profile = PhraseProfileStore.State()
    @Published private(set) var reviewPattern: PhrasePattern?
    @Published private(set) var checking = false
    @Published private(set) var checks: [PhraseExample] = []
    @Published private(set) var contributing = false
    @Published private(set) var calibration: GuidedCalibration?
    @Published private(set) var calibrationCheck: PhraseCalibrationCheck?
    @Published private(set) var calibrationReport: PhraseCalibrationReport?
    @Published var checkLabel: String?
    @Published private(set) var profilesAvailable = true
    @Published private(set) var processing = false
    @Published private(set) var capturing = false
    let recorder = PilotRecorder(recordsMovies: false)
    let contribution = ClipContribution()
    private let modelURL = Bundle.main.url(forResource: "SilentVisual", withExtension: "mlmodelc")
    private let poolURL = Bundle.main.url(forResource: "SilentPool", withExtension: "mlmodelc")
    private let profiles: PhraseProfileStore
    private var recognizer: CompactDictation?
    private var pool: PhrasePool?
    private var task: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var trainingTimer: Task<Void, Never>?
    private var sequence = UUID()
    private var open = false
    private var purpose = Purpose.openDictation

    init(profiles: PhraseProfileStore = PhraseProfileStore()) {
        self.profiles = profiles
    }

    var modelAvailable: Bool { mode == .savedPhrases ? poolURL != nil : modelURL != nil }
    var supportsOpenDictation: Bool { modelURL != nil }
    var phraseEngineReady: Bool { pool != nil }
    var phraseNames: [String] { Array(Set(profile.active.templates.map(\.phrase))).sorted() }
    var isCalibrating: Bool { calibration != nil }
    var hasCalibration: Bool {
        !contribution.calibrationPrompts.isEmpty && contribution.calibrationPrompts.allSatisfy {
            phraseNames.contains($0.text)
        }
    }
    var knownChecks: Int { checks.compactMap(\.label).count }
    var suggestedCheckPhrase: String? {
        let counts = Dictionary(grouping: profile.feedback.compactMap(\.label), by: { $0 }).mapValues(\.count)
        return phraseNames.max { counts[$0, default: 0] < counts[$1, default: 0] }
            .flatMap { counts[$0, default: 0] > 0 ? $0 : nil }
    }
    var canScoreChecks: Bool { PhraseLearning.sufficientValidation(checks) }
    var canCompare: Bool { mode == .openDictation || (profilesAvailable && phraseNames.count >= 2) }
    var isPracticing: Bool {
        if case .practice = purpose { return true }
        return false
    }

    func show() {
        open = true
        do {
            profile = try profiles.load()
            profilesAvailable = true
        } catch {
            profilesAvailable = false
            self.error = error.localizedDescription
        }
        calibrationReport = try? profiles.loadCalibrationReport()
        trainingTimer?.cancel()
        trainingTimer = Task { [weak self] in
            while !Task.isCancelled {
                self?.runScheduledTraining()
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }

    func close() {
        open = false
        trainingTimer?.cancel()
        trainingTimer = nil
        cancelTake()
        pendingPractice = nil
        dismissSuggestion()
        stopCheck()
        endContribution()
        cancelCalibration()
        cancelCalibrationCheck()
        task?.cancel()
        recognizer = nil
        pool = nil
        recorder.disable()
    }

    func cameraChanged() {
        if capturing {
            cancelTake()
            error = "The camera changed during capture. Start another take."
        }
    }

    func startTake() {
        guard canCompare, modelAvailable, !isCalibrating, calibrationCheck == nil else { return }
        if checking {
            guard checks.count < PhraseLearning.exampleLimit else { return }
            begin(.check(checkLabel))
        } else {
            begin(mode == .savedPhrases ? .matchPhrase : .openDictation)
        }
    }

    func startPractice() {
        guard profilesAvailable, modelAvailable, !checking, !isCalibrating, calibrationCheck == nil else { return }
        let phrase = practiceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phrase.isEmpty, phrase.count <= 200 else {
            error = "Enter a phrase with up to 200 characters."
            return
        }
        let guided = Set(contribution.calibrationPrompts.map(\.text))
        let personalCount = phraseNames.filter { !guided.contains($0) }.count
        guard phraseNames.contains(phrase) || guided.contains(phrase) ||
              personalCount < PhraseProfileStore.maximumPersonalPhrases else {
            error = "Remove a saved phrase before adding another."
            return
        }
        begin(.practice(phrase))
    }

    private func begin(_ purpose: Purpose) {
        guard recorder.ready, recorder.guideAvailable, !recorder.changing,
              !processing, !capturing, pendingPractice == nil else { return }
        self.purpose = purpose
        error = nil
        message = nil
        dismissSuggestion()
        result = nil
        sequence = UUID()
        capturing = true
        recorder.guide.beginMouthTake()
        timer = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(10))
                self?.finishTake()
            } catch is CancellationError {
                return
            } catch {
                self?.cancelTake()
            }
        }
    }

    func finishTake() {
        guard capturing else { return }
        timer?.cancel()
        timer = nil
        capturing = false
        processing = true
        let take = sequence
        let purpose = purpose
        recorder.guide.finishMouthTake { [weak self] result in
            guard let self, open, sequence == take else { return }
            switch result {
            case .success(let frames):
                switch purpose {
                case .openDictation: process(frames)
                case .matchPhrase, .practice, .check, .calibrate, .calibrationCheck: processPhrase(frames)
                case .contribute(let prompt):
                    contribution.add(frames, for: prompt)
                    processing = false
                }
            case .failure(let failure):
                if case .calibrationCheck = purpose {
                    recordCalibrationCheck(baseline: nil, calibrated: nil, usable: false)
                } else {
                    error = failure.localizedDescription
                }
                processing = false
            }
        }
    }

    func savePractice() {
        guard let pendingPractice else { return }
        var updated = profile
        updated.active = PhraseRecognition(templates: PhraseLearning.adding(pendingPractice, to: profile.active.templates),
                                           maximumDistance: profile.active.maximumDistance)
        updated.previous = nil
        if saveProfile(updated) {
            self.pendingPractice = nil
            message = "Practice take saved."
        }
    }

    func discardPractice() {
        pendingPractice = nil
        error = nil
    }

    func useSuggestion() {
        if let suggestion { append(suggestion) }
        dismissSuggestion()
    }

    func dismissSuggestion() {
        suggestion = nil
        reviewPattern = nil
    }

    func modeChanged() {
        dismissSuggestion()
        stopCheck()
        endContribution()
        cancelCalibration()
        cancelCalibrationCheck()
        if mode == .savedPhrases { recognizer = nil } else { pool = nil }
    }

    func removePhrase(_ phrase: String) {
        guard !checking else { return }
        var updated = profile
        updated.active = PhraseRecognition(templates: profile.active.templates.filter { $0.phrase != phrase },
                                           maximumDistance: profile.active.maximumDistance)
        updated.previous = nil
        updated.feedback.removeAll { $0.label == phrase }
        updated.validation.removeAll { $0.label == phrase }
        if updated.calibration.contains(where: { $0.phrase == phrase }) { updated.calibration = [] }
        if saveProfile(updated) {
            dismissSuggestion()
            message = "Saved phrase removed."
        }
    }

    func setLearning(_ enabled: Bool) {
        var updated = profile
        updated.learning = enabled
        if saveProfile(updated) && !enabled { reviewPattern = nil }
    }

    func learnCorrection(_ label: String?) {
        guard profile.learning, let reviewPattern, label.map(phraseNames.contains) ?? true else { return }
        var updated = profile
        updated.feedback = Array((updated.feedback + [PhraseExample(label: label, pattern: reviewPattern)])
            .suffix(PhraseLearning.exampleLimit))
        if saveProfile(updated) {
            dismissSuggestion()
            message = "Saved on this Mac for the next accuracy check."
        }
    }

    func undoLearning() {
        guard let previous = profile.previous, !checking else { return }
        var updated = profile
        updated.active = previous
        updated.previous = nil
        if saveProfile(updated) {
            dismissSuggestion()
            message = "Restored the previous phrase profile."
        }
    }

    func beginCheck() {
        guard !profile.feedback.isEmpty, canCompare, !capturing, !processing else { return }
        dismissSuggestion()
        checking = true
        checks = []
        checkLabel = suggestedCheckPhrase ?? phraseNames.first
        message = nil
    }

    func clearLearningExamples() {
        var updated = profile
        updated.feedback = []
        updated.validation = []
        if saveProfile(updated) {
            dismissSuggestion()
            message = "Local correction examples cleared."
        }
    }

    func stopCheck() {
        checking = false
        checks = []
        checkLabel = nil
    }

    func showContribution() {
        guard !capturing, !processing, !checking, !isCalibrating, calibrationCheck == nil,
              pendingPractice == nil else { return }
        dismissSuggestion()
        contributing = true
        contribution.show()
    }

    func endContribution() {
        contributing = false
        contribution.clearDraft()
    }

    func recordContribution(_ prompt: ContributionPrompt) {
        guard contributing, !contribution.busy, contribution.clips.count < ClipContribution.limit else { return }
        begin(.contribute(prompt))
    }

    func startCalibration() {
        let prompts = contribution.calibrationPrompts
        guard profilesAvailable, modelAvailable, !capturing, !processing, !checking, !contributing, calibrationCheck == nil,
              pendingPractice == nil, prompts.count == GuidedCalibration.promptCount else { return }
        dismissSuggestion()
        error = nil
        message = nil
        calibration = GuidedCalibration(prompts: prompts)
    }

    func recordCalibration() {
        guard let calibration, let prompt = calibration.prompt, calibration.pending == nil else { return }
        begin(.calibrate(prompt))
    }

    func keepCalibrationTake() {
        calibration?.keepTake()
    }

    func retryCalibrationTake() {
        calibration?.pending = nil
        error = nil
    }

    func cancelCalibration() {
        calibration = nil
    }

    func saveCalibration(reviewSharing: Bool) {
        guard let calibration, calibration.takes.count == calibration.total else { return }
        var updated = profile
        updated.previous = profile.active.templates.isEmpty ? nil : profile.active
        updated.active = calibration.applying(to: profile.active)
        updated.calibration = calibration.takes.map(\.template)
        guard saveProfile(updated) else { return }
        self.calibration = nil
        message = "Calibration saved on this Mac."
        if reviewSharing {
            showContribution()
            contribution.reviewCalibration(calibration.takes.map(\.clip))
        }
    }

    func startCalibrationCheck() {
        guard !capturing, !processing, !checking, !contributing, !isCalibrating,
              pendingPractice == nil, profilesAvailable, modelAvailable else { return }
        dismissSuggestion()
        error = nil
        message = nil
        calibrationCheck = PhraseCalibrationCheck(templates: profile.calibration)
    }

    func recordCalibrationCheckTake() {
        guard calibrationCheck?.current != nil else { return }
        begin(.calibrationCheck)
    }

    func discardCalibrationCheckTake() {
        guard calibrationCheck != nil, capturing else { return }
        cancelTake()
    }

    func cancelCalibrationCheck() {
        calibrationCheck = nil
    }

    private func recordCalibrationCheck(baseline: String?, calibrated: String?, usable: Bool) {
        calibrationCheck?.record(baseline: baseline, calibrated: calibrated, usable: usable)
        if !usable { message = "This take counted as no suggestion." }
        guard let report = calibrationCheck?.report else { return }
        calibrationCheck = nil
        calibrationReport = report
        do {
            try profiles.saveCalibrationReport(report)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func scoreChecks() {
        guard checking, canScoreChecks, !processing, !capturing else { return }
        let validation = checks
        stopCheck()
        runTraining(validation, scheduled: false)
    }

    func scheduleChecks() {
        guard checking, canScoreChecks, !processing, !capturing, profile.schedule != nil else { return }
        var updated = profile
        updated.validation = checks
        if saveProfile(updated) {
            stopCheck()
            message = "Saved these check takes for the next scheduled run."
            runScheduledTraining()
        }
    }

    func setTrainingSchedule(_ schedule: PhraseTrainingSchedule?) {
        var updated = profile
        updated.schedule = schedule
        updated.nextRun = schedule?.next(after: .now)
        if schedule == nil { updated.validation = [] }
        _ = saveProfile(updated)
    }

    private func runScheduledTraining() {
        guard open, profilesAvailable, profile.learning, mode == .savedPhrases,
              !capturing, !processing, !checking, !isCalibrating, !contributing, calibrationCheck == nil,
              pendingPractice == nil, reviewPattern == nil, suggestion == nil,
              let due = profile.nextRun, due <= .now, !profile.feedback.isEmpty,
              PhraseLearning.sufficientValidation(profile.validation) else { return }
        runTraining(profile.validation, scheduled: true)
    }

    private func runTraining(_ validation: [PhraseExample], scheduled: Bool) {
        let current = profile
        processing = true
        task = Task {
            let result = await Task.detached(priority: .utility) {
                PhraseLearning.compare(active: current.active, feedback: current.feedback, validation: validation)
            }.value
            defer {
                processing = false
                task = nil
            }
            guard !Task.isCancelled, let result else { return }
            let count = validation.compactMap(\.label).count
            let run = PhraseTrainingRun(date: .now, promoted: result.improves, scheduled: scheduled,
                                        known: count, unknown: validation.count - count,
                                        before: result.before, candidate: result.after)
            var updated = current
            updated.lastRun = run
            if scheduled {
                updated.nextRun = current.schedule?.next(after: run.date)
                updated.validation = []
            }
            if result.improves {
                updated.previous = current.active
                updated.active = result.candidate
                updated.feedback = []
                updated.validation = []
            }
            if saveProfile(updated) { message = run.summary }
        }
    }

    private func saveProfile(_ updated: PhraseProfileStore.State) -> Bool {
        do {
            try profiles.save(updated)
            profile = updated
            error = nil
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func processPhrase(_ frames: CapturedMouthFrames) {
        guard let poolURL else { processing = false; return }
        let purpose = purpose
        task = Task {
            let worker = Task.detached(priority: .userInitiated) { [pool, profile, calibrationCheck] in
                let processor: PhrasePool
                if let pool { processor = pool } else { processor = try await PhrasePool(url: poolURL, requireANE: true) }
                let pattern = try PhraseMatcher.pattern(frames, pool: processor)
                switch purpose {
                case .matchPhrase:
                    return (processor, pattern, profile.active.recognize(pattern), nil as String?)
                case .calibrationCheck:
                    return (processor, pattern, calibrationCheck?.baseline.recognize(pattern),
                            calibrationCheck?.calibrated.recognize(pattern))
                default:
                    return (processor, pattern, nil as String?, nil as String?)
                }
            }
            defer {
                processing = false
                task = nil
            }
            do {
                let (processor, pattern, match, calibrated) = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                pool = processor
                switch purpose {
                case .practice(let phrase):
                    pendingPractice = PhraseTemplate(phrase: phrase, pattern: pattern)
                case .check(let label):
                    checks.append(PhraseExample(label: label, pattern: pattern))
                case .calibrate(let prompt):
                    guard frames.coverage >= 0.9 else { throw DictationFailure.framing }
                    calibration?.pending = GuidedCalibration.Take(
                        template: PhraseTemplate(phrase: prompt.text, pattern: pattern),
                        clip: ContributionClip(prompt: prompt, capture: frames)
                    )
                case .calibrationCheck:
                    recordCalibrationCheck(baseline: match, calibrated: calibrated, usable: true)
                case .matchPhrase:
                    suggestion = match
                    if profile.learning, frames.coverage >= 0.9 { reviewPattern = pattern }
                    if match == nil { message = "No confident match. Try mouthing the phrase again." }
                case .openDictation, .contribute:
                    break
                }
            } catch is CancellationError {
                return
            } catch {
                if case .calibrationCheck = purpose, let failure = error as? DictationFailure {
                    switch failure {
                    case .video, .framing:
                        recordCalibrationCheck(baseline: nil, calibrated: nil, usable: false)
                        return
                    case .model, .neuralEngine:
                        break
                    }
                }
                self.error = error.localizedDescription
            }
        }
    }

    private func append(_ text: String) {
        transcript += transcript.isEmpty ? text : "\n" + text
    }

    private func process(_ frames: CapturedMouthFrames) {
        guard let modelURL else { processing = false; return }
        task = Task {
            let worker = Task.detached(priority: .userInitiated) { [recognizer] in
                let model = try recognizer ?? CompactDictation(modelURL: modelURL)
                return (model, try model.decode(frames))
            }
            defer {
                processing = false
                task = nil
            }
            do {
                let (model, decoded) = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                recognizer = model
                result = decoded
                if decoded.text.isEmpty {
                    error = "No words recognized. Try a shorter phrase in good lighting."
                } else {
                    append(decoded.text)
                }
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func cancelTake() {
        sequence = UUID()
        timer?.cancel()
        timer = nil
        capturing = false
        if task == nil { processing = false }
        recorder.guide.cancelMouthTake()
    }
}

struct DictationEntry: View {
    @ObservedObject var recorder: PilotRecorder
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Silent Dictation", systemImage: "captions.bubble") {
            let hasPhraseModel = Bundle.main.url(forResource: "SilentPool", withExtension: "mlmodelc") != nil
            openWindow(id: hasPhraseModel ? "home" : "dictation")
        }
            .disabled(recorder.recording || recorder.ready || recorder.changing)
    }
}

struct DictationPanel: View {
    @StateObject private var session = DictationSession()

    var body: some View {
        DictationWorkspace(session: session, recorder: session.recorder)
    }
}

private struct DictationWorkspace: View {
    @ObservedObject var session: DictationSession
    @ObservedObject var recorder: PilotRecorder
    @StateObject private var speaker = SystemSpeechPlayer()
    @State private var phraseToRemove: String?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text(session.supportsOpenDictation ? "Silent Dictation" : "Saved Phrases")
                        .font(.largeTitle.weight(.semibold))
                    Spacer()
                    Button("Type to Speak", systemImage: "speaker.wave.2") { openWindow(id: "speech") }
                    StudioLabel(title: "Video only", icon: "mic.slash")
                }
                if session.supportsOpenDictation {
                    Picker("Recognition mode", selection: $session.mode) {
                        ForEach(DictationSession.Mode.allCases) { mode in Text(mode.rawValue).tag(mode) }
                    }
                    .pickerStyle(.segmented)
                    .disabled(session.capturing || session.processing || session.pendingPractice != nil ||
                              session.checking || session.contributing || session.isCalibrating ||
                              session.calibrationCheck != nil)
                }
                if let check = session.calibrationCheck { calibrationCheck(check) }
                if !recorder.cameras.isEmpty {
                    CameraControls(recorder: recorder, reviewingTake: session.capturing || session.processing)
                }
                if recorder.ready {
                    CameraStudio(recorder: recorder, isCapturing: session.capturing)
                }
                HStack {
                    if session.processing {
                        ProgressView().controlSize(.small)
                        Text("Reading the take").foregroundStyle(PilotTheme.muted)
                    } else if session.capturing {
                        Button(session.isPracticing ? "Finish practice" : session.checking || session.contributing ||
                               session.isCalibrating || session.calibrationCheck != nil ?
                               "Finish take" : "Read lips",
                               systemImage: "stop.fill", action: session.finishTake)
                            .buttonStyle(.borderedProminent)
                            .disabled(recorder.changing)
                        if session.calibrationCheck != nil {
                            Button("Discard take", action: session.discardCalibrationCheckTake)
                        }
                    } else if recorder.ready {
                        if !session.contributing && !session.isCalibrating && session.calibrationCheck == nil {
                            Button(session.checking ? "Record check take" : "Start take",
                                   systemImage: "record.circle", action: session.startTake)
                                .buttonStyle(.borderedProminent)
                                .disabled(!session.modelAvailable || !session.canCompare || !recorder.guideAvailable ||
                                          recorder.changing || session.pendingPractice != nil ||
                                          (session.checking && session.checks.count >= PhraseLearning.exampleLimit))
                        }
                        Button("Camera off", action: recorder.disable).disabled(recorder.changing)
                    } else if recorder.awaitingPermission {
                        ProgressView().controlSize(.small)
                        Text("Allow camera access in the macOS prompt.").foregroundStyle(PilotTheme.muted)
                    } else {
                        Button("Turn on camera", systemImage: "video", action: recorder.enable)
                            .buttonStyle(.borderedProminent)
                            .disabled(recorder.changing)
                    }
                    Spacer()
                    if let result = session.result {
                        Text("\(result.frames) frames · \(Int(result.inferenceMilliseconds.rounded())) ms to decode")
                            .font(.caption.monospacedDigit()).foregroundStyle(PilotTheme.muted)
                    } else if session.mode == .savedPhrases, session.phraseEngineReady {
                        Label("Neural Engine", systemImage: "cpu")
                            .font(.caption).foregroundStyle(PilotTheme.muted)
                    }
                }
                if session.contributing {
                    ContributionPanel(contribution: session.contribution,
                                      cameraReady: recorder.ready && recorder.guideAvailable && !recorder.changing,
                                      capturing: session.capturing || session.processing,
                                      record: session.recordContribution, close: session.endContribution)
                } else if let calibration = session.calibration {
                    guidedCalibration(calibration)
                } else if session.mode == .savedPhrases, session.modelAvailable {
                    if session.checking {
                        accuracyCheck
                    } else if session.calibrationCheck == nil {
                        Button(session.hasCalibration ? "Recalibrate" : "Start guided calibration",
                               systemImage: "viewfinder", action: session.startCalibration)
                            .disabled(!session.profilesAvailable || session.capturing || session.processing ||
                                      session.pendingPractice != nil)
                        if !session.profile.calibration.isEmpty {
                            Button("Measure calibration", systemImage: "chart.bar", action: session.startCalibrationCheck)
                                .disabled(session.capturing || session.processing || session.pendingPractice != nil)
                        }
                        if let report = session.calibrationReport { calibrationResults(report) }
                        phrasePractice
                        localLearning
                    }
                } else if !session.modelAvailable {
                    Text(session.mode == .savedPhrases ? "This build is missing the saved-phrase model."
                         : "Open dictation is still in testing. Try Saved Phrases for phrases you practice.")
                        .foregroundStyle(PilotTheme.muted)
                }
                if let error = session.error ?? recorder.error {
                    Text(error).foregroundStyle(.orange)
                } else if let message = session.message {
                    Text(message).foregroundStyle(PilotTheme.muted)
                }
                if session.suggestion != nil || session.reviewPattern != nil {
                    HStack {
                        Text(session.suggestion ?? "No saved phrase matched").font(.headline).textSelection(.enabled)
                        Spacer()
                        if session.suggestion != nil {
                            Button("Use phrase", action: session.useSuggestion).buttonStyle(.borderedProminent)
                        }
                        if session.reviewPattern != nil {
                            Menu("Use for learning") {
                                ForEach(session.phraseNames, id: \.self) { phrase in
                                    Button(phrase) { session.learnCorrection(phrase) }
                                }
                                Divider()
                                Button("None of my saved phrases") { session.learnCorrection(nil) }
                            }
                            .accessibilityHint("Choose what you mouthed and save this example on this Mac.")
                        }
                        Button("Dismiss", action: session.dismissSuggestion)
                    }
                    .padding(10)
                    .background(PilotTheme.well, in: RoundedRectangle(cornerRadius: 10))
                }
                if !session.contributing && !session.isCalibrating {
                    TextEditor(text: $session.transcript)
                        .font(.title3)
                        .scrollContentBackground(.hidden)
                        .padding(10)
                        .frame(minHeight: 110)
                        .background(PilotTheme.well, in: RoundedRectangle(cornerRadius: 12))
                        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(PilotTheme.border) }
                        .accessibilityLabel("Editable transcript")
                    HStack {
                        Button("Copy", systemImage: "document.on.document") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(session.transcript, forType: .string)
                        }
                        Button(speaker.isSpeaking ? "Stop" : "Speak",
                               systemImage: speaker.isSpeaking ? "stop.fill" : "speaker.wave.2") {
                            if speaker.isSpeaking { speaker.stop() } else { speaker.speak(session.transcript) }
                        }
                        Spacer()
                        Button("Clear", action: { session.transcript = "" })
                    }
                    .disabled(session.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !speaker.isSpeaking)
                }
            }
            .padding(24)
        }
        .frame(minWidth: 620, minHeight: 430)
        .background(PilotTheme.canvas)
        .preferredColorScheme(.dark)
        .tint(PilotTheme.accent)
        .onAppear(perform: session.show)
        .onDisappear { session.close(); speaker.stop() }
        .onChange(of: recorder.selection) { _, _ in session.cameraChanged() }
        .onChange(of: session.mode) { _, _ in session.modeChanged() }
        .alert("Remove saved phrase?", isPresented: Binding(
            get: { phraseToRemove != nil }, set: { if !$0 { phraseToRemove = nil } }
        )) {
            Button("Remove", role: .destructive) {
                if let phraseToRemove { session.removePhrase(phraseToRemove) }
                phraseToRemove = nil
            }
            Button("Cancel", role: .cancel) { phraseToRemove = nil }
        } message: {
            if let phraseToRemove { Text(phraseToRemove) }
        }
    }

    private var phrasePractice: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let take = session.pendingPractice {
                Text("Save this practice take for “\(take.phrase)”?")
                HStack {
                    Button("Save practice take", action: session.savePractice).buttonStyle(.borderedProminent)
                    Button("Discard take", action: session.discardPractice)
                }
            } else {
                if session.phraseNames.count < 2 {
                    Text("Practice at least two phrases. SilentSync will compare new takes with your saved phrases.")
                        .foregroundStyle(PilotTheme.muted)
                } else {
                    Text("Mouth one of your saved phrases when you start a take.")
                        .foregroundStyle(PilotTheme.muted)
                }
                HStack {
                    TextField("Phrase to practice", text: $session.practiceText)
                    Button("Practice take", systemImage: "record.circle", action: session.startPractice)
                        .disabled(!session.profilesAvailable || !recorder.ready || !recorder.guideAvailable ||
                                  recorder.changing)
                }
                .disabled(session.capturing || session.processing)
            }
            if !session.phraseNames.isEmpty {
                DisclosureGroup("Manage saved phrases") {
                    ForEach(session.phraseNames, id: \.self) { phrase in
                        HStack {
                            Text(phrase)
                            Spacer()
                            Button("Remove") { phraseToRemove = phrase }
                                .disabled(session.capturing || session.processing || session.pendingPractice != nil)
                        }
                    }
                }
            }
        }
    }

    private var localLearning: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Learn from corrections on this Mac", isOn: Binding(
                get: { session.profile.learning }, set: session.setLearning
            ))
            if !session.profile.feedback.isEmpty {
                HStack {
                    Text("\(session.profile.feedback.count) local examples ready")
                        .foregroundStyle(PilotTheme.muted)
                    Spacer()
                    if session.profile.learning {
                        Button("Check accuracy", action: session.beginCheck)
                    }
                    Button("Clear examples", action: session.clearLearningExamples)
                }
            }
            if session.profile.previous != nil {
                Button("Undo last profile update", action: session.undoLearning)
            }
            if session.profile.learning {
                DisclosureGroup("Scheduled learning") {
                    TrainingScheduleControls(saved: session.profile.schedule, nextRun: session.profile.nextRun,
                                             validationCount: session.profile.validation.count,
                                             lastRun: session.profile.lastRun, save: session.setTrainingSchedule)
                }
            }
            Button(session.contribution.endpoint == nil ? "Manage contribution receipts" : "Contribute to SilentSync",
                   systemImage: "video.badge.plus", action: session.showContribution)
        }
        .disabled(!session.profilesAvailable || session.capturing || session.processing || session.pendingPractice != nil)
    }

    private var accuracyCheck: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Test your updated profile").font(.headline)
            Text("Use fresh takes, ideally in a later session. Record at least six known takes across two or more phrases and three takes outside your saved list.")
                .foregroundStyle(PilotTheme.muted)
            Picker("What you’ll mouth", selection: $session.checkLabel) {
                ForEach(session.phraseNames, id: \.self) { phrase in
                    Text(phrase).tag(Optional(phrase))
                }
                Text("A phrase outside my saved list").tag(String?.none)
            }
            HStack {
                Text("\(session.knownChecks) known · \(session.checks.count - session.knownChecks) outside the list")
                    .monospacedDigit().foregroundStyle(PilotTheme.muted)
                Spacer()
                Button("Cancel check", action: session.stopCheck)
                Button("Compare profiles", action: session.scoreChecks)
                    .buttonStyle(.borderedProminent)
                    .disabled(!session.canScoreChecks)
                if session.profile.schedule != nil {
                    Button("Use for scheduled check", action: session.scheduleChecks)
                        .disabled(!session.canScoreChecks)
                }
            }
        }
        .disabled(session.capturing || session.processing)
    }

    private func guidedCalibration(_ calibration: GuidedCalibration) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Guided Calibration").font(.title2.weight(.semibold))
                Spacer()
                Button("Cancel calibration", action: session.cancelCalibration)
            }
            ProgressView(value: Double(calibration.takes.count), total: Double(calibration.total)) {
                Text("\(calibration.takes.count) of \(calibration.total) takes kept")
                    .foregroundStyle(PilotTheme.muted)
            }
            if let prompt = calibration.prompt {
                Text("Silently mouth this phrase").foregroundStyle(PilotTheme.muted)
                Text(prompt.text).font(.title3.weight(.medium))
                if calibration.pending != nil {
                    HStack {
                        Button("Keep take", action: session.keepCalibrationTake).buttonStyle(.borderedProminent)
                        Button("Retry take", action: session.retryCalibrationTake)
                    }
                } else {
                    Button("Record calibration take", systemImage: "record.circle", action: session.recordCalibration)
                        .buttonStyle(.borderedProminent)
                        .disabled(!recorder.ready || !recorder.guideAvailable || recorder.changing)
                }
            } else {
                HStack {
                    Button("Save on this Mac") { session.saveCalibration(reviewSharing: false) }
                        .buttonStyle(.borderedProminent)
                    if session.contribution.endpoint != nil {
                        Button("Save and review sharing") { session.saveCalibration(reviewSharing: true) }
                    }
                }
            }
        }
        .disabled(session.capturing || session.processing)
    }

    private func calibrationCheck(_ check: PhraseCalibrationCheck) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Measure calibration").font(.headline)
                Spacer()
                Button("Cancel check", action: session.cancelCalibrationCheck)
                    .disabled(session.capturing || session.processing)
            }
            ProgressView(value: Double(check.completed), total: Double(check.prompts.count)) {
                Text("\(check.completed) of \(check.prompts.count) test takes")
            }
            if let prompt = check.current {
                Text("Silently mouth this phrase").foregroundStyle(PilotTheme.muted)
                Text(prompt.text).font(.title3.weight(.medium))
                Button("Record test take", systemImage: "record.circle", action: session.recordCalibrationCheckTake)
                    .buttonStyle(.borderedProminent)
                    .disabled(!recorder.ready || !recorder.guideAvailable || recorder.changing ||
                              session.capturing || session.processing)
            }
        }
    }

    private func calibrationResults(_ report: PhraseCalibrationReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Last calibration check").font(.headline)
            Text(report.date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(PilotTheme.muted)
            HStack(alignment: .top, spacing: 24) {
                calibrationScore("One take per phrase", report.baseline, report: report)
                calibrationScore("Three takes per phrase", report.calibrated, report: report)
            }
            if report.unusableKnown + report.unusableUnknown > 0 {
                Text("Camera couldn’t use \(report.unusableKnown) known and \(report.unusableUnknown) unknown takes. These attempts counted as no suggestion.")
                    .foregroundStyle(PilotTheme.muted)
            }
        }
    }

    private func calibrationScore(_ title: String, _ score: PhraseLearningResult.Score,
                                  report: PhraseCalibrationReport) -> some View {
        VStack(alignment: .leading) {
            Text(title).fontWeight(.medium)
            Text("Exact matches \(score.correct)/\(report.known)")
            Text("Word error \(score.wordErrorRate.formatted(.percent.precision(.fractionLength(1))))")
            Text("Unknown guesses \(score.unknownAccepted)/\(report.unknown)")
        }
        .monospacedDigit()
        .textSelection(.enabled)
    }
}

private struct TrainingScheduleControls: View {
    let saved: PhraseTrainingSchedule?
    let nextRun: Date?
    let validationCount: Int
    let lastRun: PhraseTrainingRun?
    let save: (PhraseTrainingSchedule?) -> Void
    @State private var enabled = false
    @State private var draft = PhraseTrainingSchedule()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Run training on a schedule", isOn: $enabled)
            if enabled {
                Picker("Repeat", selection: $draft.cadence) {
                    Text("Daily").tag(PhraseTrainingSchedule.Cadence.daily)
                    Text("Weekly").tag(PhraseTrainingSchedule.Cadence.weekly)
                }
                if draft.cadence == .weekly {
                    Picker("Day", selection: $draft.weekday) {
                        ForEach(Array(Calendar.current.weekdaySymbols.enumerated()), id: \.offset) { index, name in
                            Text(name).tag(index + 1)
                        }
                    }
                }
                DatePicker("Preferred local time", selection: time, displayedComponents: .hourAndMinute)
                Text("Runs when SilentSync is open and idle. A missed run waits until fresh check takes and confirmed corrections are ready.")
                    .font(.caption).foregroundStyle(PilotTheme.muted)
            }
            Button("Save schedule") { save(enabled ? draft : nil) }
                .disabled(saved == (enabled ? draft : nil))
            if let nextRun {
                Text(nextRun > .now ? "Next eligible run \(nextRun.formatted(date: .abbreviated, time: .shortened))"
                     : "Run due when check takes and corrections are ready.")
                    .font(.caption).foregroundStyle(PilotTheme.muted)
                Text("\(validationCount) fresh check takes queued")
                    .font(.caption).foregroundStyle(PilotTheme.muted)
            }
            if let lastRun {
                Text("Last \(lastRun.scheduled ? "scheduled" : "manual") check \(lastRun.date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption.weight(.semibold))
                Text(lastRun.summary).font(.caption).foregroundStyle(PilotTheme.muted)
            }
        }
        .onAppear(perform: updateDraft)
        .onChange(of: saved) { _, _ in updateDraft() }
    }

    private var time: Binding<Date> {
        Binding(get: {
            Calendar.current.date(bySettingHour: draft.hour, minute: draft.minute, second: 0, of: .now) ?? .now
        }, set: { time in
            let components = Calendar.current.dateComponents([.hour, .minute], from: time)
            draft.hour = components.hour ?? 19
            draft.minute = components.minute ?? 0
        })
    }

    private func updateDraft() {
        enabled = saved != nil
        draft = saved ?? PhraseTrainingSchedule()
    }
}
