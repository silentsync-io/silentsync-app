import AVFoundation
import CoreImage
import CoreML
import Vision

struct CompactDecoding: Sendable {
    let text: String
    let candidates: [String]
    let frames: Int
    let coverage: Double
    let prepareMilliseconds: Double
    let inferenceMilliseconds: Double
}

struct CapturedMouthFrames: Sendable {
    let pixels: [[UInt8]]
    let coverage: Double
    let prepareMilliseconds: Double
}

enum DictationFailure: LocalizedError {
    case video, framing, model, neuralEngine

    var errorDescription: String? {
        switch self {
        case .video: "SilentSync couldn’t read the camera video. Try another take."
        case .framing: "Keep one face in view and move closer so your lips are visible for the whole take."
        case .model: "The local model does not match this version of SilentSync."
        case .neuralEngine: "The visual model could not use the Apple Neural Engine on this Mac."
        }
    }
}

/// Created and used on one worker. The UI only receives decoded text and timing.
final class CompactDictation {
    private static let size = 96
    private static let pixels = size * size
    private static let window = 32
    private static let context = 8
    private static let hop = window - 2 * context
    private static let phonemes = 41
    private let beamWidth: Int
    private let model: MLModel
    private let input: MLMultiArray
    private let features: MLDictionaryFeatureProvider

    init(modelURL: URL, units: MLComputeUnits = .cpuAndNeuralEngine, beamWidth: Int = 1) throws {
        self.beamWidth = beamWidth
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        model = try MLModel(contentsOf: modelURL, configuration: configuration)
        guard let schema = model.modelDescription.inputDescriptionsByName["video"]?.multiArrayConstraint,
              schema.shape.map(\.intValue) == [1, 1, Self.window, Self.size, Self.size],
              schema.dataType == .float32 else { throw DictationFailure.model }
        input = try MLMultiArray(shape: schema.shape, dataType: .float32)
        features = try MLDictionaryFeatureProvider(dictionary: ["video": input])
    }

    func decode(_ url: URL, preCropped: Bool = false) async throws -> CompactDecoding {
        let start = ProcessInfo.processInfo.systemUptime
        let frames = try await MouthFrameCollector.read(url, preCropped: preCropped)
        let prepared = ProcessInfo.processInfo.systemUptime
        return try decode(frames, prepareMilliseconds: (prepared - start) * 1_000)
    }

    func decode(_ frames: CapturedMouthFrames, prepareMilliseconds: Double? = nil) throws -> CompactDecoding {
        let prepared = ProcessInfo.processInfo.systemUptime
        let candidates = CharacterCTC.candidates(try predict(frames.pixels, channels: Self.phonemes..<Self.channels),
                                                  width: beamWidth)
        let decoded = ProcessInfo.processInfo.systemUptime
        return CompactDecoding(text: candidates.first ?? "", candidates: candidates,
                               frames: frames.pixels.count, coverage: frames.coverage,
                               prepareMilliseconds: prepareMilliseconds ?? frames.prepareMilliseconds,
                               inferenceMilliseconds: (decoded - prepared) * 1_000)
    }

    func phonemeScores(_ frames: CapturedMouthFrames) throws -> [[Float]] {
        try predict(frames.pixels, channels: 1..<Self.phonemes)
    }

    private static let channels = phonemes + CharacterCTC.channels

    private func predict(_ frames: [[UInt8]], channels: Range<Int>) throws -> [[Float]] {
        var result: [[Float]] = []
        for offset in stride(from: 0, to: frames.count, by: Self.hop) {
            try Task.checkCancellation()
            input.withUnsafeMutableBytes { bytes, _ in
                let values = bytes.bindMemory(to: Float32.self)
                for time in 0..<Self.window {
                    let index = min(frames.count - 1, max(0, offset + time - Self.context))
                    let start = time * Self.pixels
                    for (pixel, value) in frames[index].enumerated() {
                        values[start + pixel] = Float32(value) / 127.5 - 1
                    }
                }
            }
            let output = try model.prediction(from: features).featureValue(for: "logits")?.multiArrayValue
            guard let output, output.shape.map(\.intValue) == [1, Self.window, Self.channels],
                  output.dataType == .float32 else { throw DictationFailure.model }
            output.withUnsafeBytes { bytes in
                let logits = bytes.bindMemory(to: Float32.self)
                let frameStride = output.strides[1].intValue
                let channelStride = output.strides[2].intValue
                let stop = Self.context + min(frames.count - offset, Self.hop)
                for frame in Self.context..<stop {
                    let base = frame * frameStride
                    result.append(channels.map { logits[base + $0 * channelStride] })
                }
            }
        }
        return result
    }
}

