import AVFoundation
import Vision

struct GuideFrame {
    enum State {
        case noFace, multipleFaces, position, moveCloser, aligned

        var description: String {
            switch self {
            case .noFace: "Face the camera"
            case .multipleFaces: "Keep one face in frame"
            case .position: "Keep your whole face in frame"
            case .moveCloser: "Move a little closer"
            case .aligned: "Face and lips in frame"
            }
        }
    }

    let state: State
    var imageSize = CGSize.zero
    var face = CGRect.zero
    var lips: [CGPoint] = []
    var mirrored = false
}

final class CameraGuide: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let queue = DispatchQueue(label: "ai.silentsync.pilot.guide", qos: .utility)
    private let faces = VNDetectFaceRectanglesRequest()
    private let landmarks = VNDetectFaceLandmarksRequest()
    private var enabled = false
    private var previousFrame = -Double.infinity
    private var mouthTake: MouthFrameCollector?
    private var mouthFailure: Error?
    var onFrame: ((GuideFrame) -> Void)?

    func setEnabled(_ enabled: Bool) {
        queue.async {
            self.enabled = enabled
            self.previousFrame = -.infinity
        }
    }

    func beginMouthTake() {
        queue.async {
            self.mouthFailure = nil
            self.mouthTake = MouthFrameCollector()
        }
    }

    func finishMouthTake(_ completion: @escaping (Result<CapturedMouthFrames, Error>) -> Void) {
        queue.async {
            let result = Result {
                if let error = self.mouthFailure { throw error }
                guard let take = self.mouthTake else { throw DictationFailure.video }
                return try take.finish()
            }
            self.mouthTake = nil
            self.mouthFailure = nil
            DispatchQueue.main.async { completion(result) }
        }
    }

    func cancelMouthTake() {
        queue.async {
            self.mouthTake = nil
            self.mouthFailure = nil
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        if let mouthTake, mouthFailure == nil {
            do {
                try mouthTake.append(sampleBuffer)
            } catch {
                mouthFailure = error
            }
        }
        guard enabled, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - previousFrame >= 0.16 else { return }
        previousFrame = now

        let request = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up)
        do {
            try request.perform([faces])
            guard let observations = faces.results, !observations.isEmpty else {
                emit(GuideFrame(state: .noFace))
                return
            }
            guard observations.count == 1 else {
                emit(GuideFrame(state: .multipleFaces))
                return
            }
            landmarks.inputFaceObservations = observations
            try request.perform([landmarks])
            guard let face = landmarks.results?.first else {
                emit(GuideFrame(state: .noFace))
                return
            }
            let box = face.boundingBox
            let lips = face.landmarks?.outerLips?.normalizedPoints.map { point in
                CGPoint(x: box.minX + point.x * box.width, y: box.minY + point.y * box.height)
            } ?? []
            let state: GuideFrame.State
            if box.minX < 0.015 || box.maxX > 0.985 || box.minY < 0.025 || box.maxY > 0.98 {
                state = .position
            } else if box.width < 0.18 {
                state = .moveCloser
            } else if lips.isEmpty {
                state = .position
            } else {
                state = .aligned
            }
            let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
            emit(GuideFrame(state: state, imageSize: size, face: box, lips: lips,
                            mirrored: connection.isVideoMirrored))
        } catch {
            emit(GuideFrame(state: .noFace))
        }
    }

    private func emit(_ frame: GuideFrame) {
        DispatchQueue.main.async { [weak self] in self?.onFrame?(frame) }
    }
}
