import Foundation
import Hub
import Tokenizers
import OnnxRuntimeBindings

/// The engine: text and a voice in, audio out, entirely on the device.
///
/// A port of the reference Python implementation. The structure is deliberately
/// the same — two autoregressive branches, a slow one choosing a semantic token
/// per frame and a fast one filling in that frame's ten codebooks — so the two
/// can be read side by side when one of them is wrong.
public final class Runtime {

    public struct Options: Sendable {
        public var maxNewTokens: Int = 1024
        public var temperature: Float = 0.7
        public var topP: Float = 0.9
        public var topK: Int = 50
        public var seed: UInt64 = 42
        /// The longest run of text generated in one go, in characters.
        ///
        /// Memory follows it: the decoder holds a whole chunk at once, so a
        /// device with less to spare asks for shorter ones and gets a few
        /// more breaths in a long sentence in return.
        public var chunkLimit: Int = 110
        public init() {}
    }

    public let manifest: Manifest
    public let voices: VoiceStore

    private let environment: ORT.Env
    private let slow: ORT.Session
    private let fast: ORT.Session
    private let decoder: ORT.Session
    private let prompts: PromptBuilder

    /// Every semantic token the model may emit, plus the stop token. Built once
    /// — it is four thousand entries and was being rebuilt for every frame,
    /// twenty-one times a second.
    private let allowedSemantic: [Int]

    /// Where the time goes, when MIMIC_PROFILE is set. Off by default and free
    /// when off — measuring the wrong thing confidently is how the last two
    /// optimisations were chosen, so this exists to stop that happening again.
    struct Profile {
        var slow = 0.0, fast = 0.0, sample = 0.0, decode = 0.0
        var slowCalls = 0, fastCalls = 0
        var description: String {
            let total = slow + fast + sample + decode
            func share(_ part: Double) -> String {
                String(format: "%5.1fs (%2.0f%%)", part, total > 0 ? part / total * 100 : 0)
            }
            return """
              slow AR   \(share(slow))  over \(slowCalls) calls
              fast AR   \(share(fast))  over \(fastCalls) calls
              sampling  \(share(sample))
              decode    \(share(decode))
            """
        }
    }
    public private(set) var profiling = ProcessInfo.processInfo.environment["MIMIC_PROFILE"] != nil
    var profile = Profile()
    public var profileReport: String { profile.description }

    /// Where finished passages are kept, when the caller wants them kept.
    public let cache: AudioCache?

    public init(modelDirectory: URL, voicesDirectory: URL, threads: Int = 4,
                cacheDirectory: URL? = nil) throws {
        cache = cacheDirectory.map { AudioCache(directory: $0) }
        guard FileManager.default.fileExists(
            atPath: modelDirectory.appending(path: "runtime_manifest.json").path) else {
            throw MimicError.modelMissing("no runtime_manifest.json in \(modelDirectory.path)")
        }
        manifest = try Manifest.load(from: modelDirectory)
        voices = VoiceStore(root: voicesDirectory, numCodebooks: manifest.numCodebooks)

        environment = try ORT.Env()
        let env = environment
        func session(_ name: String, coreML: Bool = false) throws -> ORT.Session {
            let path = modelDirectory.appending(path: name).path
            guard FileManager.default.fileExists(atPath: path) else {
                throw MimicError.modelMissing(name)
            }
            return try ORT.Session(env: env, path: path, threads: threads, coreML: coreML)
        }
        slow = try session("slow_ar_int4.onnx")
        fast = try session("fast_ar_int4.onnx")
        // CPU. CoreML was tried for the decoder — it is dense convolution and
        // looks like an ideal candidate — and it fails at run time with
        // "Unable to compute the prediction using a neural network model".
        // The fp16 graph is not something the CoreML EP can take. ORT.Session
        // keeps the plumbing for it, since another model may fare better.
        decoder = try session("codec_decoder_fp16.onnx")

        prompts = PromptBuilder(
            tokenizer: try Runtime.loadTokenizer(from: modelDirectory),
            semanticBeginID: manifest.semanticBeginID,
            numCodebooks: manifest.numCodebooks)
        allowedSemantic = Array(manifest.semanticBeginID...manifest.semanticEndID)
                        + [manifest.imEndID]
    }

