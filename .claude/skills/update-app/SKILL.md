---
name: update-app
description: >
  Test, build, install and restart VAutoLang on this Mac with scripts/update_app.sh.
  Use after adding or fixing a feature when the app has to be built, tested, installed,
  replaced, restarted or rolled back, or when build caches should be cleaned — e.g.
  "빌드해줘", "설치해줘", "교체해줘", "재시작해줘", "최신 변경까지 빌드해서 교체해줘",
  "되돌려줘", "빌드 캐시 정리해줘". Use this instead of writing xcodebuild, backup,
  quit or install commands by hand.
---

# 앱 빌드와 교체

손으로 명령을 늘어놓지 말고 `scripts/update_app.sh`를 부릅니다.

| 하려는 일 | 명령 |
|---|---|
| 테스트·빌드·교체·다시 켜기 전부 | `scripts/update_app.sh` |
| 고치는 중 확인 | `scripts/update_app.sh test [검사이름 ...]` |
| 앱은 그대로 두고 빌드까지 | `scripts/update_app.sh build [검사이름 ...]` |
| 빌드해 둔 앱으로 교체 | `scripts/update_app.sh install` |
| 교체 없이 껐다 켜기 | `scripts/update_app.sh restart` |
| 앱이 작업 중인지 보기 | `scripts/update_app.sh check` |
| 직전 앱으로 되돌리기 | `scripts/update_app.sh rollback` |
| 빌드 캐시 지우기 | `scripts/update_app.sh clean` |

검사 이름은 `Tests/EditorIntegration/*.swift`의 파일 이름입니다. 고친 기능과 관련된 것만 고릅니다.
전부 실행할 때도 이름을 줄 수 있습니다: `scripts/update_app.sh all BatchQueue EditShare`.

## 지킬 것

- 전체 실행, `install`, `restart`, `rollback`은 쓰고 있는 앱을 끕니다. 사용자가 교체나 재시작을 요청했을 때만 실행합니다.
  기능 추가만 요청받았으면 `build`까지만 하고 교체할지 묻습니다.
- 종료 코드 3은 앱이 작업 중이라 교체하지 않았다는 뜻입니다. 무엇이 돌고 있는지 알리고 기다릴지 묻습니다.
  `--force`는 사용자가 작업을 멈춰도 된다고 말했을 때만 붙입니다.
- 2분 넘게 걸릴 수 있으니 백그라운드로 실행합니다.
- 실패하면 `.build/logs/`의 기록을 보고 원인을 고칩니다. 앱을 강제로 끄거나 잠금을 무시하지 않습니다.
- 교체한 뒤에는 바꾼 기능이 새 앱에서 되는지 따로 확인합니다. 스크립트는 앱이 켜져 있는지까지만 봅니다.
