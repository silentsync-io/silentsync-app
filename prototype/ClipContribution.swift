import AppKit
import Darwin
import Security
import SwiftUI

struct ContributionPrompt: Codable, Identifiable, Hashable {
    let id: String
    let text: String
}

struct ContributionClip: Identifiable, Encodable {
    let id = UUID()
    let prompt: ContributionPrompt
    let frames: Int
    let luma: Data

    private enum CodingKeys: String, CodingKey { case promptID = "prompt_id", frames, luma }

    init(prompt: ContributionPrompt, capture: CapturedMouthFrames) {
        self.prompt = prompt
        self.frames = capture.pixels.count
        var pixels = Data(capacity: frames * 96 * 96)
        for frame in capture.pixels { pixels.append(contentsOf: frame) }
        self.luma = pixels
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(prompt.id, forKey: .promptID)
        try values.encode(frames, forKey: .frames)
        try values.encode(luma, forKey: .luma)
    }

    func image(at frame: Int) -> CGImage? {
        guard (0..<frames).contains(frame) else { return nil }
        let offset = frame * 96 * 96
        let bytes = luma.subdata(in: offset..<offset + 96 * 96)
        guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        return CGImage(width: 96, height: 96, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: 96,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

struct GuidedCalibration {
    static let promptCount = PhraseLearning.calibrationPromptCount
    static let takesPerPrompt = PhraseLearning.calibrationTakesPerPhrase

    struct Take {
        let template: PhraseTemplate
        let clip: ContributionClip
    }

    let prompts: [ContributionPrompt]
    private(set) var takes: [Take] = []
    var pending: Take?
    var total: Int { prompts.count * Self.takesPerPrompt }
    var prompt: ContributionPrompt? {
        let index = takes.count / Self.takesPerPrompt
        return prompts.indices.contains(index) ? prompts[index] : nil
    }

    mutating func keepTake() {
        guard let pending, let prompt, pending.clip.prompt == prompt else { return }
        takes.append(pending)
        self.pending = nil
    }

    func applying(to current: PhraseRecognition) -> PhraseRecognition {
        let templates = takes.reduce(current.templates) { templates, take in
            PhraseLearning.adding(take.template, to: templates)
        }
        return PhraseRecognition(templates: templates, maximumDistance: current.maximumDistance)
    }
}

struct ContributionReceipt: Identifiable, Codable {
    let id: UUID
    let token: UUID
    let endpoint: URL
    let date: Date
    let clips: Int
    var sent = false
}

private enum ContributionError: LocalizedError {
    case request, storage, invitation

    var errorDescription: String? {
        switch self {
        case .request: "Couldn’t confirm the request. You can retry or delete it using its receipt."
        case .storage: "Couldn’t access contribution receipts in the Mac Keychain."
        case .invitation: "This invitation code wasn’t accepted."
        }
    }
}

private struct ContributionReceiptStore {
    let service: String
    private var key: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: "local-receipts",
         kSecAttrSynchronizable as String: false]
    }

    func load() throws -> [ContributionReceipt] {
        var query = key
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var object: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &object)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = object as? Data else { throw ContributionError.storage }
        return try JSONDecoder().decode([ContributionReceipt].self, from: data)
    }

    func update(_ change: (inout [ContributionReceipt]) throws -> Void) throws -> [ContributionReceipt] {
        // Keep each Keychain read-modify-write together across app instances.
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SilentSync/ContributionReceipts", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let path = directory.appendingPathComponent("update.lock").path
        let descriptor = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw ContributionError.storage }
        defer { Darwin.close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw ContributionError.storage }

        var receipts = try load()
        try change(&receipts)
        try save(receipts)
        return receipts
    }

    private func save(_ receipts: [ContributionReceipt]) throws {
        if receipts.isEmpty {
            let status = SecItemDelete(key as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw ContributionError.storage }
            return
        }
        let data = try JSONEncoder().encode(receipts)
        let value = [kSecValueData as String: data]
        let status = SecItemUpdate(key as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            let added = SecItemAdd(key.merging(value) { _, latest in latest } as CFDictionary, nil)
            guard added == errSecSuccess else { throw ContributionError.storage }
        } else if status != errSecSuccess {
            throw ContributionError.storage
        }
    }
}

