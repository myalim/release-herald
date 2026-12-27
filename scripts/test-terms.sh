#!/usr/bin/env bash
# 용어 표기 회귀 테스트 — 원문에 있는 용어만 바꾸는지, 요약 이외의 값은 유지하는지 검사한다.
#
#   사용법: ./scripts/test-terms.sh
#   전제:   python3 · jq · data/summaries.json (네트워크·사용량 0)

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
chk() { # chk <이름> <실제> <기대>
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  ✓ %s\n' "$1"
  else FAIL=$((FAIL+1)); printf '  ✗ %s — 기대=%s 실제=%s\n' "$1" "$3" "$2"; fi
}
norm() { PYTHONPATH="$HERE" python3 -c 'import sys, terms; print(terms.normalize(*sys.argv[1:]))' "$1" "$2"; }

echo "── 표기 ──"
chk "영어 표기와 조사는 띄어 씀"             "$(norm '훅을 건너뛴 플러그인이' 'a plugin skipped a hook')" 'hook 을 건너뛴 plugin 이'
chk "원문에 없으면 유지"         "$(norm '압축 응답 오류와 웹훅' 'a compressed response and a webhook')" '압축 응답 오류와 웹훅'
# shellcheck disable=SC2016  # 백틱은 요약에 있는 문자다
chk "백틱 안은 유지"             "$(norm '`훅` 훅' 'hook')" '`훅` hook'
chk "동작을 풀어 쓴 표현은 유지"   "$(norm '압축된 대화의 자동 압축' 'auto-compact in a compacted conversation')" '압축된 대화의 자동 compaction'
chk "받침이 달라지면 조사도 바꿈"  "$(norm '대화 기록을 열 때 대화 기록이' 'the transcript')" 'transcript 를 열 때 transcript 가'
chk "  받침 없는 표기에서 있는 용어로"  "$(norm '자동 컴팩트를' 'auto-compact')" '자동 compaction 을'
chk "복수형은 단수로 바꾸고 인용은 유지" "$(norm 'hooks 가 아닌 "N hooks ran"' 'hooks')" 'hook 가 아닌 "N hooks ran"'
chk "하이픈으로 연결된 원문"         "$(norm '훅 세션' 'hook-driven sessions')" 'hook 세션'
chk "긴 표기를 먼저 치환"               "$(norm '워크플로우와 워크플로' 'workflows')" 'workflow 와 workflow'
chk "mod 를 모드·플러그인으로 적은 요약" "$(norm '모드를 켜면 플러그인이, mods 가' "a mod's pane")" 'mod 를 켜면 mod 가, mod 가'
chk "mode 는 유지"               "$(norm '읽기 전용 모드 개선' 'Improved read-only mode')" '읽기 전용 모드 개선'
chk "mod 와 mode 가 함께 있을 때"  "$(norm 'accept-edits 모드에서 모드를 만들던 문제' 'creating a mod in accept-edits mode')" 'accept-edits 모드에서 mod 를 만들던 문제'
# shellcheck disable=SC2016  # 백틱은 요약에 있는 문자다
chk "  구분할 수 없으면 유지"  "$(norm '`plan` 모드에서 읽기 전용 모드 mod 수정' 'a mod in `plan` and read-only mode')" '`plan` 모드에서 읽기 전용 모드 mod 수정'
chk "  mod 가 이미 있으면 유지"  "$(norm 'mod 가 모드를 바꾸던 문제' 'a mod changing the permission mode')" 'mod 가 모드를 바꾸던 문제'
chk "  원문에 mode 가 없는 경우"   "$(norm 'mod 패널이 헤드리스 모드에서 멈춤' 'a mod pane hanging when headless')" 'mod 패널이 헤드리스 모드에서 멈춤'
chk "파일·명령 이름은 유지"      "$(norm 'hooks.json 과 /skills 와 .claude/skills/ 의 skills' 'hooks and skills')" 'hooks.json 과 /skills 와 .claude/skills/ 의 skill'
chk "다른 뜻이 원문에 함께 있으면 유지" "$(norm 'gzip 압축과 조건 분기, 포크' 'gzip after auto-compact; a branch in a fork')" 'gzip 압축과 조건 분기, fork'
chk "compact 가 형용사이면 유지"   "$(norm '메뉴 압축' 'menus are more compact')" '메뉴 압축'

