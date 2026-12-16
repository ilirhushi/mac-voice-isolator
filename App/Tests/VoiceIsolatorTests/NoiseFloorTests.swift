import XCTest
@testable import VoiceIsolator

/// The noise model may pull anything down by at most
/// `Processor.noiseAttenuationLimitDB`: past that it ducks speech that
/// overlaps loud noise, which sounds like the voice dropping out.
final class NoiseFloorTests: XCTestCase {
    static let rate = 48000
    private var model: URL!

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Vendor/models")
        guard let m = ModelFiles.at(directory: dir) else {
            XCTFail("Models missing in \(dir.path); run scripts/fetch-deps.sh")
            throw XCTSkip("no models")
        }
        model = m.noise
    }

    /// The dry mix only caps the model if it lines up sample-exactly; a model
    /// update that changes the delay must fail here, not smear the audio.
    func testModelDelayMatchesForEveryLatencySetting() throws {
        let speech = Array(try RealtimeTests.fixture().prefix(Self.rate * 8))
        for chunkMs in [20, 40, 80] {
            let d = try XCTUnwrap(StreamingDenoiser.noiseSuppressor(model: model))
            let out = Self.run(speech, chunk: chunkMs * Self.rate / 1000) { d.process($0, sampleRate: Self.rate) }
            XCTAssertEqual(Self.bestLag(out: out, input: speech), StreamingDenoiser.noiseModelDelaySamples,
                           "delay changed at \(chunkMs) ms chunks")
        }
    }

    /// Noise on its own comes out at the cap, not removed outright.
    func testNoiseAloneIsCappedNotRemoved() throws {
        var g = SystemRandomNumberGenerator()
        let noise = (0..<Self.rate * 4).map { _ in Float.random(in: -0.05...0.05, using: &g) }
        let d = try XCTUnwrap(StreamingDenoiser.noiseSuppressor(model: model))
        var mix = DelayedDryMix(gain: Processor.noiseDryGain, delay: StreamingDenoiser.noiseModelDelaySamples)
        let out = Self.run(noise, chunk: 1920) { mix.push($0); return mix.mix(d.process($0, sampleRate: Self.rate)) }
        let drop = Self.db(Array(out[Self.rate...])) - Self.db(Array(noise[Self.rate...]))
        print("noise alone: \(drop) dB")
        XCTAssertEqual(drop, -Processor.noiseAttenuationLimitDB, accuracy: 1.5)
    }

    /// Clean speech keeps its level, and the dry signal adds to it coherently:
    /// aligned, gain g raises speech by 20*log10(1+g) dB (+0.83 dB at 0.1);
    /// misaligned it would add only ~10*log10(1+g^2) (+0.04 dB).
    func testSpeechKeepsItsLevel() throws {
        let speech = Array(try RealtimeTests.fixture().prefix(Self.rate * 8))
        let d = try XCTUnwrap(StreamingDenoiser.noiseSuppressor(model: model))
        var mix = DelayedDryMix(gain: Processor.noiseDryGain, delay: StreamingDenoiser.noiseModelDelaySamples)
        let out = Self.run(speech, chunk: 1920) { mix.push($0); return mix.mix(d.process($0, sampleRate: Self.rate)) }
        let change = Self.db(Array(out[Self.rate...])) - Self.db(Array(speech[(Self.rate - 1920)..<(out.count - 1920)]))
        print("speech level change: \(change) dB")
        let coherent = 20 * log10f(1 + Processor.noiseDryGain)
        XCTAssertEqual(change, coherent, accuracy: 0.3, "dry mix not aligned with the model output")
    }

    static func run(_ input: [Float], chunk: Int, _ f: ([Float]) -> [Float]) -> [Float] {
        var out: [Float] = []
        for c in stride(from: 0, to: input.count, by: chunk) {
            out += f(Array(input[c..<min(c + chunk, input.count)]))
        }
        return out
    }

    static func bestLag(out: [Float], input: [Float]) -> Int {
        var best = (0, -Float.infinity)
        for lag in 0..<4800 {
            var s: Float = 0
            for k in stride(from: rate, to: min(out.count, input.count, rate * 4), by: 3) { s += out[k] * input[k - lag] }
            if s > best.1 { best = (lag, s) }
        }
        return best.0
    }

    static func db(_ x: [Float]) -> Float {
        10 * log10f(x.reduce(0) { $0 + $1 * $1 } / Float(max(1, x.count)) + 1e-20)
    }
}

/// The same cap, end to end through the real processing chain.
final class NoiseFloorChainTests: XCTestCase {
    func testNoiseAloneIsCappedThroughProcessor() throws {
        try check(inputRate: RealtimeTests.rate)
    }

    /// AirPods in call mode deliver 24 kHz, resampled to 48 kHz before the model.
    func testNoiseAloneIsCappedThroughProcessorAt24kHz() throws {
        try check(inputRate: 24000)
    }

    private func check(inputRate: Int) throws {
        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Vendor/models")
        let models = try XCTUnwrap(ModelFiles.at(directory: dir))
        var g = SystemRandomNumberGenerator()
        let noise = (0..<inputRate * 2).map { _ in Float.random(in: -0.05...0.05, using: &g) }
        let h = RealtimeTests.Harness(models: models, voiceSample: Array(try RealtimeTests.fixture().prefix(RealtimeTests.rate * 12)), inputRate: inputRate)
        h.options.onlyMyVoice = false
        h.processor.update(options: h.options)
        h.capture = true
        _ = h.run(input: noise, seconds: 6)
        h.stop()
        let tail = Array(h.captured.suffix(RealtimeTests.rate * 3))
        let drop = NoiseFloorTests.db(tail) - NoiseFloorTests.db(noise)
        print("chain at \(inputRate) Hz, noise alone: \(drop) dB over \(tail.count) samples")
        XCTAssertEqual(drop, -Processor.noiseAttenuationLimitDB, accuracy: 2)
    }
}
