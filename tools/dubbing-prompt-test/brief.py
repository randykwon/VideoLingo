#!/usr/bin/env python3
"""받아쓴 글에서 더빙용 정보(주제·장면·용어·화자 카드)를 뽑습니다. 표준 라이브러리만 씁니다.

    python3 brief.py --url http://127.0.0.1:8080 --model qwen3     얼마나 맞게 뽑는지 잼

순서: 코드로 잴 수 있는 것은 코드가 재고 → LLM은 글에서 근거 줄과 함께 답하고 → 코드가 견줘 확실한 것만 남깁니다.
"""
import argparse, json, pathlib, re

HERE = pathlib.Path(__file__).resolve().parent
LOW, HIGH = 150, 180  # 이 사이의 목소리 높이로는 성별을 가르지 않습니다(Hz).
SYSTEM = """You prepare notes for a dubbing translator. Read the numbered dialogue and return JSON only.
Rules: use only what the lines show. Every claim needs the line numbers that prove it. If nothing proves it, answer "unknown". Do not guess.
Write topic, scene, role and korean in Hangul only. terms: only names of people, places, companies or works. Leave it empty if there are none.
A word used to TALK ABOUT someone ("my dad's car") is not a word used to CALL the listener.
{"topic": "one short Korean sentence: what they talk about",
 "scene": "one short Korean sentence: place and situation",
 "terms": [{"source": "name as written", "korean": "translation", "lines": [1]}],
 "speakers": [{"id": "화자 1", "gender": "male|female|unknown", "gender_lines": [], "role": "short Korean noun or unknown", "role_lines": [],
   "speaks_to": "화자 2", "level": "polite|casual|unknown", "level_lines": []}]}"""
POLITE = re.compile(r"(です|ます|ました|ません|でした|でしょう|ください|下さい|ございます|ですか|ますか|ましたか|ませんか|でしょうか|いただけますか|ですね|ますね|ますよ|ですよ|ますので|ですから|ませんから|ますから|いらっしゃいませ)[。.?？!！]*$")


def measured(scene):
    """글과 소리에서 코드로 바로 잴 수 있는 것."""
    out = {}
    for name, who in scene["speakers"].items():
        lines = [line for line in scene["lines"] if line[2] == name]
        fact = {"lines": len(lines), "seconds": round(sum(line[1] - line[0] for line in lines), 1), "pitch": who.get("pitch")}
        if scene["source"] == "Japanese":
            # 짧은 맞장구는 말투를 알려 주지 않습니다. 문장이 여러 개면 하나라도 정중체면 정중체로 봅니다.
            long = [line[3] for line in lines if len(re.sub(r"\W", "", line[3])) >= 4]
            polite = sum(any(POLITE.search(part) for part in re.split(r"(?<=[。?？!！])", text) if part) for text in long)
            fact["polite"] = (polite, len(long))
        out[name] = fact
    return out


def request(scene):
    rows = "\n".join(f"{index + 1}. [{line[2]}] {line[3]}" for index, line in enumerate(scene["lines"]))
    return SYSTEM, f"Source language: {scene['source']}\nSpeakers: {', '.join(scene['speakers'])}\n\n{rows}"


def read(answer):
    try:
        value = json.loads(answer[answer.index("{"):answer.rindex("}") + 1])
        return value if isinstance(value, dict) else {}
    except ValueError:
        return {}


def proved(scene, name, lines):
    """근거로 댄 줄이 실제로 있는지 봅니다."""
    return [n for n in lines or [] if isinstance(n, int) and 1 <= n <= len(scene["lines"])] if isinstance(lines, list) else []


def korean(text, most):
    """한글로 쓴 짧은 답만 받습니다. 작은 모델은 원문을 베끼거나 다른 글자를 섞습니다."""
    text = text.strip() if isinstance(text, str) else ""
    return text if re.fullmatch(r"[가-힣0-9 .,·'()~-]+", text) and re.search("[가-힣]", text) and len(text) <= most else ""


def settle(scene, raw):
    """LLM의 답과 잰 값을 견줘 확실한 것만 남깁니다. 어긋나면 비워 둡니다. 모르는 것이 틀린 것보다 낫습니다."""
    facts, said = measured(scene), {}
    for row in raw.get("speakers") or []:
        if isinstance(row, dict) and row.get("id") in facts:
            said[row["id"]] = row
    out = {key: korean(raw.get(key), 60) for key in ("topic", "scene")} | {"speakers": {}}
    everything = " ".join(line[3] for line in scene["lines"])
    out["terms"] = {t["source"]: t["korean"] for t in raw.get("terms") or []
                    if isinstance(t, dict) and isinstance(t.get("source"), str) and isinstance(t.get("korean"), str)
                    and t["source"] in everything and len(t["source"]) <= 20 and korean(t["korean"], 20)}
    for name, fact in facts.items():
        row = said.get(name, {})
        pitch = fact["pitch"] or 0
        heard = "여성" if pitch >= HIGH else "남성" if 0 < pitch <= LOW else None
        read_ = {"male": "남성", "female": "여성"}.get(row.get("gender")) if proved(scene, name, row.get("gender_lines")) else None
        # 소리로 갈리면 소리를 따르고, 애매한 높이에서는 근거 줄이 있는 답만 씁니다.
        gender = heard or read_
        polite, total = fact.get("polite", (0, 0))
        level = None
        if total >= 2:
            level = "polite" if polite / total >= 0.6 else "casual" if polite / total <= 0.25 else None
        if level is None and row.get("level") in ("polite", "casual") and proved(scene, name, row.get("level_lines")):
            level = row["level"]
        role = row.get("role") if proved(scene, name, row.get("role_lines")) else None
        role = role if isinstance(role, str) and re.fullmatch(r"[가-힣 ]{2,12}", role) else None
        out["speakers"][name] = {"gender": gender, "level": level, "role": role}
    # 영어처럼 말끝에 높임이 드러나지 않는 말에서, 한쪽만 반말이라는 답은 짐작일 때가 많아 쓰지 않습니다.
    if scene["source"] != "Japanese" and len({who["level"] for who in out["speakers"].values()}) > 1:
        for who in out["speakers"].values():
            who["level"] = None
    return out


