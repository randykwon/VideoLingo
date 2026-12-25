"""Run the real chat composer against a local, deterministic two-stage server."""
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


class Planner(BaseHTTPRequestHandler):
    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        name = req["response_format"]["json_schema"]["name"]
        system, user = (msg["content"] for msg in req["messages"])
        assert "기능 위키" in system and self.server.question in user
        if name == "edit_direction" or self.server.mode not in ("scene", "repair", "reject"):
            assert "흑돼지" not in user and "영상 근거" not in user
        if self.server.mode == "help":
            assert "현재 프로젝트 상태" not in user and "프로젝트 길이" not in user
        if name == "edit_direction":
            out = dict(goal="방향확인번호42", lookup="list_clips", query="", tasks=["구간 확인", "속도 변경"])
        elif self.server.mode in ("repair", "reject"):
            if name == "edit_agent_final":
                assert "분할 시각이 클립 경계" in user
            t = 30 if self.server.mode == "repair" and name == "edit_agent_final" else 0
            out = dict(reply="", actions=[dict(tool="split_at", args=dict(time=t))])
        elif name == "chat_answer":
            out = dict(reply="화면 비율을 세로 9:16으로 바꿔줘라고 요청하세요.")
        elif name == "edit_task_review" and self.server.mode == "scene":
            assert "흑돼지" in user and "영상 근거" in user and "방향확인번호42" in user
            out = dict(decisions=["ok", "ok"], question="")
        elif name == "edit_task_review":
            assert all(s in user for s in ["방향확인번호42", "list_clips:", "속도 변경"])
            out = dict(decisions=self.server.votes, question="" if self.server.votes == ["ok"] else "전체 구간인가요?")
        else:
            raise ValueError(name)
        self.server.calls.append(name)
        answer = dict(message=dict(role="assistant", content=json.dumps(out)), finish_reason="stop")
        body = json.dumps(dict(choices=[answer])).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def test():
    with tempfile.TemporaryDirectory() as directory, HTTPServer(("127.0.0.1", 0), Planner) as server:
        fixture = Path(directory) / "trip.mp4"
        binary = Path(directory) / "AgentRequests"
        subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=duration=60:size=320x180:rate=24",
                        "-c:v", "libx264", "-preset", "ultrafast", fixture], check=True)
        subprocess.run(["swiftc", "-parse-as-library", "-swift-version", "6", "-target",
                        os.uname().machine + "-apple-macos26.0", "-I", PRODUCTS, "-F", PRODUCTS,
                        "-Xlinker", "-rpath", "-Xlinker", PRODUCTS, "-Xlinker", "-rpath", "-Xlinker", APP,
                        "-framework", "VideoLingoCore", APP / "VAutoLang.debug.dylib", "AgentRequests.swift",
                        "AgentPhrases.swift", "AgentCompound.swift", "AgentMixed.swift", "-o", binary], cwd=Path(__file__).parent, check=True)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            cases = [("speed", "전체를 1.5배속", v) for v in [["ok"], ["ask"], [], ["ok", "ok"]]]
            cases += [("help", "세로로 바꾸려면", ["ok"]), ("scene", "시장 장면은 빼고", ["ok"])]
            cases += [("repair", "바다 얘기 시작", ["ok"]), ("reject", "바다 얘기 시작", ["ask"])]
            for server.mode, server.question, votes in cases:
                server.calls, server.votes = [], votes
                result = subprocess.run([binary, fixture, f"http://127.0.0.1:{server.server_port}/v1", "0", "1",
                                         "-editChat.speakReplies", "NO"], check=True, timeout=40, text=True,
                                        env=dict(os.environ, SET="practice,base", ONLY=server.question, TRACE_AGENT="1"),
                                        stdout=subprocess.PIPE)
                second = "chat_answer" if server.mode == "help" else "edit_task_review"
                if server.mode in ("repair", "reject"):
                    assert server.calls == ["edit_direction", "edit_agent", "edit_agent_final"], server.calls
                    assert "repair" in result.stdout, result.stdout
                else:
                    assert server.calls == ["edit_direction", second], server.calls
                expected_flow = {"speed": "list_clips → details", "help": "details",
                                 "scene": "video_context → list_clips → details",
                                 "repair": "video_context → list_clips → details",
                                 "reject": "video_context → list_clips → details"}
                assert "feature_wiki → direction → " + expected_flow[server.mode] in result.stdout, result.stdout
                expected = "SCORE 1 0 0" if votes == ["ok"] else "SCORE 0 1 0"
                assert expected in result.stdout, result.stdout
                print("PASS", server.mode, votes, expected)
        finally:
            server.shutdown()


if __name__ == "__main__":
    test()
