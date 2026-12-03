import AppKit
import AVFoundation
import SwiftUI

#if !SAVED_PHRASES_BETA
struct Prompts: Codable {
    var version: Int
    var enrollment: [String]
    var holdout: [String]
}

struct PilotProgress: Codable {
    var stage: String
    var message: String
    var current: Int
    var total: Int
}

struct Assessment: Decodable {
    struct Score: Decodable {
        var wer: Double
        var errors: Int
        var words: Int
        var rows: [Row]
    }

    struct Row: Decodable {
        var reference: String
        var hypothesis: String
    }

    var baseline: Score
    var personalized: Score
    var improvementPoints: Double
    var trainingSeconds: Double
    var trainingDevice: String
    var activeProfile: String
}

private func resource(_ name: String, _ ext: String) -> URL {
    Bundle.main.url(forResource: name, withExtension: ext)!
}

private func decode<T: Decodable>(_ type: T.Type, at url: URL) throws -> T {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(type, from: Data(contentsOf: url))
}

private func privateDirectory(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [
        .posixPermissions: 0o700,
    ])
    var folder = url
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? folder.setResourceValues(values)
}
#endif

final class PilotRecorder: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate {
    private let discovery = AVCaptureDevice.DiscoverySession(
        deviceTypes: [.builtInWideAngleCamera, .continuityCamera, .external],
        mediaType: .video, position: .unspecified
    )
    let session = AVCaptureSession()
    // Keep the layer attached for the session's lifetime. Releasing the layer on
    // the main thread while Continuity Camera stops can block both queues.
    let previewLayer = AVCaptureVideoPreviewLayer()
    private let output = AVCaptureMovieFileOutput()
    private let recordsMovies: Bool
    private let previewFrames = AVCaptureVideoDataOutput()
    let guide = CameraGuide()
    private let queue = DispatchQueue(label: "ai.silentsync.pilot.capture")
    private var input: AVCaptureDeviceInput?
    private var deviceObservation: NSKeyValueObservation?
    private var wantsCamera = false
    @Published private(set) var cameras: [AVCaptureDevice] = []
    @Published private(set) var selection = ""
    @Published private(set) var cameraKind = ""
    @Published private(set) var guideEnabled = true
    @Published private(set) var guideAvailable = false
    @Published private(set) var guideFrame: GuideFrame?
    @Published private(set) var ready = false
    @Published private(set) var recording = false
    @Published private(set) var changing = false
    @Published private(set) var awaitingPermission = false
    @Published private(set) var error: String?
    var onFinish: ((URL) -> Void)?

