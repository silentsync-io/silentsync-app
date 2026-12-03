import CryptoKit
import Foundation
import Security

struct PhraseProfileStore {
    static let maximumPersonalPhrases = 12
    static let maximumPhrases = maximumPersonalPhrases + PhraseLearning.calibrationPromptCount

    private struct StoredTemplate: Codable {
        let phrase: String?
        let frames: Int
        let features: Data

        init(_ template: PhraseTemplate) {
            self.init(PhraseExample(label: template.phrase, pattern: template.pattern))
        }

        init(_ example: PhraseExample) {
            phrase = example.label
            frames = example.pattern.frames
            features = example.pattern.features.withUnsafeBytes { Data($0) }
        }

        func example() throws -> PhraseExample {
            guard (12...250).contains(frames), phrase.map({ (1...200).contains($0.count) }) ?? true,
                  features.count == PhraseMatcher.featureCount * MemoryLayout<Float>.size else { throw Failure.profile }
            let values = features.withUnsafeBytes { bytes in
                stride(from: 0, to: bytes.count, by: MemoryLayout<Float>.size).map {
                    bytes.loadUnaligned(fromByteOffset: $0, as: Float.self)
                }
            }
            guard values.allSatisfy(\.isFinite) else { throw Failure.profile }
            return PhraseExample(label: phrase, pattern: PhrasePattern(frames: frames, features: values))
        }

        func decode() throws -> PhraseTemplate {
            guard let phrase else { throw Failure.profile }
            return PhraseTemplate(phrase: phrase, pattern: try example().pattern)
        }
    }

    struct State {
        var active = PhraseRecognition(templates: [], maximumDistance: nil)
        var previous: PhraseRecognition?
        var feedback: [PhraseExample] = []
        var learning = false
        var schedule: PhraseTrainingSchedule?
        var nextRun: Date?
        var validation: [PhraseExample] = []
        var lastRun: PhraseTrainingRun?
        var calibration: [PhraseTemplate] = []
    }

    private struct Profile: Codable {
        let version: Int
        let takes: [StoredTemplate]
        let maximumDistance: Float?
        let previous: [StoredTemplate]?
        let previousDistance: Float?
        let feedback: [StoredTemplate]?
        let learning: Bool?
        let schedule: PhraseTrainingSchedule?
        let nextRun: Date?
        let validation: [StoredTemplate]?
        let lastRun: PhraseTrainingRun?
        let calibration: [StoredTemplate]?
    }

    enum Failure: LocalizedError {
        case profile, keychain(OSStatus)
        var errorDescription: String? {
            switch self {
            case .profile: "The saved phrase profile could not be read."
            case .keychain(let status): "The local phrase key could not be accessed (\(status))."
            }
        }
    }

    private let directory: URL
    private let service: String
    private var file: URL { directory.appendingPathComponent("phrases-v1.sealed") }
    private var reportFile: URL { directory.appendingPathComponent("calibration-check.json") }

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SilentSync/Phrases", isDirectory: true),
         service: String = "ai.silentsync.local-phrases") {
        self.directory = directory
        self.service = service
    }

    func load() throws -> State {
        guard FileManager.default.fileExists(atPath: file.path) else { return State() }
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
        let decoded = try JSONDecoder().decode(Profile.self, from: AES.GCM.open(box, using: key(create: false)))
        let limit = Self.maximumPhrases * PhraseLearning.takesPerPhrase
        guard [1, 2].contains(decoded.version), decoded.takes.count <= limit,
              (decoded.previous?.count ?? 0) <= limit,
              (decoded.feedback?.count ?? 0) <= PhraseLearning.exampleLimit,
              (decoded.validation?.count ?? 0) <= PhraseLearning.exampleLimit,
              (decoded.calibration?.count ?? 0) <= PhraseLearning.calibrationPromptCount * PhraseLearning.calibrationTakesPerPhrase,
              decoded.maximumDistance?.isFinite != false, decoded.previousDistance?.isFinite != false else {
            throw Failure.profile
        }
        let active = PhraseRecognition(templates: try decoded.takes.map { try $0.decode() },
                                       maximumDistance: decoded.maximumDistance)
        let previous = try decoded.previous.map {
            PhraseRecognition(templates: try $0.map { try $0.decode() }, maximumDistance: decoded.previousDistance)
        }
        return State(active: active, previous: previous, feedback: try decoded.feedback?.map { try $0.example() } ?? [],
                     learning: decoded.learning ?? false, schedule: decoded.schedule, nextRun: decoded.nextRun,
                     validation: try decoded.validation?.map { try $0.example() } ?? [], lastRun: decoded.lastRun,
                     calibration: try decoded.calibration?.map { try $0.decode() } ?? [])
    }

    func save(_ state: State) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        var folder = directory
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try? folder.setResourceValues(attributes)
        let profile = Profile(version: 2, takes: state.active.templates.map(StoredTemplate.init),
                              maximumDistance: state.active.maximumDistance,
                              previous: state.previous?.templates.map(StoredTemplate.init),
                              previousDistance: state.previous?.maximumDistance,
                              feedback: state.feedback.map(StoredTemplate.init), learning: state.learning,
                              schedule: state.schedule, nextRun: state.nextRun,
                              validation: state.validation.map(StoredTemplate.init), lastRun: state.lastRun,
                              calibration: state.calibration.isEmpty ? nil : state.calibration.map(StoredTemplate.init))
        let encoded = try JSONEncoder().encode(profile)
        let box = try AES.GCM.seal(encoded, using: key(create: true))
        guard let ciphertext = box.combined else { throw Failure.profile }
        try ciphertext.write(to: file, options: .atomic)
    }

    func loadCalibrationReport() throws -> PhraseCalibrationReport? {
        guard FileManager.default.fileExists(atPath: reportFile.path) else { return nil }
        return try JSONDecoder().decode(PhraseCalibrationReport.self, from: Data(contentsOf: reportFile))
    }

    func saveCalibrationReport(_ report: PhraseCalibrationReport) throws {
        // A guided calibration has already created this private directory.
        try JSONEncoder().encode(report).write(to: reportFile, options: .atomic)
    }

    private func key(create: Bool) throws -> SymmetricKey {
        let lookup: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "profile-encryption",
            kSecAttrSynchronizable as String: false,
        ]
        var query = lookup
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data, data.count == 32 {
            return SymmetricKey(data: data)
        }
        guard status == errSecItemNotFound, create else { throw Failure.keychain(status) }
        let key = SymmetricKey(size: .bits256)
        var insertion = lookup
        insertion[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        let added = SecItemAdd(insertion as CFDictionary, nil)
        if added == errSecDuplicateItem { return try self.key(create: false) }
        guard added == errSecSuccess else { throw Failure.keychain(added) }
        return key
    }
}