echo "── 일반 용어 ──"
chk "조사는 붙여 씀"               "$(norm '크래시를 막고 다이얼로그가 닫힘' 'a crash when a dialog closes')" '비정상 종료를 막고 대화상자가 닫힘'
chk "받침이 달라지면 조사도 바꿈"  "$(norm '심링크를 팀메이트가' 'a teammate symlink')" '심볼릭 링크를 팀원이'
chk "동사의 활용형도 치환"            "$(norm '크래시하던 문제와 크래시가 나던 문제' 'crashing')" '비정상 종료되던 문제와 비정상 종료되던 문제'
chk "  용어표에 없는 활용형도 치환"      "$(norm '크래시할 때, 크래시했던' 'crashed')/$(norm '충돌한 뒤' 'crashed')" '비정상 종료될 때, 비정상 종료됐던/비정상 종료된 뒤'
chk "conflict 의 충돌은 유지"    "$(norm '병합 충돌' 'crashed on a merge conflict')" '병합 충돌'
chk "conflict 는 충돌로"            "$(norm 'merge conflict 가 컨플릭트로, conflict 으로' 'crashed on a merge conflict')" 'merge 충돌이 충돌로, 충돌로'
chk "crash 의 충돌은 치환"         "$(norm '설정값이 충돌하던 문제' 'a setting that crashed')" '설정값이 비정상 종료되던 문제'
chk "영어 표기의 띄어 쓴 조사는 붙임" "$(norm 'push 가 거부된 뒤 push 한 커밋' 'a rejected push')" '푸시가 거부된 뒤 푸시한 커밋'
chk "  조사가 아닌 다음 낱말은 유지" "$(norm 'push 이후 symlink 도구' 'after a push, the symlink tool')" '푸시 이후 심볼릭 링크 도구'
# shellcheck disable=SC2016  # 백틱은 요약에 있는 문자다
chk "명령 이름은 유지"           "$(norm 'git push 와 `push` 와 self-hosted-runner' 'git push and `push` on a self-hosted runner')" 'git push 와 `push` 와 self-hosted-runner'
chk "  한글 용어와 hook 은 git 뒤에서도 치환" "$(norm 'git 훅과 git 머지' 'git hooks on merge')" 'git hook 과 git 병합'
chk "긴 표기를 먼저 치환"               "$(norm '셀프호스티드 러너와 셀프호스트 runner 의' 'self-hosted runners')" '자체 호스팅 러너와 자체 호스팅 러너의'
chk "배경색은 유지"              "$(norm '배경 작업과 배경색' 'a background task')" '백그라운드 작업과 배경색'
chk "렌더러는 유지"              "$(norm '렌더러가 다시 렌더하던' 'the renderer rendering twice')" '렌더러가 다시 렌더링하던'
chk "mode 이름의 표기"             "$(norm '플랜 모드와 자동 모드' 'plan mode and auto mode')" 'plan 모드와 auto 모드'
chk "  영어로 적은 이름도 치환"           "$(norm 'plan mode 에서 Auto mode 로' 'plan mode and auto mode')" 'plan 모드에서 auto 모드로'
chk "줄여 적은 표기"               "$(norm '화면 낭독 모드와 스크린리더의 노력 선택기' 'screen reader effort')" '스크린 리더 모드와 스크린 리더의 effort 선택기'

