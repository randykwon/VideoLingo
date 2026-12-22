import Foundation
import Testing
@testable import VideoLingoCore

@Test func onlyServersWithoutAnOwnerAreReclaimed() {
    let bin = "/Applications/VAutoLang.app/Contents/Resources/ManagedRuntime"
    let list = """
      100   58828 \(bin)/llama-server -m /a.gguf --host 127.0.0.1 --port 18883 -c 4096
      101       1 \(bin)/llama-server -m /a b/c.gguf --host 127.0.0.1 --port 18883 -c 4096
      102       1 \(bin)/llama-server -m /a.gguf --host 127.0.0.1 --port 18893
      103       1 \(bin)/llama-server -m /a.gguf --host 127.0.0.1 --port 18884 -c 4096
      104       1 /opt/homebrew/bin/llama-server -m /a.gguf --port 18883
      105       1 \(bin)/llama-server -m /a.gguf --port 188830
      106       1 \(bin)/whisper-server -m /a.bin --host 127.0.0.1 --port 18882 -l auto
    """
    // 100은 주인 앱(58828)이 살아 있어 두고, 다른 역할이나 앱이 띄우지 않은 서버도 둡니다.
    #expect(ManagedRuntimeRole.translation.orphans(in: list) == [101, 102])
    #expect(ManagedRuntimeRole.editing.orphans(in: list) == [103])
    #expect(ManagedRuntimeRole.stt.orphans(in: list) == [106])
    #expect(ManagedRuntimeRole.stt.orphans(in: "") == [])
}

@Test func sparePortsNeverCollideBetweenRoles() {
    let all = ManagedRuntimeRole.allCases.flatMap(\.candidatePorts)
    #expect(Set(all).count == all.count && !all.contains(18880) && !all.contains(18881))
    #expect(ManagedRuntimeRole.allCases.allSatisfy { $0.candidatePorts.first == $0.standardPort })
}
