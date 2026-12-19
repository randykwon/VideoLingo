import SwiftUI
import VideoLingoCore

enum CanvasTool:String, CaseIterable {
    case off = "선택", transform = "영상 키프레임", captions = "자막 위치·내용", stickers = "추적 부착물"
}

struct CanvasEditing:View {
    let editor:VideoEditorModel
    @State private var editing = false
    @State private var text = ""
    @State private var drag = CGSize.zero
    @State private var cueTarget:(UUID,UUID)?
    private func commit(_ offset:CGSize = .zero, scale:Double = 1, degrees:Double = 0, size:CGSize) {
        guard let info=editor.activePlayheadClipNormalizedTime, size.width>0,size.height>0 else{return}
        let t=editor.activePreviewKeyframeTransform
        editor.upsertKeyframe(clipID:info.clip.id,normalizedTime:info.normalizedTime,scale:t.scale*scale,
                              offsetX:t.offsetX+offset.width/size.width,offsetY:t.offsetY+offset.height/size.height,
                              rotationDegrees:t.rotationDegrees+degrees)
        editor.showKeys=true
    }
    var body:some View {
        GeometryReader { geo in
            let size=geo.size
            switch editor.canvasMode {
            case .off: EmptyView()
            case .transform:
                ZStack {
                    Rectangle().strokeBorder(Color.accentColor, lineWidth:2)
                    Path { p in
                        p.move(to:.init(x:0,y:size.height/2));p.addLine(to:.init(x:size.width,y:size.height/2))
                        p.move(to:.init(x:size.width/2,y:0));p.addLine(to:.init(x:size.width/2,y:size.height))
                    }.stroke(.white.opacity(0.55),style:StrokeStyle(lineWidth:1,dash:[5,5])).allowsHitTesting(false)
                }.contentShape(Rectangle())
                .gesture(DragGesture().onChanged{editor.canvasOffset=$0.translation}.onEnded{v in
                    editor.canvasOffset = .zero
                    commit(v.translation,size:size)
                })
                .simultaneousGesture(MagnifyGesture().onChanged{editor.canvasScale=$0.magnification}.onEnded{v in
                    editor.canvasScale=1
                    commit(scale:v.magnification,size:size)
                })
                .simultaneousGesture(RotateGesture().onChanged{editor.canvasRotation=$0.rotation.degrees}.onEnded{v in
                    editor.canvasRotation=0
                    commit(degrees:v.rotation.degrees,size:size)
                })
                .overlay(alignment:.bottomTrailing){
                    Image(systemName:"arrow.up.left.and.arrow.down.right").padding(7).background(.blue,in:Circle())
                        .foregroundStyle(.white).padding(6).help("드래그하여 영상 크기 조절")
                        .gesture(DragGesture().onChanged{ editor.canvasScale=max(0.1,1+$0.translation.width*2/max(1,size.width)) }
                            .onEnded{_ in let factor=editor.canvasScale;editor.canvasScale=1;commit(scale:factor,size:size)})
                }
            case .captions:
                ForEach(EditTimelineEngine.activeCues(in:editor.project.subtitleTracks,at:editor.currentTime),id:\.cue.id){ pair in
                    RoundedRectangle(cornerRadius:6).stroke(.yellow,lineWidth:1)
                        .frame(width:size.width*0.84,height:42).contentShape(Rectangle())
                        .onTapGesture(count:2) {
                            cueTarget=(pair.track.id,pair.cue.id)
                            text=pair.cue.text;editing=true
                        }
                        .gesture(DragGesture().onChanged{drag=$0.translation}.onEnded{v in
                            drag = .zero
                            editor.updateTrack(id:pair.track.id){track in
                                track.style.positionY=min(0.94,max(0.08,track.style.positionY+v.translation.height/max(1,size.height)))
                            }
                        }).position(x:size.width/2,y:pair.track.style.positionY*size.height+drag.height)
                }
            case .stickers:
                ForEach(editor.project.trackedAttachments){ item in
                    if let pt=item.position(at:editor.currentTime) {
                        Circle().stroke(.yellow,lineWidth:2).frame(width:56,height:56).contentShape(Circle())
                            .gesture(DragGesture().onChanged{drag=$0.translation}.onEnded{v in
                                drag = .zero
                                editor.mutateProject { project in
                                    guard let i=project.trackedAttachments.firstIndex(where:{$0.id==item.id}) else{return}
                                    project.trackedAttachments[i].points=item.points.map{point in
                                        var p=point
                                        p.x=min(1,max(0,p.x+v.translation.width/max(1,size.width)))
                                        p.y=min(1,max(0,p.y+v.translation.height/max(1,size.height)))
                                        return p
                                    }
                                }
                            }).position(x:size.width*pt.x+drag.width,y:size.height*pt.y+drag.height)
                    }
                }
            }
        }
        .overlay(alignment:.top){
            HStack {
                Text(editor.canvasMode == .transform ? "이동 · 핀치 확대 · 두 손가락 회전" : editor.canvasMode == .captions ? "드래그로 트랙 이동 · 더블클릭으로 수정" : "드래그로 추적 경로 이동")
                Button("완료"){editor.canvasMode = .off}
            }.font(.caption).padding(6).background(.regularMaterial,in:Capsule()).padding(6)
        }
        .onDisappear{editor.canvasOffset = .zero;editor.canvasRotation=0;editor.canvasScale=1}
        .alert("자막 수정",isPresented:$editing) {
            TextField("자막",text:$text)
            Button("취소",role:.cancel){}
            Button("저장"){if let (t,c)=cueTarget {editor.updateCue(trackID:t,cueID:c,text:text)}}
        }
    }
}