    /// Load the tokenizer that ships beside the weights.
    ///
    /// swift-transformers expects a tokenizer_config.json alongside
    /// tokenizer.json, and the export ships only the latter. The stand-in below
    /// names Qwen2Tokenizer, which is what this vocabulary is — 151,643 entries
    /// with Qwen's control tokens — and which swift-transformers maps to its
    /// byte-level BPE. Naming it is not optional: the loader refuses a config
    /// without a tokenizer_class rather than guessing.
    ///
    /// Using the shipped tokenizer.json rather than reimplementing the vocabulary
    /// is the whole point — the two sides cannot then disagree about what a
    /// prompt tokenises to, and the test suite checks that they do not.
    static func loadTokenizer(from modelDirectory: URL) throws -> any Tokenizer {
        let file = modelDirectory.appending(path: "tokenizer/tokenizer.json")
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw MimicError.modelMissing("tokenizer/tokenizer.json")
        }
        let data = try JSONDecoder().decode(Config.self, from: Data(contentsOf: file))
        let stand_in = #"{"tokenizer_class": "Qwen2Tokenizer"}"#
        let config = try JSONDecoder().decode(Config.self, from: Data(stand_in.utf8))
        return try AutoTokenizer.from(tokenizerConfig: config, tokenizerData: data)
    }

    // MARK: - Generation

    /// Codec frames for one passage. `onFrame` is called as each is produced,
    /// which is what lets a UI show progress on something that takes longer to
    /// make than it does to play.
    public func generate(text: String, voice voiceName: String,
                         options: Options = Options(),
                         onFrame: ((Int) -> Bool)? = nil) throws -> [[Int32]] {
        let voice = try voices.load(voiceName)
        guard voice.codes.allSatisfy({ $0.allSatisfy { $0 >= 0 && $0 < manifest.codebookSize } }) else {
            throw MimicError.badVoice("the voice contains codes outside this model's range")
        }
        let prompt = try prompts.build(target: text, voice: voice)
        let promptLength = prompt[0].count
        guard promptLength < manifest.maxSeqLen else {
            throw MimicError.inference(
                "prompt is \(promptLength) tokens, over the \(manifest.maxSeqLen) limit")
        }
        let budget = min(options.maxNewTokens, manifest.maxSeqLen - promptLength)

        var sampler = Sampler(seed: options.seed)
        let slowCache = try KVCache(layers: manifest.numLayers,
                                    heads: manifest.nLocalHeads,
                                    sequence: manifest.maxSeqLen,
                                    dim: manifest.headDim)
        // Built once and cleared per frame rather than rebuilt: the fast branch
        // runs for every frame, and allocating its eight tensors twenty-one
        // times a second is pure waste.
        let fastCache = try KVCache(layers: manifest.numFastLayers,
                                    heads: manifest.fastNLocalHeads,
                                    sequence: manifest.numCodebooks,
                                    dim: manifest.fastHeadDim)

        // The whole prompt in one pass, then one token at a time.
        var (logits, hidden) = try slowStep(
            codes: prompt.flatMap { $0 },
            shape: [1, manifest.numCodebooks + 1, promptLength],
            positions: Array(0..<promptLength),
            cache: slowCache)

        var frames: [[Int32]] = []
        var recent: [Int] = []

        for step in 0..<budget {
            let sampledAt = profiling ? Date() : nil
            let semantic = sampleSemantic(logits: logits, recent: recent,
                                          options: options, sampler: &sampler)
            if let sampledAt { profile.sample += Date().timeIntervalSince(sampledAt) }
            if semantic == manifest.imEndID { break }
            recent.append(semantic)
            if recent.count > 10 { recent.removeFirst(recent.count - 10) }

            // The fast branch starts fresh for every frame: its cache spans
            // the ten codebooks of this frame only, not the sequence.
            fastCache.clear()
            _ = try fastStep(hidden: hidden, token: 0, useHidden: true,
                             position: 0, cache: fastCache)

            var token = min(max(semantic - manifest.semanticBeginID, 0),
                            manifest.codebookSize - 1)
            var codebooks: [Int32] = [Int32(token)]
            for position in 1..<manifest.numCodebooks {
                let fastLogits = try fastStep(hidden: hidden, token: token, useHidden: false,
                                              position: position, cache: fastCache)
                let pickedAt = profiling ? Date() : nil
                token = sampler.pick(from: fastLogits, temperature: options.temperature,
                                     topP: options.topP, topK: options.topK)
                if let pickedAt { profile.sample += Date().timeIntervalSince(pickedAt) }
                codebooks.append(Int32(token))
            }
            frames.append(codebooks)
            if onFrame?(frames.count) == false { break }
            if step + 1 >= budget { break }

            // Feed this frame back: the semantic token on row zero, its
            // codebooks beneath it.
            let column = [Int64(semantic)] + codebooks.map(Int64.init)
            (logits, hidden) = try slowStep(
                codes: column,
                shape: [1, manifest.numCodebooks + 1, 1],
                positions: [promptLength + step],
                cache: slowCache)
        }

        guard !frames.isEmpty else {
            throw MimicError.inference("the model produced no audio frames")
        }
        return frames
    }

    /// Codec frames to a waveform.
    public func decode(frames: [[Int32]]) throws -> [Float] {
        let codebooks = manifest.numCodebooks
        var flat = [Int64](repeating: 0, count: codebooks * frames.count)
        for (index, frame) in frames.enumerated() {
            for book in 0..<codebooks {
                flat[book * frames.count + index] = Int64(frame[book])
            }
        }
        let began = profiling ? Date() : nil
        defer { if let began { profile.decode += Date().timeIntervalSince(began) } }
        let input = try ORT.Value.int64(flat, shape: [1, codebooks, frames.count])
        guard let audio = try decoder.run(["codes": input]).first else {
            throw MimicError.inference("the decoder returned nothing")
        }
        return audio.floats()
    }

    public func synthesize(text: String, voice: String,
                           options: Options = Options(),
                           onFrame: ((Int) -> Bool)? = nil) throws -> [Float] {
        try decode(frames: generate(text: text, voice: voice,
                                    options: options, onFrame: onFrame))
    }

    /// One sentence's worth of finished audio.
    public struct Chunk: Sendable {
        public let samples: [Float]
        public let index: Int
        public let of: Int
        /// Seconds of audio produced so far, across every chunk.
        public let seconds: Double
        /// How much slower than real time generation is running, so far.
        public let realtimeFactor: Double
        /// Read back rather than generated, so `realtimeFactor` measures a disk
        /// read and says nothing about how fast this machine synthesises.
        public var cached = false
    }

    /// Render a sentence at a time, handing each back as it is finished.
    ///
    /// Generation is slower than real time, so waiting for a whole paragraph
    /// means waiting longer than it takes to say. A sentence at a time turns
    /// that into a short wait and then continuous sound — and unlike the codec's
    /// own chunked decoder, which re-decodes a rolling window and costs about
    /// twice the throughput, each sentence here is a clean one-shot render.
    ///
    /// Return false from `onChunk` to stop.
    public func synthesizeStream(text: String, voice: String,
                                 options: Options = Options(),
                                 shouldCancel: (() -> Bool)? = nil,
                                 onChunk: (Chunk) -> Bool) throws {
        if shouldCancel?() == true { throw CancellationError() }
        // Heard before, and deterministic, so it is the same audio rather than
        // audio like it. Handed back whole: there is nothing to stream when
        // there is nothing left to wait for.
        if let cache, let hit = cache.read(text: text, voice: voice, seed: options.seed) {
            _ = onChunk(Chunk(samples: hit, index: 0, of: 1,
                              seconds: Double(hit.count) / Double(manifest.sampleRate),
                              realtimeFactor: 0, cached: true))
            return
        }

        let parts = Runtime.split(text, limit: options.chunkLimit)
        let began = Date()
        var seconds = 0.0
        var everything: [Float] = []
        let silence = [Float](repeating: 0, count: Int(Double(manifest.sampleRate) * 0.18))

        // Sentence by sentence, in order, on one thread.
        //
        // Decoding was tried on a background thread, overlapping the next
        // sentence's generation — it is 44% of the work, and an autoregressive
        // loop looks like it should leave cores idle. It does not: overlapping
        // left the wall clock unchanged and pushed the slow branch from 10.6s
        // to 15.7s, because the two were competing for the same cores all
        // along. The threading, the ordering buffer and the locks bought
        // nothing, so they are not here.
        for (index, part) in parts.enumerated() {
            if shouldCancel?() == true { throw CancellationError() }
            let frames = try generate(text: part, voice: voice, options: options,
                                      onFrame: { _ in shouldCancel?() != true })
            // Cancellation is checked per frame, before the expensive decode,
            // so Stop does not keep generating an entire sentence in the background.
            if shouldCancel?() == true { throw CancellationError() }
            var samples = try decode(frames: frames)
            if shouldCancel?() == true { throw CancellationError() }
            // A breath between sentences, or they run together.
            if index < parts.count - 1 { samples.append(contentsOf: silence) }
            seconds += Double(samples.count) / Double(manifest.sampleRate)
            everything.append(contentsOf: samples)
            let elapsed = Date().timeIntervalSince(began)
            let carryOn = onChunk(Chunk(samples: samples, index: index, of: parts.count,
                                        seconds: seconds,
                                        realtimeFactor: elapsed / max(seconds, 0.01)))
            // Stopped early, so what exists is not the passage — caching it
            // would answer a later request with half a sentence.
            if !carryOn { return }
        }
        cache?.write(everything, text: text, voice: voice,
                     seed: options.seed, sampleRate: manifest.sampleRate)
    }

    /// Roughly how many seconds of speech some text will make.
    ///
    /// Fitted against measured output: worst case about 1.3s out over a
    /// twenty-second line, which is accurate enough to size a progress bar and
    /// to decide when it is safe to start playing.
    public static func estimate(_ text: String) -> Double {
        let length = text.split(whereSeparator: \.isWhitespace).joined(separator: " ").count
        return max(0.3, 0.0647 * Double(length) + 0.089)
    }

    /// Where to cut a sentence too long to say in one go.
    ///
    /// Anywhere is not the answer. The model reads the whole chunk to decide
    /// its prosody, so a cut in the middle of a clause restarts the intonation
    /// mid-phrase and the join is audible: "…or to take arms" and "against a
    /// sea of troubles" arrive as two half-read fragments rather than one
    /// sentence. Any space was exactly what it used to pick.
    ///
    /// So it breaks where a speaker breathes. The last clause mark before the
    /// limit is best; failing that the first one just after it, because
    /// overshooting a little is cheaper than a seam in the middle of a phrase.
    /// A break very near the start is refused — it would leave a three-word
    /// fragment and the rest still oversized. Only a long run with no clause
    /// mark at all falls back to a space, which is where this began.
    static func clauseBreak(in sentence: String, preferring limit: Int,
                            overshoot: Int = 60) -> String.Index {
        let characters = Array(sentence)
        let marks: Set<Character> = [",", ";", ":", "\u{2014}", "\u{2013}"]

        // Just after a clause mark that is actually followed by a space, so a
        // decimal point or a comma inside a number is not a place to breathe.
        var breaks: [Int] = []
        for index in characters.indices.dropLast()
        where marks.contains(characters[index]) && characters[index + 1] == " " {
            breaks.append(index + 1)
        }

        let earliest = max(24, limit / 3)
        if let before = breaks.last(where: { $0 <= limit && $0 >= earliest }) {
            return sentence.index(sentence.startIndex, offsetBy: before)
        }
        if let after = breaks.first(where: { $0 > limit && $0 <= limit + overshoot }) {
            return sentence.index(sentence.startIndex, offsetBy: after)
        }
        // Nothing to breathe at: the old behaviour, a word boundary inside the
        // limit, and a hard cut only if there is not even one of those.
        if let space = characters[..<min(limit, characters.count)].lastIndex(of: " ") {
            return sentence.index(sentence.startIndex, offsetBy: space)
        }
        return sentence.index(sentence.startIndex,
                              offsetBy: min(limit, characters.count))
    }

    /// Break a passage where a speaker would pause.
    ///
    /// Short enough that the first piece is ready quickly, long enough that the
    /// model still has a phrase to work with — it uses the whole chunk for
    /// prosody, so splitting per clause makes the result sound clipped.
    static func split(_ text: String, limit: Int = 110) -> [String] {
        let flattened = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !flattened.isEmpty else { return [] }

        var sentences: [String] = []
        var current = ""
        for character in flattened {
            current.append(character)
            if ".!?;:".contains(character) {
                sentences.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty {
            sentences.append(current.trimmingCharacters(in: .whitespaces))
        }

        var parts: [String] = []
        var packed = ""
        for var sentence in sentences {
            while sentence.count > limit {         // one very long clause
                // Whatever is already packed comes first. Without this the
                // fragments of a long sentence were appended straight to the
                // output while an earlier, shorter sentence was still sitting
                // in `packed` waiting for company — so it came out afterwards,
                // and the passage was spoken in the wrong order.
                if !packed.isEmpty {
                    parts.append(packed)
                    packed = ""
                }
                let cut = Runtime.clauseBreak(in: sentence, preferring: limit)
                parts.append(String(sentence[..<cut]).trimmingCharacters(in: .whitespaces))
                sentence = String(sentence[cut...]).trimmingCharacters(in: .whitespaces)
            }
            if !packed.isEmpty, packed.count + sentence.count + 1 > limit {
                parts.append(packed)
                packed = sentence
            } else {
                packed = packed.isEmpty ? sentence : packed + " " + sentence
            }
        }
        if !packed.isEmpty { parts.append(packed) }
        return parts.filter { !$0.isEmpty }
    }

    // MARK: - The two branches

    /// Returns the logits for the last position, and its hidden state.
    private func slowStep(codes: [Int64], shape: [Int], positions: [Int],
                          cache: KVCache) throws -> ([Float], [Float16]) {
        var inputs: [String: ORT.Value] = [
            "codes": try ORT.Value.int64(codes, shape: shape),
            "input_pos": try ORT.Value.int64(positions.map(Int64.init),
                                          shape: [positions.count]),
        ]
        for layer in 0..<manifest.numLayers {
            inputs["cache_key_\(layer)"] = cache.value(at: 2 * layer)
            inputs["cache_value_\(layer)"] = cache.value(at: 2 * layer + 1)
        }
        let began = profiling ? Date() : nil
        let outputs = try slow.run(inputs)
        if let began { profile.slow += Date().timeIntervalSince(began); profile.slowCalls += 1 }

        // The first two outputs are logits and hidden state; the rest are the
        // cache slices for the positions just processed, in layer order.
        guard outputs.count >= 2 + manifest.numLayers * 2 else {
            throw MimicError.inference("the slow branch returned \(outputs.count) outputs")
        }
        for layer in 0..<(manifest.numLayers * 2) {
            cache.update(index: layer, positions: positions,
                         delta: outputs[2 + layer].float16s())
        }

        // Only the last position matters: the rest is prompt the model has
        // already been told about.
        let logits = outputs[0].floats()
        let width = outputs[0].shape.last ?? logits.count
        let hidden = outputs[1].float16s()
        let hiddenWidth = outputs[1].shape.last ?? hidden.count
        return (Array(logits.suffix(width)), Array(hidden.suffix(hiddenWidth)))
    }

    private func fastStep(hidden: [Float16], token: Int, useHidden: Bool,
                          position: Int, cache: KVCache) throws -> [Float] {
        var inputs: [String: ORT.Value] = [
            "slow_hidden": try ORT.Value.float16(hidden, shape: [1, 1, hidden.count]),
            "token_id": try ORT.Value.int64([Int64(token)], shape: [1, 1]),
            "use_slow_hidden": try ORT.Value.bool([useHidden], shape: [1]),
            "input_pos": try ORT.Value.int64([Int64(position)], shape: [1]),
        ]
        for layer in 0..<manifest.numFastLayers {
            inputs["cache_key_\(layer)"] = cache.value(at: 2 * layer)
            inputs["cache_value_\(layer)"] = cache.value(at: 2 * layer + 1)
        }
        let began = profiling ? Date() : nil
        let outputs = try fast.run(inputs)
        if let began { profile.fast += Date().timeIntervalSince(began); profile.fastCalls += 1 }
        guard outputs.count >= 1 + manifest.numFastLayers * 2 else {
            throw MimicError.inference("the fast branch returned \(outputs.count) outputs")
        }
        for layer in 0..<(manifest.numFastLayers * 2) {
            cache.update(index: layer, positions: [position],
                         delta: outputs[1 + layer].float16s())
        }
        let logits = outputs[0].floats()
        let width = outputs[0].shape.last ?? logits.count
        return Array(logits.suffix(width))
    }

    /// Choose the next semantic token.
    ///
    /// Two draws: one at the requested temperature and one hotter. If the
    /// cooler choice repeats something from the last ten frames the hotter one
    /// is used instead — without it the model falls into loops, repeating a
    /// syllable until it runs out of budget.
    private func sampleSemantic(logits: [Float], recent: [Int],
                                options: Options, sampler: inout Sampler) -> Int {
        let begin = manifest.semanticBeginID
        let end = manifest.semanticEndID
        let allowed = allowedSemantic

        let usable = manifest.slowLogitsLayout == "semantic_then_eos"
            ? logits
            : allowed.map { logits.indices.contains($0) ? logits[$0] : -.infinity }

        let normalIndex = sampler.pick(from: usable, temperature: options.temperature,
                                       topP: options.topP, topK: options.topK)
        let hotIndex = sampler.pick(from: usable, temperature: 1.0,
                                    topP: 0.9, topK: options.topK)
        let normal = allowed[min(normalIndex, allowed.count - 1)]
        let hot = allowed[min(hotIndex, allowed.count - 1)]
        if normal >= begin, normal <= end, recent.contains(normal) { return hot }
        return normal
    }
}

public extension Runtime {
    /// How many threads to give the runtime.
    ///
    /// The performance-core count, not the total. Apple silicon reports its
    /// efficiency cores in `activeProcessorCount`, and handing them work is
    /// actively harmful here: measured on an M5, going from four threads to
    /// ten took the slow branch from 6.8s to 13.9s — the fast cores end up
    /// waiting on the slow ones at every synchronisation point.
    ///
    ///     threads   2      4      6      8     10
    ///     RTF     3.38x  2.86x  3.04x  3.93x  4.98x
    ///
    /// Same question on a phone, same answer: an iPhone has two performance
    /// cores among six.
    static var recommendedThreads: Int {
        var count = 0
        var size = MemoryLayout<Int>.size
        if sysctlbyname("hw.perflevel0.logicalcpu", &count, &size, nil, 0) == 0, count > 0 {
            return count
        }
        // Older chips report no performance levels because every core is one.
        return max(2, ProcessInfo.processInfo.activeProcessorCount)
    }
}
