import AVFoundation
import MimicKit
import SwiftUI

/// Cloning a voice, on the phone.
///
/// The script is fixed rather than free-form so the transcript is guaranteed to
/// match what was said. The model is told what the reference says, and a
/// disagreement between the two is the commonest cause of a poor clone — asking
/// someone to type out what they just read is a reliable way to create one.
struct RecordView: View {
    @EnvironmentObject private var store: Store
    @Environment(\.dismiss) private var dismiss
    @StateObject private var recorder = Recorder()

    @State private var name = ""
    @State private var saving = false
    @State private var problem: String?
    @State private var denied = false
    @State private var player: AVAudioPlayer?
    @State private var captureTask: Task<Void, Never>?
    @State private var requestingAccess = false
    /// Asked every time, before anything is recorded — not once at install,
    /// because the question is about this voice, not about the person.
    @State private var consented = false

    static let script = Store.memory > 4.5 ? opening + " " + ending : opening

    private static let opening = """
        My name is — and this is my voice. I am reading a short paragraph so it \
        can learn how I sound. The quick brown fox jumps over the lazy dog.
        """
    /// Left off on a phone with little memory, where the recording has to be
    /// shorter and the paragraph has to be one that can still be finished.
    private static let ending = """
        Bright orange leaves fell through the cold November air, and somewhere \
        further down the valley a church bell rang twice.
        """

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(RecordView.script)
                        .font(.custom("Iowan Old Style", size: 17, relativeTo: .body))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Palette.card)
                        .overlay(Rectangle().frame(width: 2)
                            .foregroundStyle(Palette.blood), alignment: .leading)

                    Toggle(VoiceConsent.statement, isOn: $consented)
                        .toggleStyle(Checkbox())
                        .disabled(recorder.isRecording || saving)

                    recordRow

                    Text(guidance)
                        .font(.footnote)
                        .foregroundStyle(recorder.reachedLimit ? Palette.blood
                                                               : Palette.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)

                    if recorder.hasRecording && !recorder.isRecording {
                        Button("Play it back", systemImage: "play.circle") { playBack() }
                            .font(.callout)
                        TextField("Name this voice — “Me, reading”", text: $name)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                    }

                    if let problem {
                        Label(problem, systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(Palette.blood)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if denied {
                        Label("Microphone access was refused. Settings › Mimic › Microphone.",
                              systemImage: "mic.slash")
                            .font(.footnote).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Open Settings", systemImage: "gearshape") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                    }
                    if saving, let busy = store.busy {
                        HStack {
                            ProgressView()
                            Text(busy).font(.footnote).foregroundStyle(Palette.inkMuted)
                        }
                    }
                    if !store.canRecord && !saving {
                        Label("Cloning needs a one-off 400 MB download the first time.",
                              systemImage: "arrow.down.circle")
                            .font(.caption).foregroundStyle(Palette.inkFaint)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(20)
            }
            .background(Palette.background)
            .navigationTitle("Add a voice")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { recorder.stop(); player?.stop(); dismiss() }
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") { Task { await save() } }
                        .disabled(!canSave)
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .onDisappear {
            captureTask?.cancel()
            recorder.stop()
            player?.stop()
        }
    }

    private var recordRow: some View {
        HStack(spacing: 12) {
            Button(recorder.isRecording ? "Stop" : buttonLabel) {
                captureTask = Task { await toggle() }
            }
                .buttonStyle(.bordered)
                .controlSize(.large)
                // Stop is never held back; starting is, until the box is ticked.
                .disabled(saving || requestingAccess || !(consented || recorder.isRecording))

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.rule)
                    Capsule().fill(Palette.blood)
                        .frame(width: geometry.size.width * recorder.level)
                        .animation(.linear(duration: 0.06), value: recorder.level)
                }
            }
            .frame(height: 3)

            Text(String(format: "%.1fs", recorder.seconds))
                .font(.system(.callout, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Recorder.idealRange.contains(recorder.seconds)
                                 ? AnyShapeStyle(Palette.blood) : AnyShapeStyle(Palette.inkMuted))
                .frame(width: 54, alignment: .trailing)
        }
    }

    /// Everything that has to be true before there is a voice to save.
    private var canSave: Bool {
        consented && recorder.hasRecording && !recorder.isRecording && !saving
            && recorder.seconds >= Recorder.shortest
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// One line that changes with the situation rather than four that do not.
    private var guidance: String {
        if recorder.reachedLimit {
            return "That is as much as it can use — \(Int(Recorder.longest)) seconds is the limit. "
                 + "Save it, or record again."
        }
        if recorder.hasRecording, recorder.seconds < Recorder.shortest {
            return "Too short to learn a voice from. Read the paragraph through — "
                 + "about fifteen seconds."
        }
        return "About fifteen seconds is ideal. Read it as written — longer or "
             + "noisier makes the clone worse, not better."
    }

    private var buttonLabel: String {
        recorder.hasRecording ? "Again" : "Record"
    }

    private func toggle() async {
        problem = nil
        player?.stop()
        if recorder.isRecording { return recorder.stop() }
        requestingAccess = true
        defer { requestingAccess = false }
        let granted = await Recorder.requestAccess()
        guard !Task.isCancelled else { return }
        guard granted else { denied = true; return }
        denied = false
        recorder.discard()
        do { try recorder.start() } catch { problem = error.localizedDescription }
    }

    private func playBack() {
        let data = Audio.wav(recorder.samples, sampleRate: recorder.sampleRate)
        // Both arguments matter. Recording puts the session in `.measurement`,
        // which turns off the output processing *and* leaves playback very
        // quiet; setting the category alone keeps whatever mode was there, so
        // this played back at a whisper on a real phone at full volume.
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
        player = try? AVAudioPlayer(data: data)
        player?.volume = 1
        player?.play()
    }

    private func save() async {
        player?.stop()
        saving = true
        defer { saving = false }
        do {
            try await store.register(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                     samples: recorder.samples,
                                     sampleRate: recorder.sampleRate,
                                     transcript: RecordView.script)
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// A box to tick rather than a switch: this is a statement being agreed to,
/// not a setting being changed.
private struct Checkbox: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: configuration.isOn ? "checkmark.square.fill" : "square")
                    .foregroundStyle(configuration.isOn ? Palette.blood : Palette.inkMuted)
                    .accessibilityHidden(true)
                configuration.label
                    .font(.footnote)
                    .foregroundStyle(Palette.ink)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.5)
        }
        .buttonStyle(.plain)
        .accessibilityValue(configuration.isOn ? "Ticked" : "Not ticked")
    }
}
