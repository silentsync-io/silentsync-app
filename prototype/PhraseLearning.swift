import Foundation

struct PhraseExample: Codable, Sendable {
    let label: String?
    let pattern: PhrasePattern
}

struct PhraseRecognition: Sendable {
    static let sparseDistanceLimit: Float = 1.075
    let templates: [PhraseTemplate]
    var maximumDistance: Float?

    func recognize(_ pattern: PhrasePattern) -> String? {
        suggestion(for: PhraseMatcher.nearest(pattern, in: templates))
    }

    func suggestion(for match: PhraseMatch?) -> String? {
        guard let match else { return nil }
        // Additional templates give an unrelated take more chances to match by accident.
        let samples = templates.lazy.filter { $0.phrase == match.text }
            .prefix(PhraseLearning.calibrationTakesPerPhrase).count
        let hasThreeTakes = samples == PhraseLearning.calibrationTakesPerPhrase
        let distanceLimit = hasThreeTakes ? 0.90 : Self.sparseDistanceLimit
        let minimumMargin: Float = hasThreeTakes ? 0.025 : 0.005
        guard match.distance <= min(maximumDistance ?? .infinity, distanceLimit),
              match.relativeMargin >= minimumMargin else { return nil }
        return match.text
    }
}

struct PhraseLearningResult: Sendable {
    struct Score: Codable, Sendable {
        var correct = 0
        var knownAccepted = 0
        var unknownAccepted = 0
        var wordEdits = 0
        var referenceWords = 0

        var wordErrorRate: Double { Double(wordEdits) / Double(max(1, referenceWords)) }
    }

    let candidate: PhraseRecognition
    let before: Score
    let after: Score

    var improves: Bool {
        after.correct >= before.correct && after.knownAccepted >= before.knownAccepted &&
            after.unknownAccepted <= before.unknownAccepted &&
            (after.correct > before.correct || after.unknownAccepted < before.unknownAccepted)
    }
}

struct PhraseTrainingSchedule: Codable, Equatable {
    enum Cadence: String, Codable, CaseIterable { case daily, weekly }
    var cadence = Cadence.daily
    var hour = 19
    var minute = 0
    var weekday = 2

    func next(after date: Date, calendar: Calendar = .current) -> Date? {
        guard (0...23).contains(hour), (0...59).contains(minute), (1...7).contains(weekday) else { return nil }
        var time = DateComponents(hour: hour, minute: minute, second: 0)
        if cadence == .weekly { time.weekday = weekday }
        return calendar.nextDate(after: date, matching: time, matchingPolicy: .nextTimePreservingSmallerComponents,
                                 repeatedTimePolicy: .first)
    }
}

struct PhraseTrainingRun: Codable {
    let date: Date
    let promoted: Bool
    let scheduled: Bool
    let known: Int
    let unknown: Int
    let before: PhraseLearningResult.Score
    let candidate: PhraseLearningResult.Score

    var summary: String {
        let percent = FloatingPointFormatStyle<Double>.Percent.percent.precision(.fractionLength(1))
        let lead = promoted ? "Profile updated." : "Kept the current profile."
        return "\(lead) Correct \(before.correct)/\(known) → \(candidate.correct)/\(known). " +
            "Word error \(before.wordErrorRate.formatted(percent)) → \(candidate.wordErrorRate.formatted(percent)). " +
            "Unknown suggestions \(before.unknownAccepted)/\(unknown) → \(candidate.unknownAccepted)/\(unknown)."
    }
}

struct PhraseCalibrationReport: Codable {
    let date: Date
    let known: Int
    let unknown: Int
    let unusableKnown: Int
    let unusableUnknown: Int
    let baseline: PhraseLearningResult.Score
    let calibrated: PhraseLearningResult.Score
}

struct PhraseCalibrationCheck: Sendable {
    struct Prompt: Sendable {
        let text: String
        let isKnown: Bool
    }

    let baseline: PhraseRecognition
    let calibrated: PhraseRecognition
    let prompts: [Prompt]
    private(set) var completed = 0
    private var unusableKnown = 0
    private var unusableUnknown = 0
    private var baselineScore = PhraseLearningResult.Score()
    private var calibratedScore = PhraseLearningResult.Score()

    init?(templates: [PhraseTemplate]) {
        let phrases = Array(Set(templates.map(\.phrase))).sorted()
        let groups = Dictionary(grouping: templates, by: \.phrase)
        guard phrases.count == PhraseLearning.calibrationPromptCount,
              groups.values.allSatisfy({ $0.count == PhraseLearning.calibrationTakesPerPhrase }) else { return nil }
        baseline = PhraseRecognition(templates: phrases.compactMap { groups[$0]?.first }, maximumDistance: nil)
        calibrated = PhraseRecognition(templates: templates, maximumDistance: nil)
        let otherPhrases = [
            "What are we doing today?", "Please give me another second.", "I'll meet you at the door.",
            "Could you turn off the light?", "Can we take the early train?", "I put the book on the table.",
            "Let me check the weather.", "The package arrived this morning.", "Can you hear the music?"
        ]
        prompts = otherPhrases.enumerated().flatMap { index, phrase in
            [Prompt(text: phrases[index % phrases.count], isKnown: true), Prompt(text: phrase, isKnown: false)]
        }
    }

