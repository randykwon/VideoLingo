import SwiftUI
import VideoLingoCore

/// 영상 일부만 받아쓰고 번역해 더빙·자막을 먼저 시험해 보는 버튼입니다.
/// 하는 중에는 여기서 끊고, 쉬는 중에는 어디까지 할지 골라 시작합니다.
struct PartialWorkControls: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.isFinishingHere {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("받아쓰던 구간까지 마치고 번역하는 중…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if model.canFinishHere {
            Button { model.finishHere() } label: {
                Label("여기까지만 받아쓰고 번역", systemImage: "text.badge.checkmark")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .help("지금 받아쓰는 구간에서 멈추고, 받아쓴 데까지 번역을 마칩니다. 나머지는 나중에 이어서 할 수 있습니다")
        } else if model.canStart {
            Menu {
                PartialWorkMenuItems()
            } label: {
                Label("앞부분만 하기", systemImage: "text.badge.checkmark")
                    .frame(maxWidth: .infinity)
            }
            .menuStyle(.button)
            .buttonStyle(.bordered)
            .help("영상 앞부분만 받아쓰고 번역해 자막과 더빙을 먼저 시험합니다. 나머지는 나중에 이어서 할 수 있습니다")
        }
    }
}

/// 사이드바와 메뉴 막대가 함께 쓰는 항목입니다.
struct PartialWorkMenuItems: View {
    @Environment(AppModel.self) private var environmentModel: AppModel?
    var given: AppModel?

    var body: some View {
        if let model = given ?? environmentModel {
            if let end = model.transcribedEnd {
                Button("받아쓴 \(PersonIndex.clock(end))까지만 번역") { model.startOrResume(until: end) }
                Divider()
            }
            ForEach([1, 3, 5, 10, 30].filter { Double($0 * 60) < model.duration }, id: \.self) { minutes in
                Button("처음 \(minutes)분") { model.startOrResume(until: Double(minutes * 60)) }
            }
            Button("지금 보는 곳까지") { model.startOrResume(until: model.currentTime) }
        }
    }
}