    init(recordsMovies: Bool = true) {
        self.recordsMovies = recordsMovies
        super.init()
        previewLayer.session = session
        previewLayer.videoGravity = .resizeAspectFill
        previewFrames.alwaysDiscardsLateVideoFrames = true
        previewFrames.setSampleBufferDelegate(guide, queue: guide.queue)
        guide.onFrame = { [weak self] frame in
            guard let self, self.ready, self.guideEnabled, !self.changing else { return }
            self.guideFrame = frame
        }
        refreshCameras()
        deviceObservation = discovery.observe(\.devices, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.refreshCameras() }
        }
    }

    func refreshCameras() {
        cameras = discovery.devices.sorted {
            if $0.deviceType == .builtInWideAngleCamera { return $1.deviceType != .builtInWideAngleCamera }
            if $1.deviceType == .builtInWideAngleCamera { return false }
            return $0.localizedName.localizedStandardCompare($1.localizedName) == .orderedAscending
        }
        if cameras.contains(where: { $0.uniqueID == selection }) { return }
        let preferred = UserDefaults.standard.string(forKey: "preferredPilotCamera")
        selection = cameras.first(where: { $0.uniqueID == preferred })?.uniqueID ?? cameras.first?.uniqueID ?? ""
        if ready, !recording {
            if selection.isEmpty {
                disable()
            } else {
                startSession()
            }
        }
    }

    func selectCamera(_ id: String) {
        guard id != selection, !recording, !changing else { return }
        selection = id
        UserDefaults.standard.set(id, forKey: "preferredPilotCamera")
        if wantsCamera, AVCaptureDevice.authorizationStatus(for: .video) == .authorized { startSession() }
    }

    func setGuideEnabled(_ enabled: Bool) {
        guideEnabled = enabled
        guideFrame = nil
        guide.setEnabled(enabled && ready && guideAvailable)
    }

    func enable() {
        guard !awaitingPermission else { return }
        wantsCamera = true
        error = nil
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            startSession()
        case .notDetermined:
            awaitingPermission = true
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    self.awaitingPermission = false
                    guard self.wantsCamera else { return }
                    if granted {
                        self.startSession()
                    } else {
                        self.error = "Enable SilentSync in System Settings → Privacy & Security → Camera."
                    }
                }
            }
        default:
            error = "Enable SilentSync in System Settings → Privacy & Security → Camera, then try again."
        }
    }

    private func startSession() {
        guard wantsCamera, !changing, !recording else { return }
        guard let camera = cameras.first(where: { $0.uniqueID == selection }) else {
            error = "No camera is available. Open the MacBook lid or make your iPhone available for Continuity Camera."
            return
        }
        error = nil
        guideFrame = nil
        guide.setEnabled(false)
        changing = true
        queue.async {
            do {
                try self.configure(camera)
                if !self.session.isRunning { self.session.startRunning() }
                let running = self.session.isRunning
                let guideAvailable = self.session.outputs.contains(self.previewFrames)
                DispatchQueue.main.async {
                    self.changing = false
                    guard self.wantsCamera else { return }
                    self.ready = running
                    self.guideAvailable = guideAvailable
                    self.guide.setEnabled(running && guideAvailable && self.guideEnabled)
                    self.cameraKind = camera.deviceType == .continuityCamera ? "Continuity Camera"
                        : camera.deviceType == .builtInWideAngleCamera ? "Built-in camera" : "External camera"
                    if !running { self.error = "The selected camera could not start. Close other apps using it and try again." }
                }
            } catch {
                DispatchQueue.main.async {
                    self.changing = false
                    self.error = error.localizedDescription
                }
            }
        }
    }

    private func configure(_ camera: AVCaptureDevice) throws {
        if input?.device.uniqueID == camera.uniqueID { return }
        let replacement = try AVCaptureDeviceInput(device: camera)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        if let input { session.removeInput(input) }
        guard session.canAddInput(replacement) else {
            if let input, session.canAddInput(input) { session.addInput(input) }
            throw CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: "The selected camera could not be configured."])
        }
        session.addInput(replacement)
        if recordsMovies, !session.outputs.contains(output) {
            guard session.canAddOutput(output) else {
                session.removeInput(replacement)
                throw CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: "Video-only recording is unavailable."])
            }
            session.addOutput(output)
        }
        if !session.outputs.contains(previewFrames), session.canAddOutput(previewFrames) {
            session.addOutput(previewFrames)
        }
        input = replacement
        output.maxRecordedDuration = CMTime(seconds: 10, preferredTimescale: 600)
    }

    func record(_ file: URL) {
        guard ready, !recording, !changing else { return }
        error = nil
        changing = true
        queue.async {
            self.output.startRecording(to: file, recordingDelegate: self)
        }
    }

    func finish() {
        guard recording, !changing else { return }
        changing = true
        queue.async {
            self.output.stopRecording()
        }
    }

    func disable() {
        guard !recording else { return }
        wantsCamera = false
        ready = false
        guide.setEnabled(false)
        guideFrame = nil
        queue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        DispatchQueue.main.async {
            self.changing = false
            self.recording = true
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo fileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        DispatchQueue.main.async {
            self.recording = false
            self.changing = false
            if let error = error as NSError?,
               error.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool != true {
                self.error = error.localizedDescription
                return
            }
            Task { @MainActor in
                let asset = AVURLAsset(url: fileURL)
                guard let duration = try? await asset.load(.duration), duration.seconds >= 0.65 else {
                    self.error = "That clip was too short. Start another take and mouth the whole phrase."
                    return
                }
                self.onFinish?(fileURL)
            }
        }
    }
}

