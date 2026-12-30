import AVFoundation
import SwiftUI
import VideoLingoCore

extension VideoEditorModel {
    /// 트랙 동시 보기를 켜고 끕니다. 켤 때는 단일 화면으로 바꾸고 트랙 하나만 보기를 풉니다.
    func toggleTrackMonitor() {
        showsTrackMonitor.toggle()
        if showsTrackMonitor {
            if previewLayoutMode != .single { setPreviewLayoutMode(.single) }
            soloVideoTrack = nil
            statusMessage = "트랙 동시 보기: V1·V2·V3…를 칸마다 따로 보여 줍니다. 칸을 누르면 그 트랙만 크게 봅니다."
        } else {
            statusMessage = "트랙 동시 보기를 껐습니다."
        }
    }
}

/// 미리보기를 영상 트랙(V1, V2, V3…)별 칸으로 나눠 같은 재생 위치를 동시에 보여 줍니다.
struct EditorTrackMonitorGrid: View {
    let editor: VideoEditorModel

    var body: some View {
        let lanes = editor.displayedVideoLanes
        let count = lanes.count + 1
        let columns = count <= 4 ? 2 : (count <= 9 ? 3 : 4)
        GeometryReader { geo in
            let rows = Int(ceil(Double(count) / Double(columns)))
            let tileHeight = max(60, (geo.size.height - CGFloat(rows + 1) * 6) / CGFloat(rows))
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: columns), spacing: 6) {
                    TrackMonitorTile(editor: editor, track: .mainVideo, name: "V1", lane: nil)
                        .frame(height: tileHeight)
                    ForEach(Array(lanes.enumerated()), id: \.element.id) { index, lane in
                        TrackMonitorTile(editor: editor, track: .videoOverlay(lane.id), name: "V\(index + 2)", lane: lane.id)
                            .frame(height: tileHeight)
                    }
                }
                .padding(6)
            }
        }
        .background(Color.black)
    }
}

private struct TrackMonitorTile: View {
    let editor: VideoEditorModel
    let track: EditorFocusedTrack
    let name: String
    let lane: UUID?

    var body: some View {
        // 재생 위치에 따라 바뀌는 내용은 이 작은 칸만 다시 그립니다.
        let active = lane.flatMap { id in
            editor.project.overlayClips.first {
                $0.lane == id && editor.currentTime >= $0.timelineStart - 0.01 && editor.currentTime < $0.timelineEnd
            }
        }
        ZStack(alignment: .topLeading) {
            Color(white: 0.06)
            content(active)
            // 이 칸이 편집 결과의 바탕 화면이므로 자막도 여기에 보여 줍니다.
            if lane == nil { EditorSubtitlePreviewOverlay(editor: editor).allowsHitTesting(false) }
            HStack(spacing: 5) {
                Text(name).font(.caption.weight(.bold)).foregroundStyle(lane == nil ? Color.white : Color.teal)
                Text(caption(active)).font(.caption2).foregroundStyle(.white.opacity(0.75)).lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
            .padding(5)
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.white.opacity(0.15)))
        .contentShape(Rectangle())
        .onTapGesture {
            // 칸을 누르면 그 트랙만 크게 봅니다.
            editor.showsTrackMonitor = false
            editor.toggleSoloVideoTrack(track)
        }
        .help("\(name)만 크게 보기")
    }

    @ViewBuilder private func content(_ active: VideoOverlayClip?) -> some View {
        if lane == nil {
            if editor.isUsingMPVEngine, let mpv = editor.mpvEngine {
                // 격자를 보는 동안에는 단일 화면이 없으므로 mpv 화면을 이 칸에 붙입니다.
                MPVPlayerSurface(engine: mpv).allowsHitTesting(false)
            } else {
                TrackMonitorPlayerLayer(player: editor.player).allowsHitTesting(false)
            }
        } else if let ov = active {
            if ov.videoHidden == true {
                placeholder("숨긴 트랙")
            } else if ov.isImage, let img = editor.cachedOverlayImage(for: ov) {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let player = editor.overlayPlayers[ov.id] {
                TrackMonitorPlayerLayer(player: player).allowsHitTesting(false)
            } else {
                placeholder("불러오는 중…")
            }
        } else {
            placeholder("이 위치에 클립 없음")
        }
    }

    private func caption(_ active: VideoOverlayClip?) -> String {
        if lane == nil {
            return editor.playheadClip?.displayName ?? ""
        }
        return active?.displayName ?? ""
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.white.opacity(0.5)).multilineTextAlignment(.center).padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 칸마다 쓰는 가벼운 영상 표시(AVPlayerView 대신 AVPlayerLayer만 씀).
private struct TrackMonitorPlayerLayer: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> LayerView {
        let view = LayerView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ view: LayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }

    final class LayerView: NSView {
        let playerLayer = AVPlayerLayer()
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer = CALayer()
            layer?.backgroundColor = NSColor.black.cgColor
            playerLayer.videoGravity = .resizeAspect
            playerLayer.actions = ["bounds": NSNull(), "position": NSNull()]
            layer?.addSublayer(playerLayer)
        }
        required init?(coder: NSCoder) { nil }
        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }
    }
}