chk "겹조사와 활용형도 붙여 씀"       "$(norm 'runner 에는, push 할 때, teammate 와의, push 했던' 'a teammate runner push')" '러너에는, 푸시할 때, 팀원과의, 푸시했던'
chk "수 관형사 한은 유지"        "$(norm 'push 한 번으로 push 한 커밋' 'push')" '푸시 한 번으로 푸시한 커밋'
chk "붙여 쓴 겹조사도 받침에 맞춤" "$(norm '팀메이트나 팀메이트라는 팀메이트와의 팀메이트로도' 'teammate')" '팀원이나 팀원이라는 팀원과의 팀원으로도'
chk "용어가 이미 있으면 충돌은 유지" "$(norm '키 충돌로 크래시' 'crash when keybindings are the same')" '키 충돌로 비정상 종료'
chk "stack trace 는 race 가 아님"  "$(norm 'hook 이 충돌하던 문제' 'a hook crash with a stack trace')" 'hook 이 비정상 종료되던 문제'
chk "파일 이름은 그대로"           "$(norm 'runner.sh 와 symlink.txt' 'the runner symlink')" 'runner.sh 와 symlink.txt'
chk "머지않아는 유지"            "$(norm '머지않아 머지' 'merge')" '머지않아 병합'

echo "── 받침과 포함된 표기 ──"
row() { # row <batchim> <요약> — 영어 표기 PR 로 치환한다
  jq -n --argjson b "$1" '{terms: [{term: "PR", name: "pull request", en: "pull requests?", ko: ["pull request", "풀 리퀘스트"], batchim: $b}]}' > "$TMP/row.json"
  PYTHONPATH="$HERE" python3 -c 'import sys, json, terms; print(terms.normalize(sys.argv[1], "a pull request", terms.compile_terms(json.load(open(sys.argv[2])))))' "$2" "$TMP/row.json"
}
chk "받침을 정하지 않으면 조사 앞은 유지" "$(row null 'pull request 를 여는 pull request 목록, 풀 리퀘스트가')" 'pull request 를 여는 PR 목록, 풀 리퀘스트가'
chk "받침을 정하면 조사도 맞춤"    "$(row true 'pull request 를 풀 리퀘스트로')" 'PR 을 PR 으로'
chk "  ㄹ 받침은 로"               "$(row '"ㄹ"' 'pull request 를 풀 리퀘스트로')" 'PR 을 PR 로'
jq -n '{terms: [{term: "일일 한도", name: "limit", en: "limit", ko: ["한도"]}]}' > "$TMP/in.json"
chk "용어에 포함된 표기는 한 번만 치환" "$(PYTHONPATH="$HERE" python3 -c 'import sys, json, terms; print(terms.normalize("한도와 일일 한도", "limit", terms.compile_terms(json.load(open(sys.argv[1])))))' "$TMP/in.json")" "일일 한도와 일일 한도"

echo "── 원문의 백틱과 따옴표 ──"
# shellcheck disable=SC2016  # 백틱은 요약과 원문에 있는 문자다
{
chk "원문에 없는 백틱은 제거"      "$(norm '`/rename` 과 `Ctrl+O` 수정' 'Fixed /rename and Ctrl+O')" '/rename 과 Ctrl+O 수정'
chk "원문의 백틱을 추가"           "$(norm 'claude --help 에 attach·rm 추가' 'Added `attach` and `rm` to `claude --help`')" '`claude --help` 에 `attach`·`rm` 추가'
chk "원문의 따옴표로 바꿈"         "$(norm '`Not run` 과 '"'2 of 5'"' 와 Try again 표시' 'Shows "Not run", "2 of 5" and "Try again"')" '"Not run" 과 "2 of 5" 와 "Try again" 표시'
chk "문장부호 하나도 치환"              "$(norm '`/` 메뉴' 'the "/" menu')" '"/" 메뉴'
chk "표시 사이의 구분 기호는 무시" "$(norm '`/`·`?` 처리' 'a trailing slash or `?`/`#`')" '`/`·`?` 처리'
chk "원문에 없는 문자열의 표시는 유지" "$(norm '`$TMPDIR` 과 "전환" 안내' 'writes to `$TMPDIR/x`')" '`$TMPDIR` 과 "전환" 안내'
chk "원문에 둘 다 있으면 추가하지 않음" "$(norm '`git` 래퍼와 git 명령' 'git commands and a `git` wrapper')" '`git` 래퍼와 git 명령'
chk "  복수형이 있는 경우도 동일"        "$(norm 'hook 이 두 번 실행되던 문제' 'Hooks running twice and a `hook` field')" 'hook 이 두 번 실행되던 문제'
chk "더 긴 이름의 일부는 유지"   "$(norm 'claude agents 와 my-claude 와 /claude' '`claude`')" 'claude agents 와 my-claude 와 /claude'
chk "인용한 화면 문구의 용어는 그대로" "$(norm '"Open plugins dialog" 의 플러그인' 'plugins in "Open plugins dialog"')" '"Open plugins dialog" 의 plugin'
chk "  원문에 없는 인용은 바꿈"     "$(norm '"훅 켜기" 안내' 'a hook tip')" '"hook 켜기" 안내'
chk "따옴표 사이의 용어는 바꿈"    "$(norm '"가" 훅 "나"' 'hook')" '"가" hook "나"'
chk "용어로 바뀐 말에도 백틱"      "$(norm '거부 규칙' 'a `deny` rule')" '`deny` 규칙'
}