struct CameraPreview: NSViewRepresentable {
    let camera: AVCaptureVideoPreviewLayer

    final class Preview: NSView {
        let camera: AVCaptureVideoPreviewLayer

        init(camera: AVCaptureVideoPreviewLayer) {
            self.camera = camera
            super.init(frame: .zero)
            wantsLayer = true
        }

        required init?(coder: NSCoder) { nil }

        override func makeBackingLayer() -> CALayer { camera }
    }

    func makeNSView(context: Context) -> Preview {
        Preview(camera: camera)
    }

    func updateNSView(_ view: Preview, context: Context) {}
}

#if !SAVED_PHRASES_BETA
@MainActor
final class Pilot: ObservableObject {
    @Published var directory: URL?
    @Published var prompts: Prompts?
    @Published var take: URL?
    @Published var completed = 0
    @Published var phasePause = false
    @Published var progress: PilotProgress?
    @Published var result: Assessment?
    @Published var error: String?
    @Published var running = false
    @Published var previewing = false

    let recorder = PilotRecorder()
    private let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/SilentSync/Pilot", isDirectory: true)
    private var process: Process?
    private var timer: Timer?

    init() {
        recorder.onFinish = { [weak self] url in self?.take = url }
        restore()
    }

    private var names: [String] {
        guard let prompts else { return [] }
        return prompts.enrollment.indices.map { String(format: "enrollment-%02d", $0 + 1) }
            + prompts.holdout.indices.map { String(format: "holdout-%02d", $0 + 1) }
    }

    var total: Int { names.count }
    var capturedAll: Bool { total > 0 && completed == total }
    var inHoldout: Bool { completed >= (prompts?.enrollment.count ?? .max) }
    var prompt: String {
        guard let prompts, completed < total else { return "" }
        return (prompts.enrollment + prompts.holdout)[completed]
    }