    var current: Prompt? { completed < prompts.count ? prompts[completed] : nil }

    mutating func record(baseline: String?, calibrated: String?, usable: Bool) {
        guard let current else { return }
        let label = current.isKnown ? current.text : nil
        if !usable {
            if current.isKnown { unusableKnown += 1 } else { unusableUnknown += 1 }
        }
        PhraseLearning.scorePrediction(usable ? baseline : nil, label: label, score: &baselineScore)
        PhraseLearning.scorePrediction(usable ? calibrated : nil, label: label, score: &calibratedScore)
        completed += 1
    }

    var report: PhraseCalibrationReport? {
        guard current == nil else { return nil }
        let known = prompts.filter(\.isKnown).count
        return PhraseCalibrationReport(date: .now, known: known, unknown: prompts.count - known,
                                       unusableKnown: unusableKnown, unusableUnknown: unusableUnknown,
                                       baseline: baselineScore, calibrated: calibratedScore)
    }
}

enum PhraseLearning {
    static let exampleLimit = 24
    static let takesPerPhrase = 5
    static let calibrationPromptCount = 3
    static let calibrationTakesPerPhrase = 3

    static func sufficientValidation(_ validation: [PhraseExample]) -> Bool {
        let labels = validation.compactMap(\.label)
        return labels.count >= 6 && Set(labels).count >= 2 && validation.count - labels.count >= 3
    }

    static func adding(_ example: PhraseTemplate, to templates: [PhraseTemplate]) -> [PhraseTemplate] {
        let same = templates.filter { $0.phrase == example.phrase }.suffix(takesPerPhrase - 1)
        return templates.filter { $0.phrase != example.phrase } + Array(same) + [example]
    }

    static func score(_ profile: PhraseRecognition, on examples: [PhraseExample]) -> PhraseLearningResult.Score {
        examples.reduce(into: PhraseLearningResult.Score()) { score, example in
            scorePrediction(profile.recognize(example.pattern), label: example.label, score: &score)
        }
    }

    static func scorePrediction(_ predicted: String?, label: String?, score: inout PhraseLearningResult.Score) {
        if let label {
            if predicted != nil { score.knownAccepted += 1 }
            if predicted == label { score.correct += 1 }
            let reference = words(label)
            let hypothesis = words(predicted ?? "")
            score.referenceWords += reference.count
            score.wordEdits += wordDistance(reference, hypothesis)
        } else if predicted != nil {
            score.unknownAccepted += 1
        }
    }

    private static func words(_ text: String) -> [String] {
        let wordCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'"))
        return text.lowercased().components(separatedBy: wordCharacters.inverted).filter { !$0.isEmpty }
    }

    private static func wordDistance(_ reference: [String], _ hypothesis: [String]) -> Int {
        var previous = Array(0...hypothesis.count)
        for (index, referenceWord) in reference.enumerated() {
            var row = [index + 1]
            for (position, hypothesisWord) in hypothesis.enumerated() {
                let cost = referenceWord == hypothesisWord ? 0 : 1
                row.append(min(previous[position] + cost, previous[position + 1] + 1, row[position] + 1))
            }
            previous = row
        }
        return previous[hypothesis.count]
    }

    static func compare(active: PhraseRecognition, feedback: [PhraseExample],
                        validation: [PhraseExample]) -> PhraseLearningResult? {
        guard !feedback.isEmpty, sufficientValidation(validation) else { return nil }

        let known = Set(active.templates.map(\.phrase))
        let templates = feedback.reduce(active.templates) { templates, example in
            guard let label = example.label, known.contains(label) else { return templates }
            return adding(PhraseTemplate(phrase: label, pattern: example.pattern), to: templates)
        }
        let nearestNegative = feedback.filter { $0.label == nil }.compactMap {
            PhraseMatcher.nearest($0.pattern, in: templates)?.distance
        }.min()
        let before = score(active, on: validation)
        let updated = PhraseRecognition(templates: templates, maximumDistance: active.maximumDistance)
        let updatedResult = PhraseLearningResult(candidate: updated, before: before, after: score(updated, on: validation))
        guard let cutoff = nearestNegative?.nextDown, cutoff.isFinite,
              cutoff < min(active.maximumDistance ?? .infinity, PhraseRecognition.sparseDistanceLimit) else {
            return updatedResult
        }

        let filtered = PhraseRecognition(templates: templates, maximumDistance: cutoff)
        let filteredResult = PhraseLearningResult(candidate: filtered, before: before, after: score(filtered, on: validation))
        guard filteredResult.improves else { return updatedResult }
        if updatedResult.improves && updatedResult.after.correct > filteredResult.after.correct { return updatedResult }
        return filteredResult
    }
}