echo "── [VSCode] 머리말 ──"
chk "조사가 이어지면 VS Code 를 남김" "$(norm 'VS Code 에서의 속도 개선' '[VSCode] x')/$(norm 'VS Code 와의 연결' '[VSCode] x')" '[VSCode] VS Code 에서의 속도 개선/[VSCode] VS Code 와의 연결'
chk "버전 앞의 VS Code 는 유지"    "$(norm 'VS Code 1.103 에서 멈추던 문제' '[VSCode] x')" '[VSCode] VS Code 1.103 에서 멈추던 문제'
chk "띄어쓰기가 다른 머리말도 통일" "$(norm '[VS Code] 속도' '[VSCode] x')/$(norm '[VSCode]속도' '[VSCode] x')" '[VSCode] 속도/[VSCode] 속도'
chk "풀어 쓴 머리말을 치환"        "$(norm 'VS Code 에서 멈추던 문제 수정' '[VSCode] Fixed a hang')" '[VSCode] 멈추던 문제 수정'
chk "콜론 머리말을 치환"           "$(norm 'VSCode: 속도 개선' '[VSCode] Faster')" '[VSCode] 속도 개선'
chk "누락된 머리말을 추가"           "$(norm '속도 개선' '[VSCode] Faster')" '[VSCode] 속도 개선'
chk "주어인 VS Code 는 유지"       "$(norm 'VS Code 가 멈추던 문제 수정' '[VSCode] Fixed a hang')" '[VSCode] VS Code 가 멈추던 문제 수정'
chk "원문에 머리말이 없으면 유지" "$(norm 'VS Code 에서 멈추던 문제 수정' 'Fixed a hang in VS Code')" 'VS Code 에서 멈추던 문제 수정'

echo "── 판정기에게 주는 표기 ──"
chk "원문에 나온 용어만"           "$(PYTHONPATH="$HERE" python3 -c 'import json, terms; print(json.dumps(terms.glossary(["Fixed a crash in hooks", "a dialog"]), ensure_ascii=False, sort_keys=True))')" '{"crash": "비정상 종료", "dialog": "대화상자", "hook": "hook"}'

echo "── 데이터 ──"
S="$TMP/summaries.json"
LONG="훅 $(printf '가%.0s' $(seq 1 77))"
# 판정할 때 이미 80자를 초과한 요약. 앞의 것은 바꾸면 짧아지고 뒤의 것은 길어진다.
OVER="$(printf '가%.0s' $(seq 1 80))"
# 최신 릴리스는 항목을 고정하고 나머지는 실제 데이터를 사용하여 전체를 치환해도 다른 필드가 유지되는지 검사한다.
jq --arg long "$LONG" --arg marked "훅 --x $(printf '가%.0s' $(seq 1 71))" --arg over "$OVER" '.releases[0].items = [
    {kind: "fixed", impact: "user", weight: 1, ko: "훅 수정", en: "Fixed a hook", area: ["hooks"]},
    {kind: "fixed", impact: "user", weight: 2, ko: $long, en: "Fixed a long hook"},
    {kind: "fixed", impact: "user", weight: 2, ko: $marked, en: "Fixed a hook with `--x`"},
    {kind: "fixed", impact: "user", weight: 2, ko: ("hooks " + $over), en: "Fixed hooks"},
    {kind: "fixed", impact: "user", weight: 2, ko: ("훅 " + $over), en: "Fixed a hook"}]' "$HERE/../data/summaries.json" > "$S"