struct KeyStrip:View {
    let editor:VideoEditorModel
    let clip:VideoClipSegment
    let width:CGFloat
    @State private var moving:UUID?
    @State private var delta=0.0
    var body:some View {
        ZStack(alignment:.leading){
            Color.black.opacity(0.48).onTapGesture(count:2){pt in
                editor.upsertKeyframe(clipID:clip.id,normalizedTime:pt.x/max(width,1))
            }
            ForEach(clip.keyframes){ k in
                Image(systemName:"diamond.fill").font(.system(size:10)).foregroundStyle(.yellow)
                    .frame(width:15,height:16).contentShape(Rectangle())
                    .highPriorityGesture(DragGesture(minimumDistance:2,coordinateSpace:.global).onChanged{ v in
                        moving=k.id;delta=v.translation.width
                    }.onEnded{v in
                        moving=nil;delta=0
                        let next=min(1,max(0,k.normalizedTime+v.translation.width/max(1,width)))
                        guard !clip.keyframes.contains(where:{$0.id != k.id && abs($0.normalizedTime-next)<0.015}) else{return}
                        editor.updateClip(id:clip.id){ c in
                            if let index=c.keyframes.firstIndex(where:{$0.id==k.id}){c.keyframes[index].normalizedTime=next}
                            c.keyframes.sort{$0.normalizedTime<$1.normalizedTime}
                        }
                    }).contextMenu{Button("키프레임 삭제",role:.destructive){editor.removeKeyframe(clipID:clip.id,keyframeID:k.id)}}
                    .offset(x:max(0,min(width-15,width*k.normalizedTime-7+(moving==k.id ? delta : 0))))
            }
        }.frame(width:width,height:16).help("더블클릭으로 추가 · 다이아몬드 드래그로 이동 · 우클릭으로 삭제")
    }
}

struct EffectShelf:View {
    let editor:VideoEditorModel
    @State private var query=""
    @State private var favoritesOnly=false
    @AppStorage("desk.fxFavorites") private var stars=""
    @AppStorage("desk.recentFX") private var recent=""
    var body:some View {
        VStack {
            HStack {
                TextField("효과·전환 검색",text:$query)
                Toggle("즐겨찾기",systemImage:"star.fill",isOn:$favoritesOnly).toggleStyle(.button).labelStyle(.iconOnly)
            }
            Text("V1 클립에 드래그하거나 선택 후 클릭하세요. 전환은 앞 접합부에 적용됩니다.").font(.caption).foregroundStyle(.secondary)
            ScrollView {
                LazyVGrid(columns:[GridItem(.adaptive(minimum:115))]){
                    ForEach(ClipKeyframePreset.allCases){ p in
                        tile(p.title,"desk:key:"+p.rawValue,p,nil)
                    }
                    ForEach(VideoTransitionType.allCases.filter{$0 != .none}){ t in
                        tile(t.title,"vautolang:transition:"+t.rawValue,nil,t)
                    }
                }
            }
        }.padding()
    }
    @ViewBuilder private func tile(_ title:String,_ payload:String,_ key:ClipKeyframePreset?,_ transition:VideoTransitionType?) -> some View {
        let favorite=stars.split(separator:"|").contains(Substring(payload))
        if (!favoritesOnly || favorite) && (query.isEmpty || title.localizedCaseInsensitiveContains(query)) {
            VStack {
                Button {
                    guard let id=editor.selectedClipID else{editor.statusMessage="V1 클립을 선택하세요.";return}
                    if let key {editor.applyKeyframePreset(key,to:id);editor.showKeys=true}
                    if let transition {editor.updateClip(id:id){$0.transitionIn.type=transition}}
                    recent=payload
                } label:{
                    EffectSample(key:key,transition:transition,thumb:editor.selectedClipID.flatMap{editor.clipThumbnails[$0]?.first})
                }.buttonStyle(.plain).draggable(payload)
                HStack {
                    Text(title).font(.caption).lineLimit(1)
                    if recent==payload {Image(systemName:"clock").font(.caption2)}
                    Spacer()
                    Button(favorite ? "즐겨찾기 해제":"즐겨찾기",systemImage:favorite ? "star.fill":"star"){
                        if favorite {stars=stars.split(separator:"|").filter{$0 != payload}.joined(separator:"|")}
                        else {stars+="|"+payload}
                    }.labelStyle(.iconOnly).buttonStyle(.plain)
                }
            }.padding(5)
        }
    }
}

private struct EffectSample:View {
    let key:ClipKeyframePreset?
    let transition:VideoTransitionType?
    let thumb:NSImage?
    @State private var hover=false
    var body:some View {
        TimelineView(.animation(minimumInterval:1/24,paused:!hover)){ ctx in
            let t=hover ? ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy:1.6)/1.6 : 0.5
            let k=ClipKeyframeEvaluator.evaluate(keyframes:key?.keyframes ?? [],at:t)
            GeometryReader { geo in
                ZStack {
                    Color.indigo
                    Group {
                        if let thumb {Image(nsImage:thumb).resizable().scaledToFill()}
                        else { Image(systemName:"mountain.2.fill").resizable().scaledToFit().foregroundStyle(.white) }
                    }.frame(width:geo.size.width,height:geo.size.height).scaleEffect(k.scale).opacity(k.opacity)
                        .offset(x:k.offsetX*geo.size.width,y:k.offsetY*geo.size.height)
                    if let transition {
                        let name=transition.rawValue.lowercased()
                        Color.teal.opacity(name.contains("fade") || name.contains("dissolve") ? t : 1)
                            .offset(x:name.contains("fade") || name.contains("dissolve") ? 0 : (name.contains("right") ? -1:1)*(1-t)*geo.size.width)
                    }
                }
            }.frame(height:68).clipShape(RoundedRectangle(cornerRadius:7))
        }.onHover{hover=$0}
    }
}
