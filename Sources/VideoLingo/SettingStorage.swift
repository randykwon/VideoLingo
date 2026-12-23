import SwiftUI

/// `@AppStorage`와 같은 자리에 같은 값을 저장하되, 그 값이 바뀔 때만 화면을 다시 계산합니다.
///
/// 이름에 점이 든 설정("editor.perspective")은 `@AppStorage`가 따로 지켜보지 못해, 앱의 아무 설정이나 저장될 때마다
/// (모드 전환, 10초마다 하는 재생 위치 저장) 편집 화면 전체를 다시 계산하느라 끊겼습니다.
@MainActor
@propertyWrapper
struct SettingStorage<Value: SettingValue>: DynamicProperty {
    private let box: SettingBox<Value>

    init(wrappedValue: Value, _ key: String) { box = SettingBox.shared(key, default: wrappedValue) }

    var wrappedValue: Value {
        get { box.value }
        nonmutating set { box.store(newValue) }
    }

    var projectedValue: Binding<Value> {
        let box = box
        return Binding { box.value } set: { box.store($0) }
    }
}

@MainActor
protocol SettingValue: Equatable, Sendable {
    static func read(_ key: String) -> Self?
}

extension String: SettingValue { static func read(_ key: String) -> String? { UserDefaults.standard.string(forKey: key) } }
extension Data: SettingValue { static func read(_ key: String) -> Data? { UserDefaults.standard.data(forKey: key) } }
extension Double: SettingValue {
    static func read(_ key: String) -> Double? { UserDefaults.standard.object(forKey: key).map { _ in UserDefaults.standard.double(forKey: key) } }
}
extension Int: SettingValue {
    static func read(_ key: String) -> Int? { UserDefaults.standard.object(forKey: key).map { _ in UserDefaults.standard.integer(forKey: key) } }
}
extension Bool: SettingValue {
    static func read(_ key: String) -> Bool? { UserDefaults.standard.object(forKey: key).map { _ in UserDefaults.standard.bool(forKey: key) } }
}

@MainActor
@Observable
final class SettingBox<Value: SettingValue> {
    private(set) var value: Value
    @ObservationIgnored private let key: String
    @ObservationIgnored private let fallback: Value

    static func shared(_ key: String, default fallback: Value) -> SettingBox<Value> {
        let name = "\(Value.self) \(key)"
        if let box = SettingBoxes.all[name] as? SettingBox<Value> { return box }
        let box = SettingBox(key, fallback)
        SettingBoxes.all[name] = box
        return box
    }

    private init(_ key: String, _ fallback: Value) {
        self.key = key
        self.fallback = fallback
        value = Value.read(key) ?? fallback
        // 설정 창 등 다른 곳에서 바꾼 값도 따라갑니다. 상자는 앱이 끝날 때까지 남으므로 해제하지 않습니다.
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func store(_ next: Value) {
        UserDefaults.standard.set(next, forKey: key)
        refresh()
    }

    private func refresh() {
        let next = Value.read(key) ?? fallback
        if next != value { value = next }
    }
}

@MainActor private enum SettingBoxes { static var all: [String: AnyObject] = [:] }
