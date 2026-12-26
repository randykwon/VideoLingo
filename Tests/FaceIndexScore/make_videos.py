#!/usr/bin/env python3
"""얼굴로 영상 찾기 채점용 영상과 정답표를 만듭니다. 사진은 저장소에 넣지 않습니다.

사용법: make_videos.py <lfw_funneled 폴더> <결과 폴더>
- dev(개선용)와 test(최종 채점용)는 사람이 한 명도 겹치지 않습니다.
- 한 영상에는 찾을 사람 3명 + 다른 사람 2명이 나오고, 한 사람은 영상마다 서로 다른 사진 3장으로 나옵니다.
- 크기·밝기·흐림·위치를 바꾸고, 일부 장면에는 다른 사람을 함께 세웁니다.
- 기준 사진은 영상에 쓰지 않은 사진입니다.
"""
import concurrent.futures as cf, json, os, random, subprocess, sys

src, out = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
PEOPLE, VIDEOS, HOLD = 40, 40, 1.6
rng = random.Random(20261227)
photos = {d: sorted(os.path.join(src, d, f) for f in os.listdir(os.path.join(src, d)) if f.endswith(".jpg"))
          for d in sorted(os.listdir(src)) if os.path.isdir(os.path.join(src, d))}
many = [p for p, f in photos.items() if len(f) >= 10]; rng.shuffle(many)
few = [p for p, f in photos.items() if 3 <= len(f) < 10]; rng.shuffle(few)

def plan(split, targets, extras):
    # 사람마다 서로 다른 영상 3개에 배치합니다(영상마다 찾을 사람 3명).
    while True:
        slots = [p for p in targets for _ in range(3)]; rng.shuffle(slots)
        casts = [slots[i * 3:i * 3 + 3] for i in range(VIDEOS)]
        if all(len(set(c)) == 3 for c in casts): break
    pool = {p: rng.sample(photos[p], 10) for p in targets}
    refs = {p: pool[p].pop() for p in targets}
    videos = []
    for i, cast in enumerate(casts):
        others = [extras.pop() for _ in range(2)]
        shots = [(p, [pool[p].pop() for _ in range(3)]) for p in cast] + [(p, rng.sample(photos[p], 3)) for p in others]
        rng.shuffle(shots)
        frames = []
        for k, (person, files) in enumerate(shots):
            for f in files:
                item = {"person": person, "file": f, "size": rng.randint(230, 700), "light": round(rng.uniform(-.14, .12), 3),
                        "blur": rng.choice([0, 0, 0, .8, 1.5]), "x": rng.random(), "start": round(len(frames) * HOLD, 3)}
                if rng.random() < .25:
                    mate = shots[(k + 1) % len(shots)]
                    item.update(mate=mate[0], mateFile=rng.choice(mate[1]), size=min(item["size"], 560))
                frames.append(item)
        videos.append({"file": f"{split}_{i + 1:02d}.mp4", "people": sorted({p for p, _ in shots}), "frames": frames})
    return {"split": split, "hold": HOLD, "references": refs, "videos": videos}

def render(folder, video):
    path = os.path.join(folder, video["file"])
    args, graph, n = [], [], 0
    for k, f in enumerate(video["frames"]):
        args += ["-loop", "1", "-r", "10", "-t", str(HOLD), "-i", f["file"]]; a = n; n += 1
        room = 1280 - f["size"]
        x = int(f["x"] * room) if "mate" not in f else 30
        y = (720 - f["size"]) // 2
        graph.append(f"[{a}:v]split[b{k}][p{k}];[b{k}]scale=1280:720,gblur=40,eq=brightness=-0.25[bg{k}];"
                     f"[p{k}]scale={f['size']}:{f['size']}:flags=lanczos,eq=brightness={f['light']}" + (f",gblur={f['blur']}" if f["blur"] else "") + f"[fg{k}]")
        if "mate" in f:
            args += ["-loop", "1", "-r", "10", "-t", str(HOLD), "-i", f["mateFile"]]; b = n; n += 1
            graph.append(f"[bg{k}][fg{k}]overlay={x}:{y}[m{k}];[{b}:v]scale=500:500:flags=lanczos[q{k}];[m{k}][q{k}]overlay=750:110,setsar=1,format=yuv420p[v{k}]")
        else:
            graph.append(f"[bg{k}][fg{k}]overlay={x}:{y},setsar=1,format=yuv420p[v{k}]")
    graph.append("".join(f"[v{k}]" for k in range(len(video["frames"]))) + f"concat=n={len(video['frames'])}:v=1:a=0[o]")
    subprocess.run(["ffmpeg", "-v", "error", "-y", *args, "-filter_complex", ";".join(graph), "-map", "[o]", "-threads", "2",
                    "-c:v", "libx264", "-preset", "veryfast", "-crf", "28", "-g", "10", path], check=True)

splits = [("dev", many[:PEOPLE], few[:80]), ("test", many[PEOPLE:PEOPLE * 2], few[80:160])]
for split, targets, extras in splits:
    data = plan(split, targets, extras)
    folder = os.path.join(out, split); os.makedirs(folder, exist_ok=True)
    with cf.ThreadPoolExecutor(5) as pool: list(pool.map(lambda v: render(folder, v), data["videos"]))
    json.dump(data, open(os.path.join(folder, "truth.json"), "w"), ensure_ascii=False, indent=1)
    print(split, len(data["videos"]), "videos", len(data["references"]), "people")
