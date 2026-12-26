#!/usr/bin/env bash
# 영역 판정 회귀 테스트 — 영역이 없는 릴리스의 선택(area-pending), 판정(area-all.sh), 추가(attach-area)를 검사한다.
#
# 판정기에 원문만 전달하는지, 영역 이외의 값을 유지하는지, 영역을 추가하지 못한 릴리스가 다음 실행에서 다시 대상이
# 되는지, 그 실패를 한 번만 알리는지 검사한다. 판정기는 모의 명령으로 대체하여 사용량이 없다.
#
#   사용법: ./scripts/test-area-all.sh
#   전제:   python3 · jq · data/summaries.json (fixture 원본)

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../data/summaries.json"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
chk() { # chk <이름> <실제> <기대>
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  ✓ %s\n' "$1"
  else FAIL=$((FAIL+1)); printf '  ✗ %s — 기대=%s 실제=%s\n' "$1" "$3" "$2"; fi
}

S="$TMP/summaries.json"; PEND="$TMP/pending"; AREAS="$TMP/areas"
# 최신 릴리스는 항목을 고정한다. 실제 데이터를 그대로 쓰면 접두어 항목의 유무와 위치가 달라진다.
# 2·4번은 접두어로 영역이 정해지는 항목이고, 5번은 목록에 없는 접두어라 판정기가 정한다.
seed() {
  jq 'del(.releases[].items[].area)
    | .releases[0].items = [("Fixed a", "[VSCode] Fixed b", "Fixed c", "[Claude Tag] Fixed d", "[New Surface] Fixed e")
        | {kind: "fixed", impact: "user", weight: 2, ko: "수정", en: .}]' "$SRC" > "$S"
  cp "$S" "$TMP/orig.json"
}

# 모의 판정기. $STUB_MODE 로 출력의 형태를 정하고, 전달받은 입력의 항목 키를 기록한다.
cat > "$TMP/stub" <<'STUB'
#!/bin/sh
in="$1"; out="$2"
jq -c '[.items[] | keys] | add // [] | unique' "$in" > "$SEEN"
# answer <jq 식> — 요청한 번호마다 ["hooks"] 를 답하고, 식으로 그 답을 변경한다.
answer() { jq "{version, areas: (.items | map({key: (.n | tostring), value: [\"hooks\"]}) | from_entries)} | $1" "$in" > "$out"; }
case "$STUB_MODE" in
  ok)      answer . ;;
  two)     answer '.areas[] = ["hooks","mcp"]' ;;
  short)   answer 'del(.areas["3"])' ;;
  extra)   answer '.areas["2"] = ["hooks"]' ;;
  dup)     answer . && sed 's/"3":/"1": ["mcp"], "3":/' "$out" > "$out.tmp" && mv "$out.tmp" "$out" ;;
  array)   answer '.areas |= [.[]]' ;;
  badval)  answer '.areas["1"] = ["security"]' ;;
  wrongv)  answer '.version = "v0.0.0"' ;;
  broken)  printf '{"version":' > "$out" ;;
  silent)  : ;;
  fail)    exit 1 ;;
esac
STUB
chmod +x "$TMP/stub"
export AREA_CMD="$TMP/stub" SEEN="$TMP/seen"

