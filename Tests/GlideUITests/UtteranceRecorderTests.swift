import AVFoundation
import XCTest
@testable import Glide

/// `UtteranceRecorder` with real buffers: resampling to 16 kHz, the pre-roll before the first voiced
/// window, utterance boundaries at each take, and the 35 s limit.
final class UtteranceRecorderTests: XCTestCase {
    private let rate = 48_000.0
    /// 100 ms per buffer, like the microphone tap.
    private let frames = 4_800

    private func buffer(amplitude: Float) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        let data = buffer.floatChannelData![0]
        for i in 0..<frames {
            let phase = 2 * Float.pi * 440 * Float(i) / Float(rate)
            data[i] = amplitude * sin(phase)
        }
        return buffer
    }

    private func feed(_ recorder: UtteranceRecorder, seconds: Double, voiced: Bool) {
        let count = Int((seconds * 10).rounded())
        for _ in 0..<count {
            let offsets = voiced ? [0] : []
            recorder.record(buffer(amplitude: voiced ? 0.5 : 0), voicedFrameOffsets: offsets)
        }
    }

    private func rms(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(Float(0)) { $0 + $1 * $1 }
        return (sum / Float(samples.count)).squareRoot()
    }

    func testUtteranceStartsTwoSecondsBeforeTheFirstVoice() throws {
        let recorder = UtteranceRecorder()
        recorder.restart()
        feed(recorder, seconds: 3, voiced: false)
        feed(recorder, seconds: 1, voiced: true)
        feed(recorder, seconds: 0.5, voiced: false)

        let audio = try XCTUnwrap(recorder.takeUtterance())
        // 4.5 s recorded at 16 kHz, minus the first second (3 s of silence less the 2 s pre-roll). The
        // resampler may hold back a few samples.
        XCTAssertEqual(Double(audio.count), 3.5 * 16_000, accuracy: 300)
        XCTAssertLessThan(rms(audio[0..<31_000]), 0.001, "the pre-roll is the silence before the speech")
        XCTAssertGreaterThan(rms(audio[33_000..<47_000]), 0.2, "the speech follows the 2 s pre-roll")
    }

    func testNextUtteranceStartsAtTheCommit() throws {
        let recorder = UtteranceRecorder()
        recorder.restart()
        feed(recorder, seconds: 1, voiced: true)
        _ = try XCTUnwrap(recorder.takeUtterance())

        // The next words start right after the commit: the pre-roll can't reach into the previous utterance.
        feed(recorder, seconds: 0.5, voiced: true)
        let next = try XCTUnwrap(recorder.takeUtterance())
        XCTAssertEqual(Double(next.count), 0.5 * 16_000, accuracy: 300)
        XCTAssertGreaterThan(rms(next[400...]), 0.2)
    }

    func testUtteranceLongerThanTheModelWindowIsUnavailable() {
        let recorder = UtteranceRecorder()
        recorder.restart()
        feed(recorder, seconds: 36, voiced: true)
        XCTAssertNil(recorder.takeUtterance(), "the model takes at most 35 s; Apple's text is sent instead")
        // The next utterance is unaffected.
        feed(recorder, seconds: 1, voiced: true)
        XCTAssertNotNil(recorder.takeUtterance())
    }
}