def card(who):
    """화자 카드 한 줄. 모르는 것은 적지 않습니다."""
    level = {"polite": "존댓말을 씀", "casual": "반말을 씀"}.get(who["level"])
    return ", ".join(part for part in (who["gender"], who["role"], level) if part) or "알 수 없음"


def wrong(who):
    """일부러 틀린 카드. 틀린 정보를 주면 얼마나 나빠지는지 재는 데만 씁니다."""
    return card({"gender": "남성" if who["gender"] == "여성" else "여성", "role": None, "level": "casual" if who["level"] == "polite" else "polite"})


def grade(scenes, found):
    """성별·말투가 맞은 수, 비운 수, 틀린 수."""
    table = {}
    for key in ("gender", "level"):
        right = blank = bad = 0
        for scene in scenes:
            for name, who in scene["speakers"].items():
                value = found[scene["id"]].get(name, {}).get(key)
                right, blank, bad = right + (value == who[key]), blank + (value is None), bad + (value is not None and value != who[key])
        table[key] = (right, blank, bad)
    return table


def raw_people(raw):
    names = {"male": "남성", "female": "여성"}
    return {row.get("id"): {"gender": names.get(row.get("gender")), "level": row.get("level") if row.get("level") in ("polite", "casual") else None}
            for row in raw.get("speakers") or [] if isinstance(row, dict)}


def check(scenes):
    toy = {"id": "t", "source": "Japanese", "speakers": {"화자 1": {"pitch": 110}, "화자 2": {"pitch": 165}},
           "lines": [[0, 1, "화자 1", "これは箱です。"], [1, 2, "화자 1", "行きますか。"], [2, 3, "화자 2", "もう行くよ。"], [3, 4, "화자 2", "箱は重い。"]]}
    raw = {"terms": [{"source": "箱", "korean": "상자"}, {"source": "傘", "korean": "우산"}], "speakers": [
        {"id": "화자 1", "gender": "female", "gender_lines": [1], "level": "casual", "level_lines": [1]},
        {"id": "화자 2", "gender": "female", "gender_lines": [9], "level": "polite", "level_lines": [3]}, {"id": "화자 9", "gender": "male"}]}
    got = settle(toy, raw)
    assert got["speakers"] == {"화자 1": {"gender": "남성", "level": "polite", "role": None}, "화자 2": {"gender": None, "level": "casual", "role": None}}, got
    assert got["terms"] == {"箱": "상자"} and card(got["speakers"]["화자 2"]) == "반말을 씀"
    assert read("x {\"a\": 1} y") == {"a": 1} and read("없음") == {} and settle(toy, {})["speakers"]["화자 1"]["gender"] == "남성"
    for scene in scenes:
        for who in scene["speakers"].values():
            assert who["gender"] in who["card"] and who["level"] in ("polite", "casual"), scene["id"]


def main():
    from compare import Server, each
    options = argparse.ArgumentParser()
    options.add_argument("--url", required=True)
    options.add_argument("--model", default="local")
    options.add_argument("--parallel", type=int, default=2)
    options = options.parse_args()
    scenes = json.loads((HERE / "scenes.json").read_text(encoding="utf-8"))
    check(scenes)
    server = Server(options.url, options.model)
    raws = dict(zip([s["id"] for s in scenes], each(options.parallel, lambda s: read(server.ask(*request(s), seed=7)), scenes)))
    people = sum(len(s["speakers"]) for s in scenes)
    print(f"장면 {len(scenes)}개, 화자 {people}명 (맞음/비움/틀림)")
    for title, found in (("LLM 답 그대로", {k: raw_people(v) for k, v in raws.items()}),
                         ("코드로 견준 뒤", {s["id"]: settle(s, raws[s["id"]])["speakers"] for s in scenes})):
        print(title, " · ".join(f"{name} {'/'.join(map(str, row))}" for name, row in zip(("성별", "말투"), grade(scenes, found).values())))
    for scene in scenes:
        brief = settle(scene, raws[scene["id"]])
        print(f"- {scene['id']}: {brief['scene']} | {brief['topic']} | {brief['terms']}")
        print("   " + " / ".join(f"{name}: {card(who)}" for name, who in brief["speakers"].items()))


if __name__ == "__main__":
    main()