build() { python3 "$HERE/build.py" "$@"; }
pick()  { build area-pending --summaries "$S" --out-dir "$PEND" "$@" >/dev/null; find "$PEND" -name '*.json' | wc -l | tr -d ' '; }
# 선택한 릴리스의 버전. 파일 이름이 아니라 입력 파일의 version 을 읽는다.
picked() { cat "$PEND"/*.json 2>/dev/null | jq -r .version | sort -V; }
tag()   { STUB_MODE="$1" "$HERE/area-all.sh" "$PEND" "$AREAS" >/dev/null 2>&1; echo $?; }
# stderr(영역 누락 보고)만 받고 stdout 은 버리는 순서다.
# shellcheck disable=SC2069
attach() { build attach-area --pending-dir "$PEND" --areas-dir "$AREAS" --summaries "$S" 2>&1 >/dev/null; }
tagged_releases() { jq '[.releases[] | select((.items | length) > 0 and all(.items[]; has("area")))] | length' "$S"; }
others_same() { # 영역 이외의 값이 원본과 같은지 확인한다
  jq -S 'del(.releases[].items[].area) | del(.generated)' "$S" > "$TMP/a"; jq -S 'del(.generated)' "$TMP/orig.json" > "$TMP/b"
  cmp -s "$TMP/a" "$TMP/b" && echo y || echo n
}

echo "── 릴리스 선택 ──"
seed
chk "상한만큼 선택"                       "$(pick --limit 3)" "3"
chk "최신순으로 선택"                       "$(picked | tail -1)" "$(jq -r '.releases[0].version' "$S")"
chk "입력에는 번호와 원문만"              "$(cat "$PEND"/*.json | jq -c '[.items[] | keys] | add | unique' | sort -u)" '["en","n"]'
chk "접두어로 정해지는 항목은 제외"  "$(jq -c '[.items[].n]' "$PEND/$(jq -r '.releases[0].version' "$S").json")" '[1,3,5]'
EMPTY="$(jq '[.releases[] | select((.items | length) == 0)] | length' "$S")"
ALL="$(jq '.releases | length' "$S")"
chk "항목이 0개인 릴리스는 제외"       "$(pick)" "$((ALL - EMPTY))"

echo "── 정상 ──"
seed; pick --limit 3 >/dev/null
chk "영역 단계 종료 코드 0"               "$(tag ok)" "0"
chk "판정기는 번호와 원문만 받음"         "$(cat "$TMP/seen")" '["en","n"]'
OUT="$(attach)"
chk "선택한 릴리스에 영역을 추가"           "$(tagged_releases)" "3"
chk "접두어 항목은 코드의 값, 나머지는 판정기의 답" "$(jq -c '[.releases[0].items[].area[]]' "$S")" '["hooks","ide-desktop","hooks","claude-tag","hooks"]'
chk "영역 이외의 값은 유지"                  "$(others_same)" "y"
chk "영역 누락 보고 없음"               "$(printf '%s' "$OUT" | grep -c '영역 누락')" "0"
chk "결과가 계약을 충족"                  "$(build validate "$S" >/dev/null 2>&1 && echo y || echo n)" "y"
chk "다시 선택하면 영역이 있는 릴리스는 제외"      "$(pick --limit 3 >/dev/null; jq -r .version "$PEND"/*.json | grep -cxF -f <(jq -r '.releases[] | select((.items|length)>0 and all(.items[]; has("area"))) | .version' "$S"))" "0"

echo "── 잘못된 영역 — 추가하지 않고 한 번 알린 뒤 다음 실행의 대상으로 유지 ──"
for mode in two short extra dup array badval wrongv broken silent fail; do
  seed; pick --limit 1 >/dev/null; V="$(picked)"
  chk "$mode → 영역 단계의 종료 코드 0"   "$(tag "$mode")" "0"
  OUT="$(attach)"
  chk "$mode → 영역을 추가하지 않음"          "$(tagged_releases)" "0"
  chk "$mode → 파일은 유지"             "$(others_same)" "y"
  chk "$mode → 영역 누락 한 줄"         "$(printf '%s' "$OUT" | grep -c "영역 누락: $V")" "1"
  chk "$mode → 다음 실행의 대상"          "$(pick --limit 1 >/dev/null; picked)" "$V"
done

seed; pick --limit 1 >/dev/null; tag short >/dev/null
chk "누락된 번호를 출력"                  "$(attach | grep -c '누락 3 ')" "1"

echo "── 이전 실행의 결과 ──"
seed; pick --limit 1 >/dev/null; mkdir -p "$AREAS"; echo '{"version":"v9.9.9","areas":{}}' > "$AREAS/v9.9.9.json"
tag ok >/dev/null
chk "이전 영역 파일을 삭제"             "$([ -e "$AREAS/v9.9.9.json" ] && echo y || echo n)" "n"

echo
echo "통과 $PASS · 실패 $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
