#!/usr/bin/env python3
"""더빙용 번역에 어떤 정보를 주어야 하는지 견줍니다. 표준 라이브러리만 씁니다.

    python3 compare.py --url http://127.0.0.1:8080 --model qwen3        모든 조건을 돌리고 표를 냄
    python3 compare.py --check                                         앱의 지금 프롬프트와 같은지, 채점이 맞는지만 봄

열쇠가 필요한 서버는 환경 변수 DUB_TEST_KEY에 넣습니다. 결과는 --out 폴더(기본 results/)에 남습니다.
대본은 scenes.json의 일반 대화입니다. 사용자의 영상이나 자막은 쓰지 않습니다.
"""
import argparse, concurrent.futures, json, os, pathlib, re, statistics, sys, threading, time, urllib.request

import brief

HERE = pathlib.Path(__file__).resolve().parent
REPO = HERE.parent.parent
# 이 앱이 만든 한국어 더빙 1,978줄에서 잰 빠르기(음절/초)입니다. 짧은 줄 포함, 목소리마다 5.4~7.2.
RATE = 6.2
MAXIMUM_SPEED = 1.4  # DubbingPlan.maximumSpeed

# 앱이 외부 서버·원격 워커에 보내는 지시문 그대로입니다(ModelEngines.swift). --check가 달라졌는지 봅니다.
NOW = """영상 자막을 {source}에서 Korean로 번역하세요.
PREVIOUS CONTEXT·PREVIOUS TRANSLATION·NEXT CONTEXT는 문맥·말투·용어 일관성 확인에만 사용하고 CURRENT SUBTITLE만 번역하세요.
대괄호 안의 화자 라벨(예: [화자 1], [김민수])은 번역하거나 제거하지 말고 각 화자의 줄 구분을 그대로 유지하세요.
의미, 이름, 숫자, 존댓말과 말투를 보존하고 설명이나 따옴표를 추가하지 마세요.
자연스럽고 간결한 번역문만 출력하세요."""
TIME = """더빙 대본입니다. 줄 앞의 ⟨최소~최대⟩는 그 줄을 말할 수 있는 시간에 맞는 한국어 음절 수입니다. 최대를 넘기지 마세요.
길면 군말과 되풀이를 먼저 빼고, 이름·숫자·부정·핵심 뜻은 남기세요. 짧으면 억지로 늘리지 마세요. ⟨⟩ 표시는 출력하지 마세요."""
CARD = "SPEAKERS의 성별·나이·관계에 맞는 호칭과 말투를 쓰고, 같은 사람의 말투를 끝까지 지키세요."
SCENE = "SCENE은 상황을 알려 줄 뿐입니다. 대사에 없는 내용을 더하지 마세요."

TERMS = "TERMS의 번역을 그대로 쓰세요."

# 화자 카드: 1 사람이 적은 것, 2 자동으로 뽑은 것, 3 일부러 틀린 것
CONDITIONS = {  # 이름: (시간, 화자, 장면, 넘친 줄 다시 쓰기)
    "A 지금 규칙": (0, 0, 0, 0),
    "B +시간": (1, 0, 0, 0),
    "C +화자": (0, 1, 0, 0),
    "D +장면": (0, 0, 1, 0),
    "E 모두": (1, 1, 1, 0),
    "F 모두+다시 쓰기": (1, 1, 1, 1),
    "G 화자+다시 쓰기": (0, 1, 0, 1),
    "H 자동으로 뽑은 정보+다시 쓰기": (1, 2, 1, 1),
    "W 틀린 화자 정보+다시 쓰기": (1, 3, 1, 1),
}


def syllables(text):
    """소리 내어 읽을 때의 음절 수를 어림합니다."""
    count = len(re.findall("[가-힣]", text)) + 2 * len(re.findall("[A-Za-z]+", text))
    for number in re.findall(r"\d+", text):
        count += max(1, 2 * len(number.rstrip("0")) - 1 + (len(number) > 1))
    return count


def budget(scene, index):
    """원래 말의 길이에 맞추되, 다음 줄 앞의 빈틈을 20%까지만 빌립니다."""
    start, end = scene["lines"][index][:2]
    following = scene["lines"][index + 1][0] if index + 1 < len(scene["lines"]) else end + 0.5
    most = min((end - start) * 1.2, following - start)
    return max(1, round((end - start) * RATE * 0.7)), max(2, round(most * RATE))