/// Holds only normalized mouth pixels and timestamp state for the current take.
final class MouthFrameCollector {
    private static let size = 96
    private static let pixels = size * size
    private let preCropped: Bool
    private let maxFrames: Int
    private let orientation: CGAffineTransform
    private lazy var imageContext = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull()])
    private let landmarks = VNDetectFaceLandmarksRequest()
    private var frames: [[UInt8]] = []
    private var nextTime: Double?
    private var roi: CGRect?
    private var fresh = 0
    private var tracked = 0
    private var prepareMilliseconds = 0.0

    init(preCropped: Bool = false, maxFrames: Int = 250, orientation: CGAffineTransform = .identity) {
        self.preCropped = preCropped
        self.maxFrames = maxFrames
        self.orientation = orientation
    }

    static func read(_ url: URL, preCropped: Bool) async throws -> CapturedMouthFrames {
        if preCropped, url.pathExtension == "luma" {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: pixels * 750 + 1) ?? Data()
            guard data.count >= pixels * 12, data.count <= pixels * 750, data.count % pixels == 0 else {
                throw DictationFailure.video
            }
            let frames = stride(from: 0, to: data.count, by: pixels).map { Array(data[$0..<$0 + pixels]) }
            return CapturedMouthFrames(pixels: frames, coverage: 1, prepareMilliseconds: 0)
        }
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw DictationFailure.video }
        let orientation = try await track.load(.preferredTransform)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw DictationFailure.video }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? DictationFailure.video }

        let collector = MouthFrameCollector(preCropped: preCropped, maxFrames: 750, orientation: orientation)
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            try collector.append(sample)
        }
        guard reader.status == .completed else { throw reader.error ?? DictationFailure.video }
        return try collector.finish()
    }

    func append(_ sample: CMSampleBuffer) throws {
        let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        guard time.isFinite, let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        let grid = nextTime ?? time
        guard time + 1e-5 >= grid else { return }
        guard time - grid < 7.0 / 25 else { throw DictationFailure.framing }
        let span = max(1, Int(((time - grid) * 25 + 1e-5).rounded(.down)) + 1)
        nextTime = grid + Double(span) / 25
        guard frames.count < maxFrames else { return }
        let started = ProcessInfo.processInfo.systemUptime
        let frame = autoreleasepool {
            let transformed = CIImage(cvPixelBuffer: pixels).transformed(by: orientation)
            let image = transformed.transformed(by: CGAffineTransform(
                translationX: -transformed.extent.minX, y: -transformed.extent.minY
            ))
            if preCropped {
                let side = min(image.extent.width, image.extent.height)
                roi = CGRect(x: (image.extent.width - side) / 2, y: (image.extent.height - side) / 2,
                             width: side, height: side)
            } else if fresh == 0 {
                roi = mouth(in: image, previous: roi)
            }
            fresh = (fresh + 1) % 4
            guard let roi else { return [UInt8](repeating: 127, count: Self.pixels) }
            tracked += 1
            return render(image, roi: roi)
        }
        let repeated = min(span - 1, maxFrames - frames.count - 1)
        if repeated > 0 { frames.append(contentsOf: repeatElement(frames.last ?? frame, count: repeated)) }
        frames.append(frame)
        prepareMilliseconds += (ProcessInfo.processInfo.systemUptime - started) * 1_000
    }

    func finish() throws -> CapturedMouthFrames {
        guard frames.count >= 12 else { throw DictationFailure.video }
        let coverage = Double(tracked) / Double(frames.count)
        guard coverage >= 0.75 else { throw DictationFailure.framing }
        return CapturedMouthFrames(pixels: frames, coverage: coverage, prepareMilliseconds: prepareMilliseconds)
    }

    private func mouth(in image: CIImage, previous: CGRect?) -> CGRect? {
        let request = VNImageRequestHandler(ciImage: image, orientation: .up)
        guard (try? request.perform([landmarks])) != nil,
              let faces = landmarks.results, faces.count == 1, let face = faces.first,
              let lips = face.landmarks?.outerLips?.normalizedPoints, !lips.isEmpty else { return nil }
        let bounds = face.boundingBox
        let extent = image.extent
        let center = lips.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        let x = (bounds.minX + center.x * bounds.width / CGFloat(lips.count)) * extent.width
        let y = (bounds.minY + center.y * bounds.height / CGFloat(lips.count)) * extent.height
        let side = min(bounds.width * extent.width * 0.66, bounds.height * extent.height * 0.72)
        guard side >= 44 else { return nil }
        let current = CGRect(x: x - side / 2, y: y - side / 2, width: side, height: side)
        guard extent.contains(current) else { return nil }
        guard let previous, abs(previous.midX - x) < side / 3, abs(previous.midY - y) < side / 3 else { return current }
        return CGRect(x: (previous.minX + current.minX) / 2, y: (previous.minY + current.minY) / 2,
                      width: (previous.width + current.width) / 2, height: (previous.height + current.height) / 2)
    }

    private func render(_ image: CIImage, roi: CGRect) -> [UInt8] {
        let size = CGFloat(Self.size)
        let transform = CGAffineTransform(translationX: -roi.minX, y: -roi.minY)
            .concatenating(CGAffineTransform(scaleX: size / roi.width, y: size / roi.height))
        let crop = image.cropped(to: roi).transformed(by: transform)
        var rendered = [UInt8](repeating: 0, count: Self.pixels)
        rendered.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            imageContext.render(crop, toBitmap: base, rowBytes: Self.size,
                                bounds: CGRect(x: 0, y: 0, width: size, height: size),
                                format: .L8, colorSpace: nil)
        }
        return rendered
    }
}
