import AVFoundation
import MediaToolbox
import Synchronization
import VideoLingoCore

/// The realtime callback reads one small value per buffer, never waiting on UI work.
final class ChannelBus: Sendable {
    private let levels = Mutex<[UUID: AudioChannelEQConfig]>([:])
    private let peaks = Mutex<[UUID: (Float, Double)]>([:])
    func report(_ id: UUID, _ level: Float) {
        let now = CFAbsoluteTimeGetCurrent()
        _ = peaks.withLockIfAvailable { values in
            guard let old = values[id] else { return }
            values[id] = (max(level, old.0 * Float(exp(-8 * max(0, now - old.1)))), now)
        }
    }
    func peak(_ id: UUID) -> Float {
        let value = peaks.withLock { $0[id] }
        guard let value else { return 0 }
        return value.0 * Float(exp(-8 * max(0, CFAbsoluteTimeGetCurrent() - value.1)))
    }
    func synchronize(_ tracks: [AudioBGMTrack]) {
        var snapshot: [UUID: AudioChannelEQConfig] = [:]
        for track in tracks { snapshot[track.id] = track.channelEQ ?? .init() }
        levels.withLock { $0 = snapshot }
        peaks.withLock { values in
            values = values.filter { snapshot[$0.key] != nil }
            for id in snapshot.keys where values[id] == nil { values[id] = (0, 0) }
        }
    }
    func set(_ id: UUID, _ value: AudioChannelEQConfig) {
        levels.withLock { $0[id] = value }
    }
    func read(_ id: UUID) -> AudioChannelEQConfig? {
        levels.withLockIfAvailable { $0[id] } ?? nil
    }
}

private struct Biquad {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    var z1 = 0.0, z2 = 0.0
    init() {}
    init(_ hz: Double, _ db: Double, _ rate: Double, highPass: Bool = false) {
        guard hz > 0, highPass || abs(db) > 0.001 else { return }
        let w = .pi * 2 * min(hz / rate, 0.45)
        let c = cos(w)
        let alpha = sin(w) / (highPass ? sqrt(2) : 2)
        let gain = pow(10, min(12, max(-12, db)) / 40)
        let d = 1 + alpha / gain
        a1 = -2 * c / d
        a2 = (1 - alpha / gain) / d
        b0 = highPass ? (1 + c) / (2 * d) : (1 + alpha * gain) / d
        b1 = highPass ? -2 * b0 : a1
        b2 = highPass ? b0 : (1 - alpha * gain) / d
    }
    mutating func apply(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}

private struct Strip {
    var cut: Biquad, low: Biquad, mid: Biquad, high: Biquad
    let gain: Double
    init(_ eq: AudioChannelEQConfig, rate: Double) {
        cut = Biquad(Double(eq.lowCutHz), 0, rate, highPass: true)
        low = Biquad(120, eq.bassDB, rate)
        mid = Biquad(1500, eq.midDB, rate)
        high = Biquad(6000, eq.trebleDB, rate)
        gain = pow(10, min(6, max(-60, eq.trimDB ?? 0)) / 20)
    }
    mutating func apply(_ x: Float) -> Float {
        Float(high.apply(mid.apply(low.apply(cut.apply(Double(x))))) * gain)
    }
}

final class ChannelProcessing {
    let id: UUID
    private let bus: ChannelBus?
    private var setting: AudioChannelEQConfig
    private var strips: [Strip] = []
    private var rate = 0.0
    private init(_ track: AudioBGMTrack, bus: ChannelBus?) {
        id = track.id
        setting = track.channelEQ ?? .init()
        self.bus = bus
    }

    private static func state(_ tap: MTAudioProcessingTap) -> ChannelProcessing {
        Unmanaged<ChannelProcessing>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    }
    private func prepare(_ format: AudioStreamBasicDescription) {
        guard format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32,
            format.mSampleRate > 0
        else {
            strips = []
            return
        }
        rate = format.mSampleRate
        strips = Array(repeating: Strip(setting, rate: rate), count: Int(format.mChannelsPerFrame))
    }
    private func process(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int, reset: Bool) {
        let config = bus?.read(id) ?? setting
        if reset || config != setting {
            setting = config
            let filter = Strip(setting, rate: rate)
            for i in strips.indices { strips[i] = filter }
        }
        let bypass = setting.isIdentity
        if bypass && bus == nil { return }
        var peak: Float = 0
        var channel = 0
        for buffer in UnsafeMutableAudioBufferListPointer(list) {
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { return }
            let n = Int(buffer.mNumberChannels)
            guard n > 0, channel + n <= strips.count else { return }
            let count = min(frames * n, Int(buffer.mDataByteSize) / 4)
            for c in 0..<n {
                var filter = strips[channel + c]
                let pan = Float(max(-1, min(1, setting.stereoBalance ?? 0)))
                let balance: Float = strips.count == 2 ? (channel + c == 0 ? min(1, 1 - pan) : min(1, 1 + pan)) : 1
                for i in stride(from: c, to: count, by: n) {
                    if !bypass { data[i] = filter.apply(data[i]) * balance }
                    peak = max(peak, abs(data[i]))
                }
                strips[channel + c] = filter
            }
            channel += n
        }
        bus?.report(id, peak)
    }

    static func install(_ track: AudioBGMTrack, on params: AVMutableAudioMixInputParameters, bus: ChannelBus?) throws {
        guard bus != nil || track.channelEQ?.isIdentity == false else { return }
        let token = Unmanaged.passRetained(ChannelProcessing(track, bus: bus))
        var cb = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: token.toOpaque(), init: { _, info, storage in storage.pointee = info },
            finalize: { tap in Unmanaged<ChannelProcessing>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, _, format in ChannelProcessing.state(tap).prepare(format.pointee) }, unprepare: nil,
            process: { tap, count, _, buffers, written, flags in
                let status = MTAudioProcessingTapGetSourceAudio(tap, count, buffers, flags, nil, written)
                guard status == noErr else {
                    written.pointee = 0
                    return
                }
                ChannelProcessing.state(tap).process(
                    buffers, frames: written.pointee,
                    reset: flags.pointee & kMTAudioProcessingTapFlag_StartOfStream != 0)
            })
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(nil, &cb, kMTAudioProcessingTapCreationFlag_PreEffects, &tap) == noErr,
            let tap
        else {
            token.release()
            throw VideoLingoError.modelUnavailable("채널 EQ를 준비하지 못했습니다.")
        }
        params.audioTapProcessor = tap
    }
}