def cards_of(scene, kind, found):
    """화자마다 카드 한 줄."""
    if kind == 2:
        return {name: brief.card(who) for name, who in found["speakers"].items()}
    return {name: brief.wrong(who) if kind == 3 else who["card"] for name, who in scene["speakers"].items()}


def prompt(scene, use, found=None):
    timed, cards, place, _ = use
    lines = scene["lines"]
    system = [NOW.format(source=scene["source"])] + [TIME] * timed + [CARD] * (cards > 0) + [SCENE] * place + [TERMS] * bool(cards == 2 and found["terms"])
    parts = []
    if about := place and (scene["scene"] if cards != 2 else f"{found['scene']} {found['topic']}".strip()):
        parts.append("SCENE:\n" + about)
    if cards:
        parts.append("SPEAKERS:\n" + "\n".join(f"[{name}] {text}" for name, text in cards_of(scene, cards, found).items()))
    if cards == 2 and found["terms"]:
        parts.append("TERMS:\n" + "\n".join(f"{a} = {b}" for a, b in found["terms"].items()))
    parts.append("PREVIOUS CONTEXT (reference only; do not translate):\n1. " + "\n".join(f"[{s}] {a}" for s, a, _ in scene["before"]))
    parts.append("PREVIOUS TRANSLATION (match tone, honorifics, and terminology; do not repeat):\n" + "\n".join(f"[{s}] {b}" for s, _, b in scene["before"]))
    body = []
    for index, (_, _, speaker, text, _) in enumerate(lines):
        low, high = budget(scene, index)
        body.append((f"⟨{low}~{high}⟩ " if timed else "") + f"[{speaker}] {text}")
    parts.append("CURRENT SUBTITLE (translate this only):\n" + "\n".join(body))
    return "\n".join(system), "\n\n".join(parts)


