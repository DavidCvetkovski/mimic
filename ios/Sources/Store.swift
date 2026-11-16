import AVFoundation
import Combine
import Foundation
import MimicKit
import SwiftUI

/// Everything the app knows, in one observable place.
///
/// The engine runs in this process. There is no server and no Mac: the model,
/// the recordings and the synthesis are all on the phone, which is the entire
/// reason the app exists. So the model's state is the app's state.
@MainActor
final class Store: ObservableObject {

    enum Stage: Equatable {
        case checking
        case needsModel
        case downloading(fraction: Double, note: String)
        case loading
        case ready
        case failed(String)
    }

    @Published private(set) var stage: Stage = .checking
    @Published private(set) var voices: [String] = []
    /// Changing voice throws away whatever was made in the old one.
    ///
    /// Otherwise the transport still holds the previous voice's audio under the
    /// new voice's name, and play and "Speak it" do different things — the same
    /// confusion the Mac's save button had, in a different place.
    @Published var selected: String? {
        didSet {
            UserDefaults.standard.set(selected, forKey: "selectedVoice")
            guard oldValue != selected, oldValue != nil else { return }
            discardAudio()
        }
    }
    @Published private(set) var isSpeaking = false { didSet { updateScreenLock() } }
    @Published private(set) var progress = ""
    @Published private(set) var lastTiming = ""
    /// How long the passage is expected to be, so the bar has a length.
    @Published private(set) var estimate: Double = 0
    /// Seconds until there should be enough banked to start playing, counting
    /// down. Empty once playback has begun.
    @Published private(set) var waitLabel = ""

    /// How slowly this device generated last time, remembered between launches.
    ///
    /// The wait estimate needs a rate before any of this run has happened, and
    /// the only honest source is what this phone did before. A new install
    /// guesses, is wrong once, and is right afterwards.
    private var knownRealtimeFactor: Double {
        get {
            let stored = UserDefaults.standard.double(forKey: "realtimeFactor")
            return stored > 0 ? stored : 3.0
        }
        set {
            // Averaged with what we knew, so one unusual run does not throw it.
            let blended = (knownRealtimeFactor + newValue) / 2
            UserDefaults.standard.set(blended, forKey: "realtimeFactor")
        }
    }
    let player = StreamPlayer()

    /// SwiftUI observes this object, not the objects inside it. Without
    /// forwarding the player's changes the transport rendered once and then
    /// sat there: the position advanced, and nothing redrew.
    private var playerChanges: AnyCancellable?
    private var playingChanges: AnyCancellable?

