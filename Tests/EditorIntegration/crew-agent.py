"""총괄·담당 구조를 실제 채팅창 경로로 확인합니다. 모델 대신 정해진 답을 주는 서버를 씁니다."""
import json
import os
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import subprocess
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[2]
PRODUCTS = Path(os.getenv("DEBUG_PRODUCTS", ROOT / ".build/DerivedData/Build/Products/Debug"))
APP = PRODUCTS / "VAutoLang.app/Contents/MacOS"
MIXED = "화면은 세로로 바꾸고 자막은 노란색으로"
GOOD = {
    "화면·그래픽": dict(tool="set_aspect_ratio", args=dict(preset="shortForm9x16")),
    "자막·번역": dict(tool="style_subtitle", args=dict(color="노랑")),
    "소리": dict(tool="set_volume", args=dict(target="배경음악", percent=50)),
}


class Crew(BaseHTTPRequestHandler):
    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        name = req["response_format"]["json_schema"]["name"]
        system, user = (msg["content"] for msg in req["messages"])
        role = next((r for r in GOOD if f"‘{r}’ 담당" in system), None)
        self.server.calls.append(role or name)
        if role:
            # 담당은 자기 도구만 봅니다.
            assert sum(tool["tool"] in system for tool in GOOD.values()) == 1, system
            action = GOOD[role]
            fixing = "[이전 답의 문제" in user
            if role == "소리" and (self.server.mode == "reject" or self.server.mode == "repair" and not fixing):
                action = dict(tool="fade_audio", args={"target": "배경음악", "out": 3})
            out = dict(reply="", actions=[action])
        elif name == "edit_direction":
            out = dict(goal="확인", lookup="none", query="", tasks=["작업"])
        else:
            count = req["response_format"]["json_schema"]["schema"]["properties"]["decisions"]["minItems"]
            out = dict(decisions=["ok"] * count, question="")
        body = json.dumps(dict(choices=[dict(message=dict(role="assistant", content=json.dumps(out)), finish_reason="stop")])).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


def test():
    with tempfile.TemporaryDirectory() as directory, HTTPServer(("127.0.0.1", 0), Crew) as server:
        fixture, binary = Path(directory) / "trip.mp4", Path(directory) / "AgentRequests"
        subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=duration=60:size=320x180:rate=24",
                        "-c:v", "libx264", "-preset", "ultrafast", fixture], check=True)
        subprocess.run(["swiftc", "-parse-as-library", "-swift-version", "6", "-target",
                        os.uname().machine + "-apple-macos26.0", "-I", PRODUCTS, "-F", PRODUCTS,
                        "-Xlinker", "-rpath", "-Xlinker", PRODUCTS, "-Xlinker", "-rpath", "-Xlinker", APP,
                        "-framework", "VideoLingoCore", APP / "VAutoLang.debug.dylib", "AgentRequests.swift",
                        "AgentPhrases.swift", "AgentCompound.swift", "AgentMixed.swift", "-o", binary], cwd=Path(__file__).parent, check=True)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        look, caption, sound = GOOD
        review = ["edit_direction", "edit_task_review"]
        cases = [("good", MIXED, "YES", [look, caption, sound], "SCORE 1 0 0"),
                 # 따로 정하지 않으면 새 구조를 씁니다.
                 ("default", MIXED, None, [look, caption, sound], "SCORE 1 0 0"),
                 ("repair", MIXED, "YES", [look, caption, sound, sound], "SCORE 1 0 0"),
                 # 한 담당이 끝내 틀리면 나머지도 적용하지 않습니다.
                 ("reject", MIXED, "YES", [look, caption, sound, sound], "SCORE 0 1 0"),
                 # 스위치가 꺼졌거나 한 분야 요청이면 지금 구조를 씁니다.
                 ("off", MIXED, "NO", review, "SCORE 1 0 0"),
                 ("single", "전체를 1.5배속", "YES", review, "SCORE 1 0 0")]
        try:
            for server.mode, question, switch, calls, expected in cases:
                server.calls = []
                out = subprocess.run([binary, fixture, f"http://127.0.0.1:{server.server_port}/v1", "0", "1",
                                      "-editChat.speakReplies", "NO", *(["-editChat.orchestrator", switch] if switch else [])], check=True, timeout=40, text=True,
                                     env=dict(os.environ, SET="practice,compound", ONLY=question), stdout=subprocess.PIPE).stdout
                assert server.calls == calls, (server.mode, server.calls, out)
                assert expected in out, (server.mode, out)
                print("PASS", server.mode, len(calls), expected)
        finally:
            server.shutdown()


if __name__ == "__main__":
    test()