class Server:
    def __init__(self, url, model):
        self.url, self.model, self.tokens, self.seconds, self.lock = url.rstrip("/"), model, 0, 0.0, threading.Lock()

    def ask(self, system, user, seed):
        if "qwen3" in self.model.lower():
            system += "\n/no_think"
        body = {"model": self.model, "temperature": 0.1, "max_tokens": 1024, "seed": seed,
                "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}]}
        headers = {"Content-Type": "application/json"}
        if key := os.environ.get("DUB_TEST_KEY"):
            headers["Authorization"] = "Bearer " + key
        began = time.time()
        with urllib.request.urlopen(urllib.request.Request(self.url + "/v1/chat/completions", json.dumps(body).encode(), headers), timeout=180) as reply:
            answer = json.load(reply)
        with self.lock:
            self.seconds += time.time() - began
            self.tokens += (answer.get("usage") or {}).get("total_tokens", 0)
        return re.sub(r"(?s)<think>.*?</think>", "", answer["choices"][0]["message"]["content"] or "").strip()


def each(parallel, work, items):
    with concurrent.futures.ThreadPoolExecutor(parallel) as pool:
        return list(pool.map(work, items))


def parse(scene, answer):
    """번역을 줄마다 나눕니다. 화자 표시나 줄 수가 어긋난 줄은 None입니다(앱도 그런 구간은 시각을 어림합니다)."""
    rows = [re.sub(r"^⟨[^⟩]*⟩\s*", "", row.strip()) for row in answer.splitlines() if row.strip()]
    if len(rows) != len(scene["lines"]):
        return [None] * len(scene["lines"])
    out = []
    for row, line in zip(rows, scene["lines"]):
        match = re.match(r"\[([^\]]+)\]\s*(.*)", row)
        out.append(match[2].strip() if match and match[1] == line[2] and match[2].strip() else None)
    return out


def shorten(scene, texts, server, seed, cards):
    """최대를 넘긴 줄만 두 번까지 다시 쓰게 하고, 꼭 남길 말이 줄지 않은 가장 가까운 것을 고릅니다."""
    for index, text in enumerate(texts):
        line, (_, high) = scene["lines"][index], budget(scene, index)
        for turn in range(2):
            if text is None or syllables(text) <= high:
                break
            who = cards[line[2]]
            again = server.ask("더빙 대사를 뜻과 말투를 지키며 짧게 고쳐 씁니다. 이름·숫자·부정은 남기고, 고친 대사 한 줄만 출력하세요.",
                               f"말하는 사람: {who}\n원문: {line[3]}\n지금 번역({syllables(text)}음절): {text}\n{high}음절 이하로 고치세요.", seed + turn)
            again = re.sub(r"^\[[^\]]*\]\s*", "", again.splitlines()[0].strip().strip('"“”')) if again else ""
            # 실제로 쓸 때는 정답을 모르므로 숫자가 사라졌는지만 봅니다.
            if re.search("[가-힣]", again) and syllables(again) < syllables(text) and not (re.search(r"\d", text) and not re.search(r"\d", again)):
                text = again
        texts[index] = text
    return texts


def level(text):
    """마지막 마디가 존댓말인지 봅니다. 모델이 일본어 문장부호(。？！)를 쓰기도 합니다."""
    text = text.translate(str.maketrans("。？！、", ".?!,"))
    last = [part for part in re.split(r"(?<=[.?!…])\s*", text) if syllables(part)][-1].strip()
    if re.fullmatch(r"(네|예)[.?!~…]*", last):
        return "polite"
    return "polite" if re.search(r"(요|죠|니다|니까|시오)[.?!~…]*$", last) else "casual"


def score(scene, texts):
    rows = []
    for index, (text, (start, end, speaker, _, keys)) in enumerate(zip(texts, scene["lines"])):
        following = scene["lines"][index + 1][0] if index + 1 < len(scene["lines"]) else end + 0.5
        row = {"scene": scene["id"], "line": index, "speaker": speaker, "text": text, "kept": text is not None}
        if text is not None:
            spoken = syllables(text) / RATE
            row |= {"ratio": spoken / (end - start), "squeezed": spoken / (following - start) > 1.0, "cut": spoken / (following - start) > MAXIMUM_SPEED,
                    "overlap": max(0, 1 - abs(spoken / (end - start) - 1)), "level": level(text) == scene["speakers"][speaker]["level"],
                    "foreign": bool(re.search(r"[\u3040-\u30ff\u4e00-\u9fff]", text)), "keys": sum(bool(re.search(key, text)) for key in keys), "asked": len(keys)}
        else:
            row |= {"asked": len(keys), "keys": 0}
        rows.append(row)
    return rows


def summary(rows):
    good = [row for row in rows if row["kept"]]
    if not good:
        return None
    percent = lambda name: 100 * statistics.mean(row[name] for row in good)
    return {"줄 유지": 100 * len(good) / len(rows), "길이 겹침": percent("overlap"), "1.25배 넘게 김": 100 * statistics.mean(row["ratio"] > 1.25 for row in good),
            "빨리 읽어야 함": percent("squeezed"), "말투 맞음": percent("level"), "한자·가나 섞임": percent("foreign"), "핵심어 남음": 100 * sum(row["keys"] for row in rows) / sum(row["asked"] for row in rows)}


def check(scenes):
    brief.check(scenes)
    source = (REPO / "Sources/VideoLingoAIService/ModelEngines.swift").read_text(encoding="utf-8")
    for row in NOW.splitlines()[1:]:
        assert row in source, f"앱의 지시문이 바뀌었습니다. NOW를 맞추세요: {row}"
    builder = "\n".join(p.read_text(encoding="utf-8") for p in (REPO / "Sources/VideoLingoCore").glob("*.swift"))
    for head in ("PREVIOUS CONTEXT (reference only; do not translate):", "PREVIOUS TRANSLATION (match tone, honorifics, and terminology; do not repeat):", "CURRENT SUBTITLE (translate this only):"):
        assert head in builder, head
    assert f"maximumSpeed = {MAXIMUM_SPEED}" in builder
    assert syllables("회의는 2시예요.") == 7 and syllables("안녕") == 2
    assert level("오늘은 아프나요。") == "polite" and level("네。") == "polite" and level("네.") == "polite" and level("그래요? 고마워.") == "casual" and level("알겠습니다.") == "polite" and level("밥 먹었네.") == "casual"
    for scene in scenes:
        rows = [f"[{line[2]}] 가나다" for line in scene["lines"]]
        assert all(parse(scene, "\n".join(rows))) and not any(parse(scene, "\n".join(rows[1:])))
        assert all(low <= high for low, high in (budget(scene, i) for i in range(len(scene["lines"])))), scene["id"]
        assert all(line[0] < line[1] for line in scene["lines"]) and {line[2] for line in scene["lines"]} <= set(scene["speakers"])
    system, user = prompt(scenes[0], CONDITIONS["A 지금 규칙"])
    assert "⟨" not in user and "SPEAKERS" not in user and system.count("\n") == 4
    found = brief.settle(scenes[0], {"scene": "사무실", "terms": [{"source": "グラフ", "korean": "그래프"}]})
    system, user = prompt(scenes[0], (1, 2, 1, 1), found)
    assert "グラフ = 그래프" in user and "[화자 1] 여성, 반말을 씀" in user and scenes[0]["scene"] not in user and TERMS in system, user
    assert "[화자 1] 남성, 존댓말을 씀" in prompt(scenes[0], (1, 3, 1, 1))[1]
    print(f"OK 지시문이 앱과 같고 채점도 맞습니다. 장면 {len(scenes)}개, 대사 {sum(len(s['lines']) for s in scenes)}줄")


def main():
    options = argparse.ArgumentParser()
    options.add_argument("--url")
    options.add_argument("--model", default="local")
    options.add_argument("--repeat", type=int, default=3, help="조건마다 되풀이하는 횟수")
    options.add_argument("--parallel", type=int, default=2, help="한꺼번에 보내는 요청 수")
    options.add_argument("--only", help="조건 글자만. 예: AEF")
    options.add_argument("--out", type=pathlib.Path, default=HERE / "results")
    options.add_argument("--check", action="store_true")
    options = options.parse_args()
    scenes = json.loads((HERE / "scenes.json").read_text(encoding="utf-8"))
    check(scenes)
    if options.check:
        return
    if not options.url:
        sys.exit("--url이 필요합니다.")
    table, everything = {}, []
    for name, use in CONDITIONS.items():
        if options.only and name[0] not in options.only:
            continue
        server, rows = Server(options.url, options.model), []

        def work(job):
            turn, scene = job
            found = brief.settle(scene, brief.read(server.ask(*brief.request(scene), seed=7 + turn))) if use[1] == 2 else None
            texts = parse(scene, server.ask(*prompt(scene, use, found), seed=100 + turn))
            if use[3]:
                texts = shorten(scene, texts, server, 200 + turn * 10, cards_of(scene, use[1], found))
            return [row | {"condition": name, "turn": turn} for row in score(scene, texts)]

        for part in each(options.parallel, work, [(turn, scene) for turn in range(options.repeat) for scene in scenes]):
            rows += part
        everything += rows
        if result := summary(rows):
            table[name] = result | {"토큰": server.tokens / options.repeat, "초": server.seconds / options.repeat}
            print(name, " · ".join(f"{key} {value:.0f}" for key, value in table[name].items()), flush=True)
        else:
            print(name, "· 줄 수가 맞는 답이 없음", flush=True)
    options.out.mkdir(parents=True, exist_ok=True)
    stem = options.out / f"{time.strftime('%m%d-%H%M%S')}-{re.sub(r'[^A-Za-z0-9.-]+', '_', options.model)}"
    stem.with_name(stem.name + ".json").write_text(json.dumps(everything, ensure_ascii=False, indent=1), encoding="utf-8")
    if not table:
        return
    heads = list(next(iter(table.values())))
    page = ["| 조건 | " + " | ".join(heads) + " |", "|---" * (len(heads) + 1) + "|"]
    page += [f"| {name} | " + " | ".join(f"{value:.0f}" for value in row.values()) + " |" for name, row in table.items()]
    page += ["", "첫 번째 답:", ""]
    for scene in scenes:
        for index, line in enumerate(scene["lines"]):
            page.append(f"- {line[3]}")
            page += [f"  - {row['condition'][0]}: {row['text']}" + (f" ({row['ratio']:.1f}배)" if row["kept"] else "") for row in everything if (row["scene"], row["line"], row["turn"]) == (scene["id"], index, 0)]
    stem.with_name(stem.name + ".md").write_text("\n".join(page) + "\n", encoding="utf-8")
    print("결과:", stem.with_name(stem.name + ".md"))


if __name__ == "__main__":
    main()
