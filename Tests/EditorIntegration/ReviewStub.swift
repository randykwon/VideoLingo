import Foundation
import Network

/// 편집 채팅은 규칙으로 풀린 작업도 모델이 두 단계(edit_direction → edit_task_review)로 검토한 뒤 적용합니다.
/// 이 서버는 그 두 물음에만 답하고 나머지는 거절합니다. 규칙이 놓쳐 모델이 계획을 세워야 하는 말은 그대로 실패합니다.
/// 이 컴퓨터 안에서만 듣고 진짜 모델 서버는 건드리지 않습니다.
final class ReviewStub: @unchecked Sendable {
  private let listener: NWListener
  private let queue = DispatchQueue(label: "review-stub")
  private var names: [String] = []
  private var decision = "ok"

  /// 지금까지 받은 물음의 이름. 읽으면 비웁니다.
  func takeCalls() -> [String] { queue.sync { defer { names = [] }; return names } }
  /// false면 검토에서 "확인 필요"로 답합니다.
  func approve(_ yes: Bool) { queue.sync { decision = yes ? "ok" : "ask" } }

  let endpoint: String

  init() async throws {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    self.listener = listener
    let queue = queue
    let port: UInt16 = try await withCheckedThrowingContinuation { ready in
      listener.newConnectionHandler = { $0.cancel() }
      listener.stateUpdateHandler = { state in
        switch state {
        case .ready: listener.stateUpdateHandler = nil; ready.resume(returning: listener.port!.rawValue)
        case .failed(let error): listener.stateUpdateHandler = nil; ready.resume(throwing: error)
        default: break
        }
      }
      listener.start(queue: queue)
    }
    endpoint = "http://127.0.0.1:\(port)/v1"
    listener.newConnectionHandler = { [weak self] connection in
      connection.start(queue: queue)
      self?.read(connection, Data())
    }
  }

  private func read(_ connection: NWConnection, _ before: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
      guard let self, error == nil else { connection.cancel(); return }
      let all = before + (data ?? Data())
      if let gap = all.firstRange(of: Data("\r\n\r\n".utf8)) {
        let head = String(decoding: all[..<gap.lowerBound], as: UTF8.self).lowercased()
        let length = head.components(separatedBy: "\r\n").first { $0.hasPrefix("content-length:") }
          .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
        let body = all[gap.upperBound...]
        if body.count >= length { self.answer(connection, Data(body.prefix(length))); return }
      }
      if done { connection.cancel() } else { self.read(connection, all) }
    }
  }

  private func answer(_ connection: NWConnection, _ body: Data) {
    let request = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    let schema = (request?["response_format"] as? [String: Any])?["json_schema"] as? [String: Any]
    let name = schema?["name"] as? String ?? "?"
    names.append(name)
    var content: [String: Any]?
    if name == "edit_direction" {
      content = ["goal": "요청한 편집", "lookup": "none", "query": "", "tasks": ["요청한 편집 적용"]]
    } else if name == "edit_task_review" {
      let properties = (schema?["schema"] as? [String: Any])?["properties"] as? [String: Any]
      let count = (properties?["decisions"] as? [String: Any])?["minItems"] as? Int ?? 0
      content = ["decisions": Array(repeating: decision, count: count), "question": decision == "ok" ? "" : "이대로 할까요?"]
    }
    let reply: Any = content.map { value in
      ["choices": [["message": ["role": "assistant", "content": String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self)], "finish_reason": "stop"]]]
    } ?? ["error": ["message": "규칙이 놓친 말이라 계획(\(name))을 물었습니다"]]
    let data = try! JSONSerialization.data(withJSONObject: reply)
    let head = "HTTP/1.1 \(content == nil ? "400 Bad Request" : "200 OK")\r\nContent-Type: application/json\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
    connection.send(content: Data(head.utf8) + data, completion: .contentProcessed { _ in connection.cancel() })
  }
}
