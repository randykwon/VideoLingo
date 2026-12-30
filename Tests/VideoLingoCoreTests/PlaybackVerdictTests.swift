import Testing
@testable import VideoLingoCore

@Suite struct PlaybackVerdictTests {
    @Test func readsFirstFrameTime() {
        let text = "#format: frame checksums\n#tb 0: 1/25\n#dimensions 0: 64x64\n0,       2375,       2375,        1,     6144, abcdef\n"
        #expect(PlaybackProbe.firstFrameTime(framemd5: text) == 95)
        #expect(PlaybackProbe.firstFrameTime(framemd5: "#format: frame checksums\n") == nil)
        #expect(PlaybackProbe.firstFrameTime(framemd5: "") == nil)
    }

    @Test func tellsCutOffVideo() {
        #expect(PlaybackProbe.reaches(6000, frame: 5900))
        #expect(!PlaybackProbe.reaches(6000, frame: 3000))
        #expect(!PlaybackProbe.reaches(6000, frame: nil))
        #expect(PlaybackProbe.reaches(9.5, frame: 9))
    }
}
