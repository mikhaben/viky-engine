import AVFoundation
import AudioToolbox
import Darwin
import Testing
import VikyEngineCore

@testable import VikyEngineAppleAudio

@Suite(
    "Capture cost", .enabled(if: ProcessInfo.processInfo.environment["VIKY_PERF"] == "1"), .serialized)
struct CapturePerfTests {
    private static let callbacks = 2_000

    @Test("one 100 ms tap callback", arguments: [(48_000.0, 1), (48_000, 3), (24_000, 1), (16_000, 1)])
    func tapCallback(rate: Double, channels: Int) async throws {
        let format = try #require(captureFormat(rate: rate, channels: channels))
        let frames = AVAudioFrameCount(rate / 10)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let data = try #require(buffer.floatChannelData)
        for channel in 0..<channels {
            for frame in 0..<Int(frames) { data[channel][frame] = sin(Float(frame) * 0.05) * 0.3 }
        }
        let output = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let (_, sink) = AsyncStream<AudioChunk>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let tap = CaptureTap(outFormat: output, sink: sink, startSample: 0, timestampSink: { _, _ in })
        try report("tap-\(Int(rate))hz-\(channels)ch", calls: Self.callbacks) {
            for _ in 0..<Self.callbacks { tap.consume(buffer, hostTime: mach_absolute_time()) }
        }
        #expect(tap.deliveredChunks > 0)
    }

    @Test("the device check made for every packet")
    func deviceCheck() throws {
        let id = try #require(AudioDeviceCatalog.defaultInputDeviceID(), "this Mac has no input device")
        let uid = try #require(AudioDeviceCatalog.inputDeviceUID(id))
        let isBuiltIn = uid == BuiltInMicrophone.uid
        let calls = 500
        for (name, selection) in [
            ("default", AudioDeviceSelection.systemDefault), ("pinned", .device(uid: uid, modelID: nil)),
        ] {
            try report("still-bound-\(name)-builtin=\(isBuiltIn)", calls: calls) {
                for _ in 0..<calls {
                    #expect(AudioDeviceCatalog.isInputStillBound(id, uid: uid, selection: selection))
                }
            }
        }
        try report("lid-state", calls: calls) { for _ in 0..<calls { _ = BuiltInMicrophone.isBehindClosedLid } }
        try report("input-uid", calls: calls) { for _ in 0..<calls { _ = AudioDeviceCatalog.inputDeviceUID(id) } }
        try report("list-devices", calls: 50) { for _ in 0..<50 { _ = try? AudioDeviceCatalog.devices() } }
    }

    private func captureFormat(rate: Double, channels: Int) -> AVAudioFormat? {
        guard channels > 2 else {
            return AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels))
        }
        let tag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
        return AVAudioChannelLayout(layoutTag: tag).map {
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, interleaved: false, channelLayout: $0)
        }
    }

    private func report(_ step: String, calls: Int, _ body: () throws -> Void) throws {
        try body()
        var instructions: [Double] = []
        var cpu: [Double] = []
        var wall: [Double] = []
        for _ in 0..<7 {
            let before = try usage()
            let start = ContinuousClock.now
            try body()
            wall.append((ContinuousClock.now - start) / .microseconds(1) / Double(calls))
            let after = try usage()
            instructions.append(Double(after.ri_instructions - before.ri_instructions) / Double(calls))
            let ticks = Double(after.ri_user_time + after.ri_system_time - before.ri_user_time - before.ri_system_time)
            cpu.append(ticks * 125 / 3 / 1_000 / Double(calls))
        }
        print(
            "perf journey=capture step=\(step) per=call instructions=\(spread(instructions)) cpu_us=\(spread(cpu)) wall_us=\(spread(wall)) runs=7"
        )
    }

    private func spread(_ values: [Double]) -> String {
        let sorted = values.sorted().map { String(format: "%.2f", $0) }
        return "\(sorted[sorted.count / 2])[\(sorted[0])...\(sorted[sorted.count - 1])]"
    }

    private func usage() throws -> rusage_info_v4 {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        try #require(status == 0)
        return info
    }
}