cp "$S" "$TMP/orig.json"
run() { python3 "$HERE/build.py" terms --summaries "$S" > "$TMP/out" 2>&1; echo $?; }
chk "종료코드 0"                   "$(run)" "0"
chk "용어표의 표기로 치환"               "$(jq -r '.releases[0].items[0].ko' "$S")" "hook 수정"
chk "80자를 초과하면 유지하고 알림" "$(jq -r '.releases[0].items[1].ko' "$S")$(grep -c '80자를 초과하여' "$TMP/out" | sed 's/[1-9][0-9]*/ 알림/')" "$LONG 알림"
chk "표시 때문에 초과하면 용어만 치환" "$(jq -r '.releases[0].items[2].ko' "$S")" "hook --x $(printf '가%.0s' $(seq 1 71))"
chk "이미 80자를 초과한 요약은 길어지지 않을 때만 치환" "$(jq -r '.releases[0].items[3,4].ko[:6]' "$S" | tr '\n' '/')" "hook 가/훅 가가가가/"
chk "요약 이외의 값은 유지"           "$(jq -c 'del(.releases[].items[].ko)' "$S" | cksum)" "$(jq -c 'del(.releases[].items[].ko)' "$TMP/orig.json" | cksum)"
chk "계약 통과"                    "$(python3 "$HERE/build.py" validate "$S" >/dev/null 2>&1; echo $?)" "0"
cp "$S" "$TMP/once.json"
GITHUB_OUTPUT="$TMP/gh" run >/dev/null
chk "두 번째 실행에서는 변경 없음" "$(cat "$TMP/gh") $(cmp -s "$S" "$TMP/once.json" && echo 같음)" "changed=0 같음"

echo "── 터미널 밖의 변경 ──"
C="$TMP/scope.json"
jq '.releases[0].items = [("[VSCode] a", "[Claude Code on the web] a", "[Claude Tag] a", "[Code Review] a", "Self-hosted runner: a", "Gateway: a",
    "[Cloud sessions] a", "[Remote Control] a", "Fixed a [VSCode] label", "Fixed the VS Code terminal")
    | {kind: "fixed", impact: "user", weight: 1, ko: "수정", en: .}] | .releases |= .[:1]' "$HERE/../data/summaries.json" > "$C"
scope() { GITHUB_OUTPUT="$TMP/gh2" python3 "$HERE/build.py" scope --summaries "$C" >/dev/null 2>&1; echo $?; }
chk "머리말로 정해지는 것만 숨김"  "$(scope) $(jq -r '[.releases[0].items[].impact[:1]] | add' "$C")" "0 iiiiiiuuuu"
INSIDE="$TMP/inside.json"
jq '.releases[0].items = [("[VSCode] Fixed the integrated terminal", "[VSCode] Changed diffs from a terminal session", "[VSCode] Reverted `claude auth status`",
    "[Claude Code on the web] Fixed Remote Control", "[Claude Code on the web] Improved /autocompact (in a terminal, this needs v2)", "[Code Review] Fixed `/ultrareview`", "[VSCode] Fixed Remote Control in the panel")
    | {kind: "fixed", impact: "user", weight: 1, ko: "수정", en: .}]' "$C" > "$INSIDE"
python3 "$HERE/build.py" scope --summaries "$INSIDE" >/dev/null
chk "터미널에서도 발생하는 항목은 판정을 유지" "$(jq -r '[.releases[0].items[].impact[:1]] | add' "$INSIDE")" "uuuuuui"
chk "중요도는 유지"              "$(jq -c '[.releases[0].items[].weight] | unique' "$C")" "[1]"
chk "두 번째 실행에서는 변경 없음" "$(scope) $(tr '\n' ' ' < "$TMP/gh2")" "0 hidden=6 hidden=0 "

echo
echo "통과 $PASS · 실패 $FAIL"
[ "$FAIL" -eq 0 ]