private final class ContributionNetwork: NSObject, URLSessionTaskDelegate {
    static let session: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 20
        settings.httpShouldSetCookies = false
        return URLSession(configuration: settings, delegate: ContributionNetwork(), delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func request(_ method: String, receipt: ContributionReceipt, body: Data? = nil,
                        invite: String? = nil) async throws {
        let url = receipt.endpoint.appendingPathComponent("v1/contributions")
            .appendingPathComponent(receipt.id.uuidString.lowercased())
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer " + receipt.token.uuidString.lowercased(), forHTTPHeaderField: "Authorization")
        if let invite { request.setValue(invite, forHTTPHeaderField: "X-SilentSync-Invite") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let (_, response) = try await session.data(for: request)
        if (response as? HTTPURLResponse)?.statusCode == 401 { throw ContributionError.invitation }
        guard let status = (response as? HTTPURLResponse)?.statusCode,
              (method == "PUT" ? [201, 204] : [204]).contains(status) else { throw ContributionError.request }
    }
}

@MainActor
final class ClipContribution: ObservableObject {
    private struct Batch: Encodable {
        let consentVersion = 1
        let clips: [ContributionClip]
        let contributorID: String?
        enum CodingKeys: String, CodingKey {
            case consentVersion = "consent_version", clips, contributorID = "contributor_id"
        }
    }

    static let limit = GuidedCalibration.promptCount * GuidedCalibration.takesPerPrompt
    @Published private(set) var clips: [ContributionClip] = []
    @Published private(set) var receipts: [ContributionReceipt] = []
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var reviewingCalibration = false
    private var pending: ContributionReceipt?
    private let store: ContributionReceiptStore
    private var receiptsAvailable = false
    let prompts: [ContributionPrompt]
    let endpoint: URL?
    var calibrationPrompts: [ContributionPrompt] { Array(prompts.prefix(GuidedCalibration.promptCount)) }

    convenience init() {
        let bundle = Bundle.main
        let availablePrompts: [ContributionPrompt]
        if let resource = bundle.url(forResource: "contribution-prompts", withExtension: "json"),
           let data = try? Data(contentsOf: resource),
           let prompts = try? JSONDecoder().decode([ContributionPrompt].self, from: data) {
            availablePrompts = prompts
        } else {
            availablePrompts = []
        }
        let endpoint: URL?
        if let resource = bundle.url(forResource: "contribution-endpoint", withExtension: "txt"),
           let string = try? String(contentsOf: resource, encoding: .utf8),
           let url = URLComponents(string: string.trimmingCharacters(in: .whitespacesAndNewlines)),
           let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
           url.query == nil, url.fragment == nil, ["", "/"].contains(url.path),
           url.scheme == "https" || (url.scheme == "http" && host == "127.0.0.1") {
            endpoint = url.url
        } else {
            endpoint = nil
        }
        self.init(prompts: availablePrompts, endpoint: endpoint, receiptService: "ai.silentsync.contribution-receipts")
    }

    init(prompts: [ContributionPrompt], endpoint: URL?, receiptService: String) {
        self.prompts = prompts
        self.endpoint = endpoint
        self.store = ContributionReceiptStore(service: receiptService)
    }

    func show() {
        guard !busy else { return }
        do {
            receipts = try store.load()
            receiptsAvailable = true
            message = nil
        } catch {
            receiptsAvailable = false
            message = ContributionError.storage.localizedDescription
        }
    }

    func add(_ capture: CapturedMouthFrames, for prompt: ContributionPrompt) {
        guard !busy, clips.count < Self.limit, prompts.contains(prompt) else { return }
        clips.append(ContributionClip(prompt: prompt, capture: capture))
        pending = nil
    }

    func remove(_ id: UUID) {
        guard !busy else { return }
        clips.removeAll { $0.id == id }
        pending = nil
    }

    func reviewCalibration(_ takes: [ContributionClip]) {
        guard !busy else { return }
        reviewingCalibration = true
        clips = Array(takes.prefix(Self.limit))
        pending = nil
    }

    func clearDraft() {
        clips = []
        pending = nil
        reviewingCalibration = false
    }

    var canSend: Bool { endpoint != nil && receiptsAvailable && !clips.isEmpty && !busy }
    var needsInvite: Bool { endpoint?.scheme == "https" }

    func send(invite: String = "") async {
        let code = invite.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend, let endpoint, !needsInvite || (!code.isEmpty && code.count <= 128) else { return }
        busy = true
        message = nil
        defer { busy = false }
        let firstAttempt = pending == nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        do {
            let body = try encoder.encode(Batch(clips: clips, contributorID: needsInvite ? contributorID() : nil))
            var receipt = pending ?? ContributionReceipt(id: UUID(), token: UUID(), endpoint: endpoint,
                                                         date: Date(), clips: clips.count)
            receipts = try store.update { saved in
                if firstAttempt {
                    saved.append(receipt)
                } else if !saved.contains(where: { $0.id == receipt.id }) {
                    throw ContributionError.request
                }
            }
            pending = receipt
            try await ContributionNetwork.request("PUT", receipt: receipt, body: body, invite: needsInvite ? code : nil)
            receipt.sent = true
            receipts = try store.update { saved in
                if let index = saved.firstIndex(where: { $0.id == receipt.id }) { saved[index] = receipt }
            }
            clearDraft()
            message = receipts.contains(where: { $0.id == receipt.id })
                ? "Sent \(receipt.clips) \(receipt.clips == 1 ? "clip" : "clips")."
                : "Contribution removed."
        } catch ContributionError.invitation {
            if firstAttempt, let pending {
                if let updated = try? store.update({ $0.removeAll { $0.id == pending.id } }) {
                    receipts = updated
                    self.pending = nil
                }
            }
            message = ContributionError.invitation.localizedDescription
        } catch {
            message = error.localizedDescription
        }
    }

    private func contributorID() -> String {
        let key = "contribution-group-id"
        if let stored = UserDefaults.standard.string(forKey: key), UUID(uuidString: stored) != nil { return stored }
        let id = UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: key)
        return id
    }

    func delete(_ receipt: ContributionReceipt) async {
        guard !busy, receiptsAvailable, receipts.contains(where: { $0.id == receipt.id }) else { return }
        busy = true
        message = nil
        defer { busy = false }
        do {
            try await ContributionNetwork.request("DELETE", receipt: receipt)
            receipts = try store.update { $0.removeAll { $0.id == receipt.id } }
            if receipt.id == pending?.id { pending = nil }
            message = "Contribution deleted."
        } catch {
            message = error.localizedDescription
        }
    }
}

struct ContributionPanel: View {
    @ObservedObject var contribution: ClipContribution
    let cameraReady: Bool
    let capturing: Bool
    let record: (ContributionPrompt) -> Void
    let close: () -> Void
    @State private var prompt: ContributionPrompt?
    @State private var preview: UUID?
    @State private var frame = 0.0
    @State private var playFrom: Date?
    @State private var consent = false
    @State private var invite = ""
    @State private var receiptToDelete: ContributionReceipt?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(contribution.endpoint == nil ? "Contribution receipts" : "Contribute to SilentSync")
                    .font(.title2.weight(.semibold))
                Spacer()
                Button("Done", action: close).disabled(capturing || contribution.busy)
            }
            if contribution.endpoint != nil {
                Text(contribution.reviewingCalibration
                     ? "Your calibration is saved on this Mac. Choose which grayscale mouth clips to share."
                     : "Record optional practice prompts for model improvement. Review the grayscale mouth crops before sharing.")
                    .foregroundStyle(PilotTheme.muted)
                if !contribution.reviewingCalibration { captureControls }
                reviewList
                if let clip = contribution.clips.first(where: { $0.id == preview }) {
                    clipPreview(clip)
                }
                if !contribution.clips.isEmpty { submission }
            } else if contribution.receipts.isEmpty && contribution.message == nil {
                Text("There are no contribution receipts on this Mac.").foregroundStyle(PilotTheme.muted)
            }
            if contribution.busy { ProgressView().controlSize(.small) }
            if let message = contribution.message { Text(message) }
            if !contribution.receipts.isEmpty { receiptList }
        }
        .onAppear { prompt = contribution.prompts.first }
        .onChange(of: contribution.clips.map(\.id)) { _, _ in consent = false }
        .confirmationDialog("Delete this contribution?", isPresented: Binding(
            get: { receiptToDelete != nil }, set: { if !$0 { receiptToDelete = nil } }
        ), presenting: receiptToDelete) { receipt in
            Button("Delete contribution", role: .destructive) { Task { await contribution.delete(receipt) } }
        } message: { _ in
            Text("This removes the batch from the intake and excludes it from future training. Released models may already include prior training.")
        }
    }

    private var captureControls: some View {
        HStack {
            Picker("Prompt", selection: $prompt) {
                ForEach(contribution.prompts) { item in Text(item.text).tag(Optional(item)) }
            }
            Button("Record clip", systemImage: "record.circle") {
                if let prompt { record(prompt) }
            }
            .disabled(!cameraReady || contribution.clips.count >= ClipContribution.limit || prompt == nil)
        }
        .disabled(capturing || contribution.busy)
    }

    private var reviewList: some View {
        ForEach(contribution.clips) { clip in
            HStack {
                Text(clip.prompt.text)
                Spacer()
                Button("Preview", systemImage: "play.rectangle") {
                    preview = clip.id
                    frame = 0
                    playFrom = Date()
                }
                Button("Delete clip", role: .destructive) { contribution.remove(clip.id) }
            }
        }
        .disabled(capturing || contribution.busy)
    }

    @ViewBuilder private var submission: some View {
        if let endpoint = contribution.endpoint {
            if endpoint.host == "127.0.0.1" {
                Label("Test intake on this Mac", systemImage: "internaldrive")
            }
            if contribution.needsInvite {
                SecureField("Pilot invitation code", text: $invite)
                    .textContentType(.password)
            }
            Toggle("I agree to send these clips for model training and evaluation, including models released publicly for reuse.",
                   isOn: $consent)
            Text(contribution.needsInvite
                 ? "The batch contains mouth crops, prompt IDs and a random contributor code for grouping your sessions. You can delete a batch using its receipt. Clips are scheduled to expire after 30 days."
                 : "The batch contains mouth crops and prompt IDs. You can delete a sent batch using its receipt.")
                .font(.caption).foregroundStyle(PilotTheme.muted)
            Button("Send selected clips") { Task { await contribution.send(invite: invite) } }
                .buttonStyle(.borderedProminent)
                .disabled(!consent || !contribution.canSend || capturing ||
                          (contribution.needsInvite && invite.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
        }
    }

    private var receiptList: some View {
        DisclosureGroup("Contribution receipts") {
            ForEach(contribution.receipts) { receipt in
                HStack {
                    VStack(alignment: .leading) {
                        Text(receipt.date, style: .date)
                        Text("\(receipt.clips) \(receipt.clips == 1 ? "clip" : "clips") · " +
                             (receipt.sent ? "Sent" : "Unconfirmed"))
                            .font(.caption).foregroundStyle(PilotTheme.muted)
                    }
                    Spacer()
                    Button("Delete contribution", role: .destructive) { receiptToDelete = receipt }
                        .disabled(contribution.busy || capturing)
                }
            }
        }
    }

    private func clipPreview(_ clip: ContributionClip) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            TimelineView(.animation(minimumInterval: 1 / 25.0, paused: playFrom == nil)) { context in
                let index = playFrom.map { Int(max(0, context.date.timeIntervalSince($0)) * 25) % clip.frames }
                    ?? Int(frame)
                if let image = clip.image(at: index) {
                    Image(decorative: image, scale: 1)
                        .interpolation(.none)
                        .resizable().scaledToFit()
                        .frame(width: 144, height: 144)
                        .accessibilityLabel("Grayscale mouth clip preview")
                }
            }
            HStack {
                Button(playFrom == nil ? "Play" : "Pause") {
                    if let start = playFrom {
                        frame = Double(Int(max(0, Date().timeIntervalSince(start)) * 25) % clip.frames)
                        playFrom = nil
                    } else {
                        playFrom = Date().addingTimeInterval(-frame / 25)
                    }
                }
                Slider(value: $frame, in: 0...Double(clip.frames - 1), step: 1) { Text("Preview frame") }
                    .disabled(playFrom != nil)
                Button("Close preview") { preview = nil; playFrom = nil }
            }
        }
    }
}