    private func restore() {
        do {
            try privateDirectory(root)
            let current = root.appendingPathComponent("current")
            guard FileManager.default.fileExists(atPath: current.path) else { return }
            let id = try String(contentsOf: current, encoding: .utf8)
            guard let uuid = UUID(uuidString: id) else { return }
            try loadSession(root.appendingPathComponent(uuid.uuidString, isDirectory: true))
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func loadSession(_ url: URL) throws {
        let files = FileManager.default
        prompts = try decode(Prompts.self, at: url.appendingPathComponent("prompts.json"))
        directory = url
        completed = names.prefix { files.fileExists(atPath: url.appendingPathComponent($0 + ".mov").path) }.count
        phasePause = completed == prompts?.enrollment.count
        progress = nil
        result = try? decode(Assessment.self, at: url.appendingPathComponent("result.json"))
        take = nil
    }

    func begin() {
        do {
            let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try privateDirectory(folder)
            let prompts = folder.appendingPathComponent("prompts.json")
            try Data(contentsOf: resource("prompts", "json")).write(to: prompts, options: .atomic)
            try folder.lastPathComponent.write(to: root.appendingPathComponent("current"), atomically: true, encoding: .utf8)
            try loadSession(folder)
            error = nil
            recorder.enable()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func continueAssessment() {
        phasePause = false
        recorder.enable()
    }

    func checkCamera() {
        previewing = true
        recorder.enable()
    }

    func closeCameraCheck() {
        recorder.disable()
        previewing = false
    }

    func record() {
        guard let directory, !capturedAll, take == nil else { return }
        error = nil
        let entry = directory.appendingPathComponent("take-" + UUID().uuidString + ".mov")
        recorder.record(entry)
    }

    func accept() {
        guard let take, let directory, completed < total else { return }
        do {
            let name = names[completed]
            try FileManager.default.moveItem(at: take, to: directory.appendingPathComponent(name + ".mov"))
            if !recorder.cameraKind.isEmpty {
                try? recorder.cameraKind.write(to: directory.appendingPathComponent(name + ".camera"),
                                               atomically: true, encoding: .utf8)
            }
            self.take = nil
            completed += 1
            if completed == prompts?.enrollment.count { phasePause = true }
            if phasePause || capturedAll { recorder.disable() }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func retake() {
        guard let take else { return }
        do {
            try FileManager.default.removeItem(at: take)
            self.take = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func evaluate() {
        guard let directory, capturedAll, !running else { return }
        recorder.disable()
        error = nil
        let status = directory.appendingPathComponent("status.json")
        progress = PilotProgress(stage: "starting", message: "Starting the local model", current: 0, total: 0)
        do {
            let runtimePath = try String(contentsOf: resource("runtime", "txt"), encoding: .utf8)
            let runtime = URL(fileURLWithPath: runtimePath, isDirectory: true)
            let executable = runtime.appendingPathComponent("runtime/venv/bin/python")
            guard FileManager.default.isExecutableFile(atPath: executable.path) else {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "The model runtime is missing. Connect the drive where it was installed."])
            }
            let logURL = directory.appendingPathComponent("worker.log")
            let log = try FileHandle(forWritingTo: logFile(logURL))
            log.truncateFile(atOffset: 0)
            let worker = Process()
            worker.executableURL = executable
            worker.arguments = ["-u", resource("pilot", "py").path, "--runtime", runtime.path, "evaluate", directory.path]
            worker.currentDirectoryURL = directory
            worker.environment = [
                "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                "PATH": "/usr/bin:/bin",
                "PYTHONDONTWRITEBYTECODE": "1",
                "PYTORCH_ENABLE_MPS_FALLBACK": "1",
            ]
            worker.standardOutput = log
            worker.standardError = log
            worker.terminationHandler = { [weak self] worker in
                try? log.close()
                Task { @MainActor in self?.finished(status: worker.terminationStatus, directory: directory) }
            }
            try worker.run()
            process = worker
            running = true
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    if let state = try? decode(PilotProgress.self, at: status) {
                        self?.progress = state
                    }
                }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func logFile(_ url: URL) throws -> URL {
        if !FileManager.default.fileExists(atPath: url.path) {
            try Data().write(to: url, options: .atomic)
        }
        return url
    }

    private func finished(status: Int32, directory: URL) {
        timer?.invalidate()
        timer = nil
        process = nil
        running = false
        do {
            let state = try? decode(PilotProgress.self, at: directory.appendingPathComponent("status.json"))
            guard status == 0 else {
                error = status == SIGTERM ? "Assessment stopped. Your takes are available to retry."
                    : (state?.stage == "failed" ? state?.message : "The model stopped unexpectedly. See the local worker log.")
                return
            }
            result = try decode(Assessment.self, at: directory.appendingPathComponent("result.json"))
        } catch {
            self.error = error.localizedDescription
        }
    }

    func cancelAssessment() { process?.terminate() }
}

struct PilotView: View {
    @StateObject private var pilot = Pilot()
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                PilotHeader()
                HStack {
                    DictationEntry(recorder: pilot.recorder)
                    Button("Type to Speak", systemImage: "speaker.wave.2") { openWindow(id: "speech") }
                }
                if pilot.previewing {
                    CameraCheckView(pilot: pilot, recorder: pilot.recorder)
                } else if let result = pilot.result {
                    ResultsView(result: result)
                    HStack {
                        Button("Check camera", action: pilot.checkCamera)
                        Button("Start another pilot", action: pilot.begin)
                    }
                } else if pilot.directory == nil {
                    PilotCard {
                        VStack(alignment: .leading, spacing: 16) {
                            Text("Teach SilentSync how you mouth words")
                                .font(.title2.weight(.semibold))
                            Text("Mouth 12 practice phrases and 8 test phrases. SilentSync trains on the practice clips and compares the two models on the test clips.")
                            StudioLabel(title: "Video only · Research clips stay on this Mac", icon: "mic.slash")
                            HStack {
                                Button("Begin calibration", action: pilot.begin)
                                    .buttonStyle(.borderedProminent)
                                Button("Check camera", action: pilot.checkCamera)
                            }
                            .controlSize(.large)
                        }
                    }
                } else if pilot.running {
                    TrainingPipeline(progress: pilot.progress)
                    Button("Stop assessment", action: pilot.cancelAssessment)
                } else if pilot.capturedAll {
                    PilotCard {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("Ready to measure").font(.title2.weight(.semibold))
                            Text("The camera is off. SilentSync will train on your practice clips and score both models on the same eight test clips.")
                            Button("Train and measure", action: pilot.evaluate)
                                .buttonStyle(.borderedProminent)
                                .controlSize(.large)
                        }
                    }
                } else if pilot.phasePause {
                    PilotCard {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("Practice complete").font(.title2.weight(.semibold))
                            Text("The next eight phrases are used only for testing. Continue now for a first check, or reopen the app later to test in a different session.")
                            Button("Continue to test phrases", action: pilot.continueAssessment)
                                .buttonStyle(.borderedProminent)
                                .controlSize(.large)
                        }
                    }
                } else {
                    CaptureView(pilot: pilot, recorder: pilot.recorder)
                }
                if let error = pilot.error {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                }
            }
            .padding(26)
            .frame(maxWidth: 920, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(PilotTheme.canvas)
        .preferredColorScheme(.dark)
        .tint(PilotTheme.accent)
        .frame(minWidth: 660, minHeight: 570)
    }
}

struct CaptureView: View {
    @ObservedObject var pilot: Pilot
    @ObservedObject var recorder: PilotRecorder

    var body: some View {
        let count = pilot.prompts?.enrollment.count ?? 0
        let step = pilot.inHoldout ? pilot.completed - count + 1 : pilot.completed + 1
        let total = pilot.inHoldout ? pilot.total - count : count
        VStack(alignment: .leading, spacing: 12) {
            PilotCard {
                VStack(alignment: .leading, spacing: 8) {
                    StudioLabel(title: "\(pilot.inHoldout ? "Test" : "Practice") \(step) of \(total)",
                                icon: pilot.inHoldout ? "checkmark.seal" : "person.crop.circle")
                    Text(pilot.prompt).font(.system(.title, design: .rounded).weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    ProgressView(value: Double(step - 1), total: Double(total))
                        .accessibilityLabel("\(step - 1) of \(total) saved")
                }
            }
            CameraControls(recorder: recorder, reviewingTake: pilot.take != nil)
            if recorder.ready {
                CameraStudio(recorder: recorder)
            }
            if pilot.take != nil {
                HStack {
                    Button("Use take", action: pilot.accept).keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                    Button("Retake", action: pilot.retake)
                    Text("Use the take if you mouthed the exact phrase.")
                        .foregroundStyle(PilotTheme.muted)
                }
            } else if recorder.recording {
                Button("Finish clip", action: recorder.finish)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(recorder.changing)
            } else if recorder.ready {
                HStack {
                    Button("Record clip", action: pilot.record)
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(recorder.changing)
                    Text("Wait for Recording, then silently mouth the phrase once.")
                        .foregroundStyle(PilotTheme.muted)
                }
            } else {
                Button("Enable camera", action: recorder.enable).disabled(recorder.changing)
                Text("Select the built-in camera or your iPhone, then enable the live preview.")
                    .foregroundStyle(.secondary)
            }
            if let error = recorder.error { Text(error).foregroundStyle(.red) }
        }
        .controlSize(.large)
    }
}

struct ResultsView: View {
    let result: Assessment

    var body: some View {
        PilotCard {
            VStack(alignment: .leading, spacing: 15) {
                Text("Your word error rate").font(.title2.weight(.semibold))
                HStack(spacing: 14) {
                    metric("Original", result.baseline, color: PilotTheme.muted)
                    metric("Personalized", result.personalized, color: PilotTheme.accent)
                }
                Text(changeDescription)
                    .font(.headline)
                    .foregroundStyle(result.improvementPoints < 0 ? .orange : PilotTheme.accent)
                Text(result.activeProfile == "personalized"
                     ? "The personalized weights are saved on this Mac."
                     : "This run kept the original model.")
                Text(String(format: "Training took %.0f seconds on the %@.", result.trainingSeconds,
                            result.trainingDevice == "mps" ? "Mac GPU" : "CPU"))
                    .foregroundStyle(PilotTheme.muted)
                DisclosureGroup("Compare the eight transcripts") {
                    ForEach(result.baseline.rows.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(result.baseline.rows[index].reference).font(.headline)
                            Text("Original  \(shown(result.baseline.rows[index].hypothesis))")
                            Text("Personalized  \(shown(result.personalized.rows[index].hypothesis))")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 6)
                    }
                }
            }
            .textSelection(.enabled)
        }
    }

    private func shown(_ text: String) -> String { text.isEmpty ? "No words returned" : text }

    private var changeDescription: String {
        let change = result.improvementPoints
        guard change != 0 else { return "Word error rate was unchanged" }
        return String(format: "%.1f percentage points %@ after calibration",
                      abs(change), change > 0 ? "lower" : "higher")
    }

    private func metric(_ title: String, _ score: Assessment.Score, color: Color) -> some View {
        let scale = max(1, result.baseline.wer, result.personalized.wer)
        return VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Text(score.wer, format: .percent.precision(.fractionLength(1))).font(.largeTitle.monospacedDigit())
            GeometryReader { geometry in
                Capsule().fill(color)
                    .frame(width: geometry.size.width * score.wer / scale)
            }
            .frame(height: 4)
            .background(PilotTheme.border, in: Capsule())
            .accessibilityHidden(true)
            Text("\(score.errors) edits / \(score.words) words").foregroundStyle(PilotTheme.muted)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PilotTheme.well, in: RoundedRectangle(cornerRadius: 12))
    }
}

@main
struct SilentSyncPilotApp: App {
    @Environment(\.openWindow) private var openWindow
    private let isSavedPhrasesBuild = Bundle.main.url(forResource: "SilentPool", withExtension: "mlmodelc") != nil

    var body: some Scene {
        Window(isSavedPhrasesBuild ? "SilentSync" : "SilentSync Pilot", id: "home") {
            if isSavedPhrasesBuild { DictationPanel() } else { PilotView() }
        }
            .defaultSize(width: 740, height: 690)
            .defaultLaunchBehavior(.presented)
            .commands {
                CommandMenu("SilentSync") {
                    if isSavedPhrasesBuild {
                        Button("Saved Phrases") { openWindow(id: "home") }
                        Button("Calibration Research") { openWindow(id: "pilot") }
                    }
                    Button("Type to Speak") { openWindow(id: "speech") }
                }
            }
        Window("Type to Speak", id: "speech") { SpeechPanel() }
            .defaultSize(width: 560, height: 360)
            .defaultLaunchBehavior(.suppressed)
        Window("Silent Dictation", id: "dictation") { DictationPanel() }
            .defaultSize(width: 700, height: 680)
            .defaultLaunchBehavior(.suppressed)
        Window("Calibration Research", id: "pilot") { PilotView() }
            .defaultSize(width: 760, height: 710)
            .defaultLaunchBehavior(.suppressed)
    }
}
#else
@main
struct SilentSyncApp: App {
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("SilentSync", id: "home") { DictationPanel() }
            .defaultSize(width: 740, height: 690)
            .defaultLaunchBehavior(.presented)
            .commands {
                CommandMenu("SilentSync") {
                    Button("Saved Phrases") { openWindow(id: "home") }
                    Button("Type to Speak") { openWindow(id: "speech") }
                }
            }
        Window("Type to Speak", id: "speech") { SpeechPanel() }
            .defaultSize(width: 560, height: 360)
            .defaultLaunchBehavior(.suppressed)
    }
}
#endif