    init() {
        text = UserDefaults.standard.string(forKey: "speechDraft") ?? Self.initialText
        selected = UserDefaults.standard.string(forKey: "selectedVoice")
        playerChanges = player.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        // Published values are announced before they change, so look once
        // the change has landed rather than at the value on its way out.
        playingChanges = player.$isPlaying.removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.updateScreenLock() }
            }
        }
    }
    private static let initialText = "Every word of this was spoken by a model running on my phone, in a voice it learned from fifteen seconds of me reading a paragraph aloud."
    @Published var text: String {
        didSet {
            UserDefaults.standard.set(text, forKey: "speechDraft")
            guard oldValue != text else { return }
            if isSpeaking || player.buffered > 0 { discardAudio() }
        }
    }
    private var renderedText = ""
    private var renderedVoice = ""
    private var activeRun: UUID?
    @Published var problem: String?

    private var runtime: Runtime?
    private var task: Task<Void, Never>?

    var home: URL {
        FileManager.default.urls(for: .applicationSupportDirectory,
                                 in: .userDomainMask)[0].appending(path: "Mimic")
    }
    var modelDirectory: URL { home.appending(path: "model") }
    var voicesDirectory: URL { home.appending(path: "voices") }
    var cacheDirectory: URL { home.appending(path: "cache") }
    var canRecord: Bool { ModelDownload.canRecord(at: modelDirectory) }
    var canWrite: Bool { ModelDownload.canWrite(at: modelDirectory) }

    /// How far the writer's download has got, when one is running.
    @Published private(set) var writerFraction: Double?

    /// Why the first download did not start, shown under its button.
    @Published private(set) var spaceProblem: String?

    // MARK: - Starting up

    func start() async {
        guard stage == .checking else { return }
        try? FileManager.default.createDirectory(at: voicesDirectory,
                                                 withIntermediateDirectories: true)
        // Both can be had again, so neither belongs in a backup. Applied on
        // every launch because installs from before 1.0 (6) made the folders
        // without it.
        for folder in [modelDirectory, cacheDirectory] {
            try? FileManager.default.createDirectory(at: folder,
                                                     withIntermediateDirectories: true)
            ModelDownload.keepOutOfBackups(folder)
        }
        guard ModelDownload.isComplete(at: modelDirectory) else {
            stage = .needsModel
            return
        }
        await load()
    }

    func download(_ files: [ModelDownload.File] = ModelDownload.speaking,
                  note: String = "") async {
        do {
            try ModelDownload.checkSpace(for: files, in: modelDirectory)
        } catch {
            // Nothing has started, so there is nothing to resume. From the
            // first screen, say it under the button that was just pressed.
            if stage == .needsModel {
                spaceProblem = error.localizedDescription
            } else {
                stage = .failed(error.localizedDescription)
            }
            return
        }
        spaceProblem = nil
        stage = .downloading(fraction: 0, note: note)
        do {
            try await fetch(files) { self.stage = .downloading(fraction: $0, note: note) }
            await load()
        } catch {
            stage = .failed(error.localizedDescription)
        }
    }

    // MARK: - While downloading

    /// Every download goes through here: the model, the cloning encoder and
    /// the writer.
    ///
    /// They run in the foreground, and a phone that locks halfway stops them.
    /// So the screen stays on while one runs, a short trip out of the app gets
    /// the half-minute iOS allows to finish what is in flight, and both go
    /// back to how they were when the last one ends, however it ended.
    private func fetch(_ files: [ModelDownload.File],
                       progress: (Double) -> Void) async throws {
        try ModelDownload.checkSpace(for: files, in: modelDirectory)
        downloadBegan()
        defer { downloadEnded() }
        for try await fraction in ModelDownload.run(into: modelDirectory, files: files) {
            progress(fraction)
        }
    }

    /// More than one can run at once: the writer carries on after its sheet
    /// is closed, and a voice can be saved meanwhile.
    private var downloadsRunning = 0
    private var backgroundGrace: UIBackgroundTaskIdentifier = .invalid

    /// Keep the screen on for as long as the app is making somebody wait.
    ///
    /// A phone locks itself after half a minute of nobody touching it, and
    /// everything here takes longer than that with nobody touching it: a
    /// download, saving a voice, generating a passage, and then listening to
    /// it. A lock ends all four — the app neither works nor plays in the
    /// background — and what it looked like was pressing Speak, putting the
    /// phone down, and coming back to a dark screen and silence. So the screen
    /// stays on while any of them is happening, and not a moment after.
    private func updateScreenLock() {
        let needed = downloadsRunning > 0 || isSpeaking || busy != nil || player.isPlaying
        guard UIApplication.shared.isIdleTimerDisabled != needed else { return }
        UIApplication.shared.isIdleTimerDisabled = needed
    }

    private func downloadBegan() {
        downloadsRunning += 1
        guard downloadsRunning == 1 else { return }
        updateScreenLock()
        // When the half-minute is up the connection goes with the app, and
        // ModelDownload tries the file again once the app is back.
        backgroundGrace = UIApplication.shared.beginBackgroundTask(withName: "Download") {
            [weak self] in
            MainActor.assumeIsolated { self?.endBackgroundGrace() }
        }
    }

    private func downloadEnded() {
        downloadsRunning = max(downloadsRunning - 1, 0)
        guard downloadsRunning == 0 else { return }
        updateScreenLock()
        endBackgroundGrace()
    }

    private func endBackgroundGrace() {
        guard backgroundGrace != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundGrace)
        backgroundGrace = .invalid
    }

    /// What to do after a failure, which is not always "load it again".
    ///
    /// A download that dies partway leaves an incomplete model, and loading
    /// that throws `modelMissing` — so a Try again wired to `load()` failed,
    /// set `.failed`, and offered Try again. The only way out was deleting the
    /// app. Which of the two is needed depends on what is on the disk.
    var recoveryNeedsDownload: Bool {
        !ModelDownload.isComplete(at: modelDirectory)
    }

    func retry() async {
        if recoveryNeedsDownload {
            await download()
        } else {
            await load()
        }
    }

    func load() async {
        stage = .loading
        let directories = (modelDirectory, voicesDirectory, cacheDirectory)
        // The performance-core count. Including the efficiency cores measurably
        // slows this down — see Runtime.recommendedThreads.
        let cores = Runtime.recommendedThreads
        do {
            // Off the main actor: this maps a gigabyte of weights and the UI
            // should keep drawing while it happens.
            let engine = try await Task.detached(priority: .userInitiated) {
                try Runtime(modelDirectory: directories.0,
                            voicesDirectory: directories.1, threads: cores,
                            cacheDirectory: directories.2)
            }.value
            runtime = engine
            refreshVoices()
            stage = .ready
        } catch {
            stage = .failed(error.localizedDescription)
        }
    }

    /// The library, with enough about each voice to list it.
    @Published private(set) var library: [VoiceStore.Summary] = []

    /// What the engine is doing instead of being available, if anything.
    ///
    /// Writing and registering both put the speech model down to make room —
    /// half a gigabyte each is what a phone terminates an app for. For those
    /// few seconds `runtime` is nil while the app still looks entirely ready,
    /// and `speak()` returned silently: you pressed Speak and nothing at all
    /// happened. The screen has to say so.
    @Published private(set) var busy: String? { didSet { updateScreenLock() } }

    /// Whether there is an engine to speak with right now.
    var canSpeak: Bool { runtime != nil && task == nil && busy == nil }

    func refreshVoices() {
        let store = runtime?.voices ?? VoiceStore(root: voicesDirectory)
        library = store.summaries()
        voices = library.map(\.name)
        if selected == nil || !voices.contains(selected!) { selected = voices.first }
    }

    /// Rename a voice. Returns why not, when it could not.
    func rename(_ name: String, to fresh: String) -> String? {
        let store = runtime?.voices ?? VoiceStore(root: voicesDirectory)
        do {
            try store.rename(name, to: fresh)
        } catch {
            return error.localizedDescription
        }
        // Audio cached under the old name is still this voice, but it is filed
        // under a name that no longer exists, so it would never be found again.
        runtime?.cache?.forget(voice: name)
        let wasSelected = selected == name
        refreshVoices()
        if wasSelected { selected = fresh.trimmingCharacters(in: .whitespacesAndNewlines) }
        return nil
    }

    // MARK: - Speaking

    /// Speak, a sentence at a time, playing as soon as it is safe to.
    ///
    /// Generation runs slower than real time, so waiting for the whole passage
    /// means waiting longer than it takes to say. Playing too early means
    /// running dry mid-sentence. StreamPlayer.shouldStart is the arithmetic
    /// that separates the two.
    func speak() {
        guard canSpeak, let runtime, let voice = selected, !isSpeaking else { return }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }

        isSpeaking = true
        problem = nil
        lastTiming = ""
        estimate = Runtime.estimate(words)
        player.reset()
        renderedText = words
        renderedVoice = voice
        let run = UUID()
        activeRun = run

        // Tell them how long before they can press play, and count it down —
        // unless this passage is already on disk, in which case there is no
        // wait to announce and a countdown would only flash and vanish.
        let options = Self.speechOptions
        let heardBefore = runtime.cache?.has(text: words, voice: voice,
                                             seed: options.seed) ?? false
        progress = "about \(Int(estimate.rounded()))s of audio"
        if !heardBefore {
            startWaitCountdown(from: StreamPlayer.waitEstimate(
                forSeconds: estimate, realtimeFactor: knownRealtimeFactor))
        }

        let cancel = CancelBox()
        let rate = runtime.manifest.sampleRate
        let began = Date()

        task = Task { [weak self] in
            defer {
                if let self {
                    self.task = nil
                    if self.activeRun == run {
                        self.isSpeaking = false
                        self.progress = ""
                        self.stopWaitCountdown()
                        self.activeRun = nil
                    }
                    if self.busy == "Stopping…" { self.busy = nil }
                }
            }
            do {
                try await Task.detached(priority: .userInitiated) { [weak self] in
                    var worstRtf = 1.2
                    try runtime.synthesizeStream(text: words, voice: voice,
                                                 options: options,
                                                 shouldCancel: { cancel.isCancelled }) { chunk in
                        guard !cancel.isCancelled else { return false }
                        worstRtf = max(worstRtf, chunk.realtimeFactor)
                        let measuredRate = worstRtf
                        // Deliver in order, and finish each delivery before declaring
                        // synthesis complete. A cancelled run can never revive playback.
                        DispatchQueue.main.sync { [weak self] in
                            MainActor.assumeIsolated {
                                guard let self, self.activeRun == run,
                                      !cancel.isCancelled else { return }
                                self.player.append(chunk.samples, sampleRate: rate)
                                self.progress = "sentence \(chunk.index + 1) of \(chunk.of)"
                                if !self.player.isPlaying, self.player.allowsAutomaticPlayback,
                                   StreamPlayer.shouldStart(
                                       buffered: self.player.buffered,
                                       estimate: max(self.estimate, self.player.buffered),
                                       realtimeFactor: measuredRate) {
                                    self.player.play()
                                }
                                if self.player.isPlaying { self.stopWaitCountdown() }
                            }
                        }
                        return !cancel.isCancelled
                    }
                }.value

                guard let self, self.activeRun == run, !cancel.isCancelled else { return }
                self.player.isComplete = true
                if !self.player.isPlaying, self.player.allowsAutomaticPlayback { self.player.play() }
                let elapsed = Date().timeIntervalSince(began)
                self.stopWaitCountdown()
                guard !heardBefore else {
                    self.lastTiming = "played from cache"
                    return
                }
                let measured = elapsed / max(self.player.buffered, 0.01)
                self.knownRealtimeFactor = measured
                self.lastTiming = String(
                    format: "%.1fs for %.1fs of audio · %.2f× real time",
                    elapsed, self.player.buffered, measured)
            } catch {
                guard let self, self.activeRun == run, !cancel.isCancelled else { return }
                self.player.reset()
                self.problem = error.localizedDescription
            }
        }
        self.cancel = cancel
    }

    private var cancel: CancelBox?
    private var countdown: Timer?

    /// How much this phone has to work with, in gigabytes.
    ///
    /// Generating and cloning both hold a model and its working memory at
    /// once, and iOS ends an app that asks for more than its share without a
    /// word. An older iPhone's share is about half a newer one's, so it is
    /// given less to hold at a time rather than the same and a crash. (A
    /// phone reports a little under what it is sold as: about 7.5 for 8 GB,
    /// 5.6 for 6 and 3.7 for 4, which is why the lines are drawn between.)
    static let memory = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824

    static var speechOptions: Runtime.Options {
        var options = Runtime.Options()
        if memory < 4.5 { options.chunkLimit = 70 }
        return options
    }

    private func startWaitCountdown(from seconds: Double) {
        countdown?.invalidate()
        guard seconds > 1 else { waitLabel = ""; return }
        let until = Date().addingTimeInterval(seconds)
        waitLabel = Store.waitPhrase(seconds)
        countdown = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // It stops the moment there is sound, however the estimate did.
                if self.player.isPlaying || !self.player.allowsAutomaticPlayback || !self.isSpeaking {
                    self.stopWaitCountdown()
                    return
                }
                let left = until.timeIntervalSinceNow
                guard left > 0 else {
                    // The estimate has been spent and there is still no sound.
                    // "Any moment now" would sit there indefinitely saying
                    // nothing, so hand the line back to the sentence count,
                    // which is not a guess and does not stop moving.
                    self.stopWaitCountdown()
                    return
                }
                self.waitLabel = Store.waitPhrase(left)
            }
        }
    }

    private func stopWaitCountdown() {
        countdown?.invalidate()
        countdown = nil
        waitLabel = ""
    }

    /// Deliberately vague. A countdown to the second invites people to notice
    /// when it is wrong, and it will be.
    static func waitPhrase(_ seconds: Double) -> String {
        switch seconds {
        case ..<10:  return "playing in a few seconds"
        case ..<25:  return "playing in about \(Int((seconds / 5).rounded()) * 5) seconds"
        case ..<70:  return "playing in about \(Int((seconds / 10).rounded()) * 10) seconds"
        default:     return "playing in a minute or two"
        }
    }

    /// Stop, and forget: the transport goes away rather than sitting at zero
    /// describing audio that is no longer there.
    private func discardAudio() {
        cancel?.cancel()
        task?.cancel()
        activeRun = nil
        if task != nil { busy = "Stopping…" }
        stopWaitCountdown()
        player.reset()
        isSpeaking = false
        progress = ""
        lastTiming = ""
        problem = nil
    }

    func stopSpeaking() {
        discardAudio()
    }

    // MARK: - Cloning

    /// Register a recording as a new voice, on the phone.
    ///
    /// Needs the codec encoder, which is downloaded on demand rather than up
    /// front: it is 400 MB that someone who only imports a voice never needs.
    func register(name: String, samples: [Float], sampleRate: Int,
                  transcript: String) async throws {
        guard canSpeak else { throw MimicError.inference("Wait for the voice model to finish its current task.") }
        if let issue = VoiceStore.problem(withName: name) { throw MimicError.badVoice(issue) }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !voices.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) else {
            throw MimicError.badVoice("There is already a voice called \(clean). Choose another name.")
        }
        // Keep the recording sheet mounted while fetching its optional encoder.
        // Changing the app's startup stage here used to destroy the unsaved recording.
        busy = "Getting the cloning model…"
        if !canRecord {
            do {
                try await fetch(ModelDownload.recording) {
                    self.busy = "Getting the cloning model… \(Int($0 * 100))%"
                }
            } catch {
                busy = nil
                throw error
            }
        }
        player.pause()
        // Put the speaking model down before picking the encoder up.
        //
        // The three speaking graphs are about 560 MB and the encoder another
        // 400, and holding both at once is what a phone terminates an app for
        // — which is exactly what it did. They are never needed together:
        // registration reads a recording, and nothing is being spoken while it
        // does. Reloading afterwards costs a couple of seconds, spent behind
        // the "Saving…" the sheet is already showing.
        runtime = nil
        busy = "Saving the voice"

        let directories = (modelDirectory, voicesDirectory)
        do {
            try await Task.detached(priority: .userInitiated) {
                let registrar = try Registrar(modelDirectory: directories.0,
                                              voicesDirectory: directories.1)
                try registrar.register(name: clean, samples: samples,
                                       sampleRate: sampleRate, transcript: transcript)
            }.value
        } catch {
            await reloadEngine()        // failed or not, the app still speaks
            throw error
        }
        await reloadEngine()
        refreshVoices()
        selected = clean
    }

    // MARK: - What is on the disk

    struct Sizes {
        var model = 0
        var voices = 0
        var cache = 0
        var writer = 0
    }

    func sizes() -> Sizes {
        var found = Sizes()
        found.voices = Store.bytes(under: voicesDirectory)
        found.cache = Store.bytes(under: cacheDirectory)
        // The writer is counted separately although it sits beside the speech
        // model: it is the one part somebody might reasonably want back.
        let writerFiles = ModelDownload.writing.map { modelDirectory.appending(path: $0.local) }
        found.writer = writerFiles.reduce(0) { $0 + Store.bytes(of: $1) }
        found.model = max(Store.bytes(under: modelDirectory) - found.writer, 0)
        return found
    }

    private static func bytes(of file: URL) -> Int {
        (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    private static func bytes(under directory: URL) -> Int {
        guard let walker = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total = 0
        for case let url as URL in walker { total += bytes(of: url) }
        return total
    }

    func clearCache() {
        runtime?.cache?.empty()
    }

    /// Remove the writing model, leaving everything else alone.
    func removeWriter() {
        guard writerFraction == nil, busy == nil else { return }
        for file in ModelDownload.writing {
            try? FileManager.default.removeItem(at: modelDirectory.appending(path: file.local))
        }
        objectWillChange.send()
    }

    /// Surface a problem in the one status line the controls already have.
    func report(_ what: String) { problem = what }

    // MARK: - Saving it somewhere

    /// True once there is a finished passage worth exporting.
    var canExport: Bool { player.isComplete && player.buffered > 0 }

    /// Write the audio out, and hand back the file for the share sheet.
    func exportAudio() async throws -> URL {
        guard canExport else { throw MimicError.inference("Finish a passage before saving it.") }
        let name = Export.fileName(for: renderedText, voice: renderedVoice, extension: "m4a")
        let url = FileManager.default.temporaryDirectory.appending(path: name)
        let samples = player.samples
        let rate = player.sampleRate
        try await Task.detached(priority: .userInitiated) {
            try Export.m4a(samples: samples, sampleRate: rate, to: url)
        }.value
        return url
    }

    /// The same audio over a black picture, for the places that take video and
    /// not sound.
    func exportVideo() async throws -> URL {
        guard canExport else { throw MimicError.inference("Finish a passage before saving it.") }
        let name = Export.fileName(for: renderedText, voice: renderedVoice, extension: "mp4")
        let url = FileManager.default.temporaryDirectory.appending(path: name)
        try await Export.video(samples: player.samples, sampleRate: player.sampleRate, to: url)
        return url
    }

    // MARK: - Writing

    /// Fetch the writing model, on request and never otherwise.
    func downloadWriter() async throws {
        guard writerFraction == nil else { return }
        try ModelDownload.checkSpace(for: ModelDownload.writing, in: modelDirectory)
        writerFraction = 0
        defer { writerFraction = nil }
        try await fetch(ModelDownload.writing) { self.writerFraction = $0 }
    }

    /// Write something, with the model that is on this phone.
    ///
    /// The speaking model goes down first and comes back afterwards, for the
    /// same reason registration does it: half a gigabyte of writer on top of
    /// half a gigabyte of speech is what a phone kills an app for. Nothing is
    /// being spoken while something is being written, so the two never need to
    /// be resident together — and the reload happens in the background, while
    /// there is a passage on screen to read.
    func write(_ ask: String, system: String) async throws -> String {
        guard canWrite else { throw MimicError.modelMissing("writer.onnx") }
        guard canSpeak else { throw MimicError.inference("Wait for the voice model to finish its current task.") }
        player.pause()
        let directory = modelDirectory
        let cores = Runtime.recommendedThreads
        runtime = nil
        busy = "Writing — the voice is back in a moment"

        defer { Task { await self.reloadEngine() } }
        return try await Task.detached(priority: .userInitiated) {
            let author = try Author(modelDirectory: directory, threads: cores)
            return try author.write(system: system, user: ask)
        }.value
    }

    /// Rebuild the engine without disturbing `stage`.
    ///
    /// Deliberately not `load()`: that moves the app to its loading screen,
    /// which would tear down the view presenting the sheet this is called from.
    private func reloadEngine() async {
        let directories = (modelDirectory, voicesDirectory, cacheDirectory)
        let cores = Runtime.recommendedThreads
        runtime = try? await Task.detached(priority: .userInitiated) {
            try Runtime(modelDirectory: directories.0, voicesDirectory: directories.1,
                        threads: cores, cacheDirectory: directories.2)
        }.value
        busy = nil
        if runtime == nil {
            problem = "The voice model could not reload. Try loading it again."
        }
    }

    var needsEngineRecovery: Bool { runtime == nil && busy == nil && stage == .ready }

    func recoverSpeech() async {
        guard needsEngineRecovery else { return }
        problem = nil
        busy = "Loading the voice model…"
        await reloadEngine()
    }

    @discardableResult
    func delete(_ name: String) -> String? {
        do {
            try VoiceStore(root: voicesDirectory).delete(name)
        } catch {
            return error.localizedDescription
        }
        // Otherwise a new voice recorded under the same name would answer with
        // this one's audio.
        runtime?.cache?.forget(voice: name)
        refreshVoices()
        return nil
    }
}

/// A cancellation flag that can be read from the synthesis thread.
final class CancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return flag
    }
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        flag = true
    }
}
