import SwiftUI

enum PilotTheme {
    static let canvas = Color(red: 0.064, green: 0.077, blue: 0.098)
    static let surface = Color(red: 0.103, green: 0.122, blue: 0.149)
    static let well = Color(red: 0.076, green: 0.092, blue: 0.115)
    static let accent = Color(red: 0.76, green: 0.93, blue: 0.52)
    static let muted = Color(red: 0.66, green: 0.72, blue: 0.78)
    static let border = Color.white.opacity(0.105)
}

struct PilotCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PilotTheme.surface, in: RoundedRectangle(cornerRadius: 18))
            .overlay {
                RoundedRectangle(cornerRadius: 18).strokeBorder(PilotTheme.border)
            }
    }
}

struct StudioLabel: View {
    var title: String
    var icon: String
    var color = PilotTheme.muted

    var body: some View {
        Label(title, systemImage: icon)
            .font(.system(.caption, design: .monospaced).weight(.medium))
            .foregroundStyle(color)
            .lineLimit(1)
    }
}

struct PilotHeader: View {
    @State private var modelHelp = false

    var body: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                Text("SilentSync")
                    .font(.system(size: 36, weight: .semibold, design: .rounded))
                    .tracking(-1.4)
                Text("Silent dictation calibration")
                    .font(.subheadline)
                    .foregroundStyle(PilotTheme.muted)
            }
            Spacer()
            StudioLabel(title: "On this Mac", icon: "laptopcomputer", color: PilotTheme.accent)
            Button {
                modelHelp.toggle()
            } label: {
                Image(systemName: "info.circle").font(.system(size: 17))
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("How the model works")
            .help("How the model works")
            .popover(isPresented: $modelHelp, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("How the model works").font(.headline)
                    Text("Auto-AVSR reads a sequence of mouth crops and proposes words. The final decoder ranks those proposals using a language model.")
                    Text("Calibration updates part of the visual model on your Mac. It uses the practice phrases as labels. The eight test phrases measure the original and personalized models on identical clips.")
                    Text("The live overlay uses Apple Vision to help you frame. It gives no transcription or accuracy score.")
                        .foregroundStyle(.secondary)
                }
                .padding(20)
                .frame(width: 340)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct FaceGuides: View {
    let frame: GuideFrame?
    let previewMirrored: Bool

    var body: some View {
        Canvas { context, size in
            if let frame, frame.imageSize.width > 0, !frame.face.isEmpty {
                let scale = max(size.width / frame.imageSize.width, size.height / frame.imageSize.height)
                let image = CGSize(width: frame.imageSize.width * scale, height: frame.imageSize.height * scale)
                let origin = CGPoint(x: (size.width - image.width) / 2, y: (size.height - image.height) / 2)
                func point(_ value: CGPoint) -> CGPoint {
                    let x = frame.mirrored == previewMirrored ? value.x : 1 - value.x
                    return CGPoint(x: origin.x + x * image.width, y: origin.y + (1 - value.y) * image.height)
                }
                let left = frame.mirrored == previewMirrored ? frame.face.minX : frame.face.maxX
                let topLeft = point(CGPoint(x: left, y: frame.face.maxY))
                let face = CGRect(origin: topLeft, size: CGSize(
                    width: frame.face.width * image.width, height: frame.face.height * image.height
                ))
                let outline = Path(roundedRect: face, cornerRadius: 12)
                context.stroke(outline, with: .color(PilotTheme.accent.opacity(0.75)),
                               style: StrokeStyle(lineWidth: 1.25, dash: [5, 4]))
                if let first = frame.lips.first {
                    var path = Path()
                    path.move(to: point(first))
                    for landmark in frame.lips.dropFirst() { path.addLine(to: point(landmark)) }
                    path.closeSubpath()
                    context.stroke(path, with: .color(PilotTheme.accent), lineWidth: 2)
                }
            } else {
                let width = size.width * 0.38
                let height = size.height * 0.78
                let target = CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2,
                                    width: width, height: height)
                context.stroke(Path(roundedRect: target, cornerRadius: 28), with: .color(.white.opacity(0.48)),
                               style: StrokeStyle(lineWidth: 1, dash: [5, 5]))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct CameraStudio: View {
    @ObservedObject var recorder: PilotRecorder
    var isCapturing = false

    var body: some View {
        ZStack {
            GeometryReader { geometry in
                CameraPreview(camera: recorder.previewLayer)
                    .frame(width: geometry.size.width, height: geometry.size.height)
                if recorder.guideEnabled {
                    FaceGuides(frame: recorder.guideFrame,
                               previewMirrored: recorder.previewLayer.connection?.isVideoMirrored ?? false)
                }
            }
            .accessibilityHidden(true)

            VStack {
                HStack {
                    Label(recorder.recording || isCapturing ? "Recording" : "Live preview", systemImage: "circle.fill")
                        .foregroundStyle(recorder.recording || isCapturing
                                         ? Color(red: 1, green: 0.60, blue: 0.56) : PilotTheme.accent)
                        .padding(.vertical, 6).padding(.horizontal, 10)
                        .background(.black.opacity(0.72), in: Capsule())
                    Spacer()
                    Label("Video only", systemImage: "mic.slash")
                        .padding(.vertical, 6).padding(.horizontal, 10)
                        .background(.black.opacity(0.72), in: Capsule())
                }
                Spacer()
                if recorder.guideEnabled {
                    Text(recorder.guideAvailable
                         ? recorder.guideFrame?.state.description ?? "Looking for your face"
                         : "Center your face in the guide")
                        .padding(.vertical, 6).padding(.horizontal, 11)
                        .background(.black.opacity(0.76), in: Capsule())
                }
            }
            .padding(14)
            .font(.caption.weight(.semibold))
        }
        .frame(height: 316)
        .background(.black, in: RoundedRectangle(cornerRadius: 14))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(PilotTheme.border) }
    }
}

struct CameraControls: View {
    @ObservedObject var recorder: PilotRecorder
    var reviewingTake = false

    var body: some View {
        HStack {
            Picker("Camera", selection: Binding(get: { recorder.selection }, set: recorder.selectCamera)) {
                if recorder.cameras.isEmpty { Text("No cameras found").tag("") }
                ForEach(recorder.cameras, id: \.uniqueID) { device in
                    Text(device.deviceType == .continuityCamera
                         ? device.localizedName + " · Continuity Camera" : device.localizedName)
                        .tag(device.uniqueID)
                }
            }
            .disabled(recorder.changing || recorder.recording || reviewingTake)
            Button("Refresh cameras", action: recorder.refreshCameras)
                .disabled(recorder.changing || recorder.recording || reviewingTake)
            Spacer()
            Toggle("Framing overlay", isOn: Binding(
                get: { recorder.guideEnabled }, set: recorder.setGuideEnabled
            ))
            .toggleStyle(.switch)
        }
    }
}

#if !SAVED_PHRASES_BETA
struct CameraCheckView: View {
    @ObservedObject var pilot: Pilot
    @ObservedObject var recorder: PilotRecorder

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            CameraControls(recorder: recorder)
            if recorder.ready {
                CameraStudio(recorder: recorder)
            } else {
                Button("Enable camera", action: recorder.enable).disabled(recorder.changing)
            }
            if let error = recorder.error { Text(error).foregroundStyle(.red) }
            HStack {
                Button("Done", action: pilot.closeCameraCheck)
                    .buttonStyle(.borderedProminent)
                    .disabled(recorder.changing)
                Text("This check uses a live preview and saves no video.")
                    .foregroundStyle(PilotTheme.muted)
            }
        }
        .controlSize(.large)
    }
}

struct TrainingPipeline: View {
    let progress: PilotProgress?

    private static let phases = [
        ("Align recordings", "viewfinder"),
        ("Read with the original model", "text.magnifyingglass"),
        ("Train your visual model", "cpu"),
        ("Read with your personalized model", "person.crop.rectangle"),
    ]

    private var active: Int {
        switch progress?.stage {
        case "loading", "baseline": 1
        case "training": 2
        case "personalized", "complete": 3
        default: 0
        }
    }

    var body: some View {
        PilotCard {
            VStack(alignment: .leading, spacing: 16) {
                Text("Measuring your lip reading").font(.title2.weight(.semibold))
                ForEach(Self.phases.indices, id: \.self) { index in
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: index < active ? "checkmark.circle.fill" : Self.phases[index].1)
                            .frame(width: 20)
                            .foregroundStyle(index <= active ? PilotTheme.accent : PilotTheme.muted)
                        VStack(alignment: .leading, spacing: 7) {
                            Text(Self.phases[index].0).font(.body.weight(index == active ? .semibold : .regular))
                            if index == active {
                                Text(progress?.message ?? "Starting the local model")
                                    .font(.caption)
                                    .foregroundStyle(PilotTheme.muted)
                                if let progress, progress.total > 0 {
                                    ProgressView(value: Double(progress.current), total: Double(progress.total))
                                        .accessibilityLabel(progress.message)
                                } else {
                                    ProgressView().controlSize(.small)
                                }
                            }
                        }
                    }
                    .foregroundStyle(index <= active ? Color.white : PilotTheme.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}
#endif
