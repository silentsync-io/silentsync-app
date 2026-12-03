import AVFoundation
import SwiftUI

@MainActor
final class SystemSpeechPlayer: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published private(set) var isSpeaking = false
    private let synthesizer = AVSpeechSynthesizer()
    private var current: AVSpeechUtterance?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String) {
        let content = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty, current == nil else { return }
        let utterance = AVSpeechUtterance(string: content)
        current = utterance
        isSpeaking = true
        synthesizer.speak(utterance)
    }

    func stop() {
        current = nil
        isSpeaking = false
        synthesizer.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        clearIfCurrent(ObjectIdentifier(utterance))
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        clearIfCurrent(ObjectIdentifier(utterance))
    }

    private nonisolated func clearIfCurrent(_ id: ObjectIdentifier) {
        Task { @MainActor [weak self] in
            guard let self, let utterance = current, ObjectIdentifier(utterance) == id else { return }
            current = nil
            isSpeaking = false
        }
    }
}

struct SpeechPanel: View {
    @StateObject private var player = SystemSpeechPlayer()
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Type to Speak")
                .font(.largeTitle.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            TextEditor(text: $text)
                .font(.title3)
                .scrollContentBackground(.hidden)
                .padding(10)
                .background(PilotTheme.well, in: RoundedRectangle(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(PilotTheme.border) }
                .accessibilityLabel("Text to speak")
            HStack {
                Button("Speak", systemImage: "speaker.wave.2.fill") { player.speak(text) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(player.isSpeaking || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Stop", systemImage: "stop.fill", action: player.stop)
                    .keyboardShortcut(.escape, modifiers: [])
                    .disabled(!player.isSpeaking)
                Spacer()
                if player.isSpeaking {
                    Text("Speaking through your Mac’s audio output")
                        .foregroundStyle(PilotTheme.muted)
                }
            }
            .controlSize(.large)
        }
        .padding(24)
        .frame(minWidth: 460, minHeight: 290)
        .background(PilotTheme.canvas)
        .preferredColorScheme(.dark)
        .tint(PilotTheme.accent)
        .onDisappear(perform: player.stop)
    }
}
