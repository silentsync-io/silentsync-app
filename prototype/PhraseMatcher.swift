import CoreML
import Foundation

struct PhrasePattern: Codable, Sendable {
    let frames: Int
    let features: [Float]
}

struct PhraseTemplate: Codable, Sendable {
    let phrase: String
    let pattern: PhrasePattern
}

struct PhraseMatch: Sendable {
    let text: String
    let distance: Float
    let margin: Float

    var relativeMargin: Float {
        let runnerUp = distance + margin
        return runnerUp > 0 && runnerUp.isFinite ? margin / runnerUp : 0
    }
}

final class PhrasePool {
    private let model: MLModel
    private let input: MLMultiArray
    private let features: MLDictionaryFeatureProvider
    private static let window = 32
    private static let side = 96
    private static let pixels = side * side
    private static let cells = 12 * 12

    init(url: URL, requireANE: Bool = false) async throws {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        if requireANE {
            let plan = try await MLComputePlan.load(contentsOf: url, configuration: configuration)
            guard case .program(let graph) = plan.modelStructure, let block = graph.functions["main"]?.block,
                  Self.operations(block).contains(where: { op in
                      guard op.operatorName.split(separator: ".").last == "conv",
                            let usage = plan.deviceUsage(for: op) else { return false }
                      if case .neuralEngine = usage.preferred { return true }
                      return false
                  }) else {
                throw DictationFailure.neuralEngine
            }
        }
        model = try MLModel(contentsOf: url, configuration: configuration)
        let frameShape = [Self.window, Self.side, Self.side]
        guard let schema = model.modelDescription.inputDescriptionsByName["video"]?.multiArrayConstraint,
              [[1] + frameShape, [1, 1] + frameShape].contains(schema.shape.map(\.intValue)),
              schema.dataType == .float32 else { throw DictationFailure.model }
        input = try MLMultiArray(shape: schema.shape, dataType: .float32)
        features = try MLDictionaryFeatureProvider(dictionary: ["video": input])
    }

    private static func operations(_ block: MLModelStructure.Program.Block) -> [MLModelStructure.Program.Operation] {
        block.operations.flatMap { [$0] + $0.blocks.flatMap(operations) }
    }

    func pool(_ pixels: [[UInt8]]) throws -> [[Float]] {
        var grids: [[Float]] = []
        for offset in stride(from: 0, to: pixels.count, by: Self.window) {
            try Task.checkCancellation()
            let count = min(Self.window, pixels.count - offset)
            input.withUnsafeMutableBytes { bytes, _ in
                let target = bytes.bindMemory(to: Float.self)
                for frame in 0..<Self.window {
                    let row = pixels[offset + min(frame, count - 1)]
                    for (index, value) in row.enumerated() {
                        target[frame * Self.pixels + index] = Float(value)
                    }
                }
            }
            guard let output = try model.prediction(from: features).featureValue(for: "pooled")?.multiArrayValue,
                  output.shape.map(\.intValue) == [1, Self.window, Self.cells],
                  output.dataType == .float32 else { throw DictationFailure.model }
            output.withUnsafeBytes { bytes in
                let source = bytes.bindMemory(to: Float.self)
                let rowStride = output.strides[1].intValue
                let cellStride = output.strides[2].intValue
                for frame in 0..<count {
                    grids.append((0..<Self.cells).map { source[frame * rowStride + $0 * cellStride] })
                }
            }
        }
        return grids
    }
}

enum PhraseMatcher {
    private static let samples = 40
    private static let cells = 8 * 10
    private static let channels = cells * 2
    static let featureCount = samples * channels

    static func pattern(_ input: CapturedMouthFrames, pool: PhrasePool) throws -> PhrasePattern {
        var rows = try pool.pool(input.pixels).map { grid -> [Float] in
            var visible: [Float] = []
            for y in 2..<10 {
                visible.append(contentsOf: grid[(y * 12 + 1)..<(y * 12 + 11)])
            }
            let mean = visible.reduce(0, +) / Float(cells)
            let variance = visible.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(cells)
            let scale = max(5, sqrt(variance))
            return visible.map { ($0 - mean) / scale }
        }
        let frames = rows.count
        guard frames >= 12 else { throw DictationFailure.video }
        var mean = [Float](repeating: 0, count: cells)
        for row in rows {
            for index in mean.indices { mean[index] += row[index] }
        }
        mean = mean.map { $0 / Float(frames) }
        var energy: Float = 0
        for frame in rows.indices {
            for index in mean.indices {
                rows[frame][index] -= mean[index]
                energy += rows[frame][index] * rows[frame][index]
            }
        }
        let scale = max(0.1, sqrt(energy / Float(frames * cells)))
        let aligned = (0..<samples).map { sample -> [Float] in
            let position = Float(sample * (frames - 1)) / Float(samples - 1)
            let first = Int(position)
            let second = min(first + 1, frames - 1)
            let weight = position - Float(first)
            return mean.indices.map { (rows[first][$0] * (1 - weight) + rows[second][$0] * weight) / scale }
        }
        var features: [Float] = []
        features.reserveCapacity(featureCount)
        for frame in aligned.indices {
            let left = max(0, frame - 1)
            let right = min(samples - 1, frame + 1)
            features.append(contentsOf: aligned[frame])
            features.append(contentsOf: mean.indices.map {
                0.9 * (aligned[right][$0] - aligned[left][$0]) / Float(right - left)
            })
        }
        return PhrasePattern(frames: frames, features: features)
    }

    static func nearest(_ query: PhrasePattern, in templates: [PhraseTemplate]) -> PhraseMatch? {
        var byPhrase: [String: Float] = [:]
        for entry in templates {
            let value = distance(query, entry.pattern)
            byPhrase[entry.phrase] = min(value, byPhrase[entry.phrase, default: .infinity])
        }
        let ranked = byPhrase.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value < $1.value }
        guard let best = ranked.first else { return nil }
        let runnerUp = ranked.dropFirst().first?.value ?? best.value
        return PhraseMatch(text: best.key, distance: best.value, margin: runnerUp - best.value)
    }

    private static func distance(_ lhs: PhrasePattern, _ rhs: PhrasePattern) -> Float {
        var previous = [Float](repeating: .infinity, count: samples + 1)
        var current = previous
        previous[0] = 0
        for row in 1...samples {
            for column in current.indices { current[column] = .infinity }
            let left = (row - 1) * channels
            for column in max(1, row - 9)...min(samples, row + 9) {
                let right = (column - 1) * channels
                var error: Float = 0
                for channel in 0..<channels {
                    let delta = lhs.features[left + channel] - rhs.features[right + channel]
                    error += delta * delta
                }
                current[column] = error / Float(channels)
                    + min(previous[column - 1], previous[column] + 0.04, current[column - 1] + 0.04)
            }
            swap(&current, &previous)
        }
        return previous[samples] / Float(samples) + 0.25 * abs(log(Float(lhs.frames) / Float(rhs.frames)))
    }
}
