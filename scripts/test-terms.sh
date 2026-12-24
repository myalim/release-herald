#!/usr/bin/env bash
# 공식 용어 표기 회귀 테스트 — 원문에 있는 용어만 바꾸는지, 요약 말고는 아무것도 건드리지 않는지.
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
chk "조사는 띄어 붙임"             "$(norm '훅을 건너뛴 플러그인이' 'a plugin skipped a hook')" 'hook 을 건너뛴 plugin 이'
chk "원문에 없으면 그대로"         "$(norm '압축 응답 오류와 웹훅' 'a compressed response and a webhook')" '압축 응답 오류와 웹훅'
# shellcheck disable=SC2016  # 백틱은 요약의 글자 그대로다
chk "백틱 안은 그대로"             "$(norm '`훅` 훅' 'hook')" '`훅` hook'
chk "동작을 풀어 쓴 말은 그대로"   "$(norm '압축된 대화의 자동 압축' 'auto-compact in a compacted conversation')" '압축된 대화의 자동 compaction'
chk "받침이 달라지면 조사도 바꿈"  "$(norm '대화 기록을 열 때 대화 기록이' 'the transcript')" 'transcript 를 열 때 transcript 가'
chk "  받침 없는 표기에서 있는 용어로"  "$(norm '자동 컴팩트를' 'auto-compact')" '자동 compaction 을'
chk "복수형은 단수로, 인용은 그대로" "$(norm 'hooks 가 아닌 "N hooks ran"' 'hooks')" 'hook 가 아닌 "N hooks ran"'
chk "하이픈으로 이은 원문"         "$(norm '훅 세션' 'hook-driven sessions')" 'hook 세션'
chk "긴 표기를 먼저"               "$(norm '워크플로우와 워크플로' 'workflows')" 'workflow 와 workflow'
chk "mod 를 모드·플러그인으로 적은 것" "$(norm '모드를 켜면 플러그인이, mods 가' "a mod's pane")" 'mod 를 켜면 mod 가, mod 가'
chk "mode 는 그대로"               "$(norm '플랜 모드 개선' 'Improved plan mode')" '플랜 모드 개선'
chk "mod 와 mode 가 함께 있을 때"  "$(norm 'accept-edits 모드에서 모드를 만들던 문제' 'creating a mod in accept-edits mode')" 'accept-edits 모드에서 mod 를 만들던 문제'
# shellcheck disable=SC2016  # 백틱은 요약의 글자 그대로다
chk "  어느 쪽인지 모르면 그대로"  "$(norm '`plan` 모드에서 읽기 전용 모드 mod 수정' 'a mod in plan and read-only mode')" '`plan` 모드에서 읽기 전용 모드 mod 수정'
chk "  mod 를 이미 적었으면 그대로"  "$(norm 'mod 가 모드를 바꾸던 문제' 'a mod changing the permission mode')" 'mod 가 모드를 바꾸던 문제'
chk "  원문이 mode 라고 안 적어도"   "$(norm 'mod 패널이 헤드리스 모드에서 멈춤' 'a mod pane hanging when headless')" 'mod 패널이 헤드리스 모드에서 멈춤'
chk "파일·명령 이름은 그대로"      "$(norm 'hooks.json 과 /skills 와 .claude/skills/ 의 skills' 'hooks and skills')" 'hooks.json 과 /skills 와 .claude/skills/ 의 skill'
chk "다른 뜻이 원문에 함께 있으면 그대로" "$(norm 'gzip 압축과 조건 분기, 포크' 'gzip after auto-compact; a branch in a fork')" 'gzip 압축과 조건 분기, fork'
chk "compact 가 형용사면 그대로"   "$(norm '메뉴 압축' 'menus are more compact')" '메뉴 압축'

echo "── 데이터 ──"
S="$TMP/summaries.json"
LONG="훅 $(printf '가%.0s' $(seq 1 77))"
# 최신 릴리스는 항목을 고정하고 나머지는 실제 데이터로 둔다 — 전체를 바꿔도 다른 필드가 그대로인지 본다.
jq --arg long "$LONG" '.releases[0].items = [
    {kind: "fixed", impact: "user", weight: 1, ko: "훅 수정", en: "Fixed a hook", area: ["hooks"]},
    {kind: "fixed", impact: "user", weight: 2, ko: $long, en: "Fixed a long hook"}]' "$HERE/../data/summaries.json" > "$S"
cp "$S" "$TMP/orig.json"
run() { python3 "$HERE/build.py" terms --summaries "$S" > "$TMP/out" 2>&1; echo $?; }
chk "종료코드 0"                   "$(run)" "0"
chk "새 표기로 바꿈"               "$(jq -r '.releases[0].items[0].ko' "$S")" "hook 수정"
chk "80자를 넘으면 그대로 두고 알림" "$(jq -r '.releases[0].items[1].ko' "$S")$(grep -c '80자를 넘어' "$TMP/out" | sed 's/[1-9][0-9]*/ 알림/')" "$LONG 알림"
chk "요약 말고는 그대로"           "$(jq -c 'del(.releases[].items[].ko)' "$S" | cksum)" "$(jq -c 'del(.releases[].items[].ko)' "$TMP/orig.json" | cksum)"
chk "계약 통과"                    "$(python3 "$HERE/build.py" validate "$S" >/dev/null 2>&1; echo $?)" "0"
cp "$S" "$TMP/once.json"
GITHUB_OUTPUT="$TMP/gh" run >/dev/null
chk "두 번째 실행은 바꿀 것이 없음" "$(cat "$TMP/gh") $(cmp -s "$S" "$TMP/once.json" && echo 같음)" "changed=0 같음"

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
chk "터미널에서도 겪는 항목은 판정을 유지" "$(jq -r '[.releases[0].items[].impact[:1]] | add' "$INSIDE")" "uuuuuui"
chk "중요도는 그대로"              "$(jq -c '[.releases[0].items[].weight] | unique' "$C")" "[1]"
chk "두 번째 실행은 바꿀 것이 없음" "$(scope) $(tr '\n' ' ' < "$TMP/gh2")" "0 hidden=6 hidden=0 "

echo
echo "통과 $PASS · 실패 $FAIL"
[ "$FAIL" -eq 0 ]
