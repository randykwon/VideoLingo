import AVFoundation
import VideoLingoCore

/// 만들어진 음성의 높이와 음색을 함께 바꿔 다른 사람처럼 들리게 합니다. 길이는 그대로입니다.
enum VoiceShift {
    /// 음성의 대표 높이(Hz)입니다. 너무 짧거나 읽을 수 없으면 nil입니다.
    static func pitch(_ wav: Data) -> Double? {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        guard (try? wav.write(to: url)) != nil, let file = try? AVAudioFile(forReading: url),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil, let samples = buffer.floatChannelData?[0] else { return nil }
        return VoiceMatch.pitch(Array(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength))), sampleRate: file.processingFormat.sampleRate)
    }

    static func write(_ wav: Data, cents: Double, to url: URL) throws {
        let folder = FileManager.default.temporaryDirectory, name = UUID().uuidString
        let input = folder.appending(path: "\(name)-in.wav"), output = folder.appending(path: "\(name)-out.wav")
        defer { for file in [input, output] { try? FileManager.default.removeItem(at: file) } }
        try wav.write(to: input)
        try shift(input, cents: cents, to: output)
        // 다 만든 것만 제자리에 놓아야 중단해도 반쪽 파일을 다시 쓰지 않습니다.
        try Data(contentsOf: output).write(to: url, options: .atomic)
    }

    private static func shift(_ input: URL, cents: Double, to output: URL) throws {
        let source = try AVAudioFile(forReading: input), format = source.processingFormat
        let engine = AVAudioEngine(), player = AVAudioPlayerNode(), pitch = AVAudioUnitTimePitch()
        pitch.pitch = Float(cents)
        engine.attach(player)
        engine.attach(pitch)
        engine.connect(player, to: pitch, format: format)
        engine.connect(pitch, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try engine.start()
        defer { engine.stop() }
        player.scheduleFile(source, at: nil)
        player.play()

        let file = try AVAudioFile(forWriting: output, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: format.sampleRate, AVNumberOfChannelsKey: format.channelCount,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
        ])
        guard let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096) else { throw VideoLingoError.mediaHasNoAudio }
        // 처리하느라 늦어지는 만큼 앞을 버려야 말이 제때 시작합니다.
        var skip = AVAudioFrameCount(max(0, pitch.latency) * format.sampleRate), left = AVAudioFrameCount(source.length), idle = 0
        while left > 0 {
            let status = try engine.renderOffline(skip > 0 ? min(skip, 4096) : min(left, 4096), to: buffer)
            guard status == .success, buffer.frameLength > 0 else {
                idle += 1
                guard status != .error, idle < 1000 else { throw VideoLingoError.mediaHasNoAudio }
                continue
            }
            if skip > 0 { skip -= min(skip, buffer.frameLength); continue }
            try file.write(from: buffer)
            left -= min(left, buffer.frameLength)
        }
    }
}
