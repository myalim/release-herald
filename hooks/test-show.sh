#!/usr/bin/env bash
# show.sh 회귀 테스트 — 조회의 모든 경로를 검사한다.
#
# 조회에는 세션 시작 화면의 표시 기준을 적용하지 않으므로, weight 1 항목이 없는 릴리스의 변경도 출력하는지 검사한다.
#
#   사용법: ./hooks/test-show.sh
#   전제:   jq · data/summaries.json (fixture 원본)

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
SHOW="$HERE/show.sh"
SRC="$HERE/../data/summaries.json"

command -v jq >/dev/null 2>&1 || { echo "jq 가 필요합니다"; exit 2; }
[ -r "$SRC" ] || { echo "fixture 원본이 없습니다: $SRC"; exit 2; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
CACHE="$TMP/cache.json"; cp "$SRC" "$CACHE"
STATE="$TMP/state"

# 데이터가 갱신되어도 테스트가 실패하지 않도록 최신 버전은 데이터에서 읽고 과거 릴리스는 버전을 고정한다.
LATEST="$(jq -r '.releases[0].version' "$CACHE")"
COUNT="$(jq -r '.releases | length' "$CACHE")"
SHOWN=$(( COUNT > 10 ? 10 : COUNT ))   # 목록에는 최신 10개만 표시한다
W0="v2.1.258"    # impact:user 항목은 있으나 weight 1 항목이 없는 릴리스
INT="v2.1.260"   # impact:internal 항목이 있는 릴리스

PASS=0; FAIL=0
chk() { # chk <이름> <실제> <기대>
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  ✓ %s\n' "$1"
  else FAIL=$((FAIL+1)); printf '  ✗ %s — 기대=%s 실제=%s\n' "$1" "$3" "$2"; fi
}
run() { RELEASE_HERALD_CACHE="$CACHE" RELEASE_HERALD_STATE="$STATE" "$SHOW" "$@" 2>/dev/null; }
code() { RELEASE_HERALD_CACHE="$CACHE" RELEASE_HERALD_STATE="$STATE" "$SHOW" "$@" >/dev/null 2>&1; echo $?; }
# stderr 만 받고 stdout 은 버리는 순서다.
# shellcheck disable=SC2069
err()  { RELEASE_HERALD_CACHE="$CACHE" RELEASE_HERALD_STATE="$STATE" "$SHOW" "$@" 2>&1 >/dev/null; }

echo "── 데이터 선택 ──"

# 설치된 플러그인처럼 스크립트 옆에 data/ 를 둔다.
mkdir -p "$TMP/pkg/hooks" "$TMP/pkg/data"
cp "$SHOW" "$TMP/pkg/hooks/"; cp "$SRC" "$TMP/pkg/data/summaries.json"
chk "캐시가 없으면 플러그인의 사본을 사용" \
  "$(RELEASE_HERALD_CACHE=/nonexistent/x.json "$TMP/pkg/hooks/show.sh" 2>/dev/null | grep -c '^  v')" "$SHOWN"

mkdir -p "$TMP/lonely"; cp "$SHOW" "$TMP/lonely/"
RELEASE_HERALD_CACHE=/nonexistent/x.json "$TMP/lonely/show.sh" >/dev/null 2>&1
chk "둘 다 없으면 실패" "$?" "1"
chk "  기본 출력에는 경로 없음" \
  "$(RELEASE_HERALD_CACHE=/nonexistent/x.json "$TMP/lonely/show.sh" 2>&1 >/dev/null | grep -cE '캐시:|내려받기:')" "0"
chk "  진단 모드에서는 경로를 표시" \
  "$(RELEASE_HERALD_DEBUG=1 RELEASE_HERALD_CACHE=/nonexistent/x.json "$TMP/lonely/show.sh" 2>&1 >/dev/null | grep -cE '캐시:|내려받기:')" "2"
chk "  이유를 출력" \
  "$(RELEASE_HERALD_CACHE=/nonexistent/x.json "$TMP/lonely/show.sh" 2>&1 >/dev/null | grep -c '읽지 못했습니다')" "1"

echo "── 목록 ──"
chk "릴리스마다 한 줄 (최대 10)" "$(run | grep -c '^  v')" "$SHOWN"
printf '%s\n' "$LATEST" > "$STATE"
chk "통지 기록은 한 버전에만 표시" "$(run | grep -c '← 마지막으로 알린 버전')" "1"
chk "  기록된 버전에 표시" "$(run | grep '← 마지막으로 알린 버전' | grep -c "$LATEST")" "1"
: > "$STATE"
chk "기록이 없으면 표시 없음" "$(run | grep -c '← 마지막으로 알린 버전')" "0"

echo "── 목록의 상한 ──"
# 릴리스 수를 상한의 앞뒤로 바꾸어 검사한다.
lcut() { jq --argjson n "$1" '.releases = .releases[0:$n]' "$SRC" > "$TMP/cut$1.json"; }
lrun() { RELEASE_HERALD_CACHE="$TMP/cut$1.json" RELEASE_HERALD_STATE="$STATE" "$TMP/lonely/show.sh" 2>/dev/null; }
lonly() { RELEASE_HERALD_CACHE="$TMP/cut$1.json" RELEASE_HERALD_STATE="$STATE" "$TMP/lonely/show.sh" "${@:2}" 2>/dev/null; }
: > "$STATE"
lcut 9; lcut 10; lcut 11; lcut 15
chk "9개면 모두 표시, 안내 없음"       "$(lrun 9 | grep -c '^  v')|$(lrun 9 | grep -c '생략')" "9|0"
chk "10개면 모두 표시, 안내 없음" "$(lrun 10 | grep -c '^  v')|$(lrun 10 | grep -c '생략')" "10|0"
chk "  머리줄에 전체 개수"           "$(lrun 10 | head -1)" "릴리스 10개 · 최신순"
chk "11개면 최신 10개와 안내 한 줄" "$(lrun 11 | grep -c '^  v')|$(lrun 11 | grep -c '생략')" "10|1"
chk "  최신순으로 10개"      "$(lrun 11 | grep '^  v' | awk '{print $1}')" "$(jq -r '.releases[0:10][].version' "$TMP/cut11.json")"
chk "  머리줄에 전체와 표시한 개수" "$(lrun 11 | head -1)" "릴리스 11개 중 최신 10개 · 최신순"
chk "  생략한 개수를 표시"            "$(lrun 15 | grep '생략' | grep -c '이전 릴리스 5개')" "1"
HINT="$(lrun 15 | grep '생략')"
chk "  안내에 찾기와 버전 조회 명령이 있음" "$(grep -c '찾기: /release-herald:show --find 낱말 · 한 릴리스: /release-herald:show [0-9]' <<<"$HINT")" "1"
chk "  찾기 안내는 한 번만 표시"    "$(lrun 15 | grep -c -- '--find 낱말')|$(lrun 10 | grep -c -- '--find 낱말')" "1|1"
ONE="${HINT##*/release-herald:show }"
chk "  안내한 명령으로 생략된 최신 릴리스를 조회" "$(lonly 15 "$ONE" | grep -E '^v[0-9][0-9.]* · [0-9]' | awk '{print $1}')" "$(jq -r '.releases[10].version' "$SRC")"
# 마지막으로 알린 버전이 표시 구간과 생략 구간에 있는 경우.
jq -r '.releases[2].version' "$SRC" > "$STATE"
chk "알린 버전이 목록에 있으면 그 버전에 표시" "$(lrun 15 | grep -c '← 마지막으로 알린 버전')|$(lrun 15 | grep -c '은 생략된 구간')" "1|0"
jq -r '.releases[12].version' "$SRC" > "$STATE"
chk "알린 버전이 생략 구간이면 별도로 안내" "$(lrun 15 | grep -c '← 마지막으로 알린 버전')|$(lrun 15 | grep -c "$(cat "$STATE").*생략된 구간")" "0|1"
chk "  그 릴리스는 버전 조회로 출력" "$(lonly 15 "$(cat "$STATE")" | grep -c "^$(cat "$STATE") · ")" "1"
: > "$STATE"
# 끝자리가 목록의 다른 릴리스와 같으면(마이너 버전이 바뀐 뒤) 끝자리만으로는 다른 릴리스가 조회된다.
HIDV="$(jq -r '.releases[10].version' "$SRC")"
jq --arg v "v9.9.${HIDV##*.}" '.releases = .releases[0:15] | .releases[0].version = $v' "$SRC" > "$TMP/cutamb.json"
AONE="$(lrun amb | grep '생략' | sed 's/.*한 릴리스: \/release-herald:show //')"
chk "끝자리가 같으면 전체 버전으로 안내" "$AONE" "${HIDV#v}"
chk "  그 명령으로 생략된 릴리스를 조회" "$(lonly amb "$AONE" | grep -E '^v[0-9][0-9.]* · [0-9]' | awk '{print $1}')" "$HIDV"
jq '.releases = []' "$SRC" > "$TMP/cut0.json"
chk "릴리스가 0개여도 오류 없이 머리줄만 출력" "$(RELEASE_HERALD_CACHE="$TMP/cut0.json" "$TMP/lonely/show.sh" 2>&1 | grep -c 'error')|$(lrun 0 | head -1)" "0|릴리스 0개 · 최신순"
chk "--help 에 목록의 상한이 있음" "$("$SHOW" --help | grep -c '최신 10개')" "1"

# 조회가 통지 기록을 변경하면 그 릴리스가 세션 시작에 표시되지 않는다.
printf '%s\n' "$LATEST" > "$STATE"
run >/dev/null; run 260 >/dev/null; run 257..258 >/dev/null; run --find 훅 >/dev/null; run --area hooks >/dev/null
chk "조회는 통지 기록을 변경하지 않음" "$(cat "$STATE")" "$LATEST"

echo "── 캐시와 플러그인의 사본 ──"
PKG="$TMP/pkg/hooks/show.sh"
jq '.releases = .releases[0:3]' "$SRC" > "$TMP/short.json"
prun() { RELEASE_HERALD_CACHE="$1" RELEASE_HERALD_STATE="$STATE" "$PKG" "${@:2}" 2>/dev/null; }
chk "캐시에 없는 버전은 사본에서 조회" "$(prun "$TMP/short.json" "$W0" | grep -c "^$W0 · ")" "1"
LIST="$(prun "$TMP/short.json")"
chk "목록은 둘을 합친 뒤 10개로 제한" "$(grep -c '^  v' <<<"$LIST")" "$SHOWN"
chk "  머리줄에 합친 전체 개수" "$(head -1 <<<"$LIST" | grep -c "$COUNT")" "1"
chk "  내부 경로를 표시하지 않음"     "$(grep -cE "summaries.json|$TMP" <<<"$LIST")" "0"
jq --arg v "$W0" '(.releases[] | select(.version == $v) | .items[0].ko) = "캐시판"' "$SRC" > "$TMP/edited.json"
chk "같은 버전은 캐시를 사용"           "$(prun "$TMP/edited.json" --all "$W0" | grep -c '캐시판')" "1"
jq '.releases = [.releases[0] | .version = "v9.9.9" | .date = "2099-01-01"] + .releases' "$SRC" > "$TMP/newer.json"
jq '.releases = .releases[1:]' "$SRC" > "$TMP/pkg/data/summaries.json"
chk "합친 뒤에도 최신순"                  "$(prun "$TMP/newer.json" | grep '^  v' | head -1 | grep -c 'v9.9.9')" "1"
chk "  범위 조회도 그 순서를 사용"  "$(prun "$TMP/newer.json" 9.9.9.."$W0" | grep -cE '^v[0-9][0-9.]* · [0-9]')" "$(( $(jq --arg v "$W0" '[.releases[].version] | index($v)' "$SRC") + 2 ))"
cp "$SRC" "$TMP/pkg/data/summaries.json"
chk "캐시에 없는 릴리스도 찾기로 출력"    "$(prun "$TMP/short.json" --find 'Remote Control 세션 이름' | grep -c '^  v2.1.268 ')" "1"
echo '{bad' > "$TMP/bad.json"
chk "캐시가 손상되면 사본을 사용"     "$(prun "$TMP/bad.json" "$W0" | grep -c "^$W0 · ")" "1"
chk "사본이 없고 캐시가 손상되면 이유를 출력" \
  "$(RELEASE_HERALD_CACHE="$TMP/bad.json" "$TMP/lonely/show.sh" 2>&1 >/dev/null | grep -c '읽지 못했습니다')" "1"

echo "── 버전 지정 ──"
chk "숫자만"        "$(run 260   | grep -c '^v2.1.260 · ')" "1"
chk "v 접두어"      "$(run v2.1.260 | grep -c '^v2.1.260 · ')" "1"
chk "접두어 없는 전체" "$(run 2.1.260  | grep -c '^v2.1.260 · ')" "1"
chk "없는 버전은 실패" "$(code 99999)" "1"
chk "  찾지 못한 이유를 출력" \
  "$(RELEASE_HERALD_CACHE="$CACHE" "$SHOW" 99999 2>&1 >/dev/null | grep -c '없습니다')" "1"

echo "── 범위 ──"
chk "양끝을 포함"   "$(run 257..258 | grep -cE '^v[0-9][0-9.]* · [0-9]')" "2"
chk "역순도 같은 결과"  "$(run 258..257 | grep -cE '^v[0-9][0-9.]* · [0-9]')" "2"
chk "최신 우선 순서"    "$(run 257..258 | grep -E '^v[0-9][0-9.]* · [0-9]' | head -1 | grep -c 'v2.1.258')" "1"

echo "── 화면의 표시 기준을 적용하지 않음 ──"
chk "weight 1 항목이 없어도 변경을 출력" "$(run "$W0" | grep -c '^   · ')" "2"
chk "  주요 변경이 없음을 표시"              "$(run "$W0" | grep -c '주요 변경 없음')" "1"
chk "주요 변경과 그 밖의 변경을 구분"         "$(run 260 | grep -c '그 밖의 변경')" "1"
chk "그 밖의 변경도 빠짐없이"             "$(run 260 | grep -c '^   · ')" "$(jq --arg v "v2.1.260" '[.releases[]|select(.version==$v)|.items[]|select(.impact=="user")]|length' "$CACHE")"
chk "중요도 값을 표시하지 않음"       "$(run --all 260 | grep -c '\[w[0-9]')" "0"

echo "── 알림에서 제외된 변경 ──"
chk "internal 은 기본 출력에서 제외" "$(run "$INT" | grep -c '^  알림에서 제외된 변경')" "0"
chk "--all 을 지정하면 출력"              "$(run --all "$INT" | grep -c '^  알림에서 제외된 변경')" "1"

echo "── 찾기 ──"
RC="v2.1.268"   # "Remote Control 세션 이름"  으로 찾을 항목이 있는 릴리스
chk "낱말이 모두 있는 항목을 버전과 함께 출력" "$(run --find 'Remote Control 세션 이름' | grep -c "^  $RC ")" "1"
chk "  대소문자를 구분하지 않음"     "$(run --find 'remote control 세션 이름' | grep -c "^  $RC ")" "1"
chk "  낱말이 하나라도 없으면 제외" "$(code --find 'Remote Control 세션 이름 없는낱말쀍')" "1"
chk "  찾지 못한 이유를 출력"      "$(err --find 쀍 | grep -c '조건에 해당하는 변경이 없습니다')" "1"
VERS="$(run --find 훅 | awk '{print $1}' | uniq)"
chk "  최신순"                     "$VERS" "$(sort -t. -k3,3nr <<<"$VERS")"
chk "  범위를 지정하면 그 안에서만 검색"      "$(run --find 훅 270..275 | awk '{print $1}' | grep -cvE '^v2\.1\.27[0-5]$')" "0"
# 요약은 hook 으로 적으므로 한글로도 찾을 수 있어야 한다. mod 가 model 과 일치하면 결과가 지나치게 많아진다.
ALIAS="$TMP/alias.json"
jq '.releases[0].items = [("hook 수정쀍", "mod 수정쀍", "model 수정쀍", "subagents 수정쀍") | {kind: "fixed", impact: "user", weight: 1, ko: ., en: "x"}]' "$CACHE" > "$ALIAS"
alias_find() { CACHE="$ALIAS" run --find "$1 수정쀍" "$LATEST" | sed 's/.*\] //' | tr '\n' ' '; }
chk "  한글로 검색해도 영어 표기를 출력" "$(alias_find 훅)$(alias_find 서브에이전트)" "hook 수정쀍 subagents 수정쀍 "
chk "  공백이 있는 표기도 한 낱말로 처리"     "$(alias_find '하위  에이전트')" "subagents 수정쀍 "
chk "  조사를 붙인 용어와 에이전트로도 검색"     "$(alias_find 훅부터)$(alias_find 에이전트)" "hook 수정쀍 subagents 수정쀍 "
chk "  가운뎃점으로 연결한 낱말은 모두 포함"  "$(alias_find '훅·스킬')$(alias_find '훅·수정쀍')" "hook 수정쀍 "
chk "  용어 안에 백틱이 있어도 검색" "$(jq '.releases[0].items[0].ko = "`deny` 규칙 수정쀍"' "$ALIAS" > "$TMP/alias3.json"; ALIAS="$TMP/alias3.json" alias_find '거부 규칙')" "\`deny\` 규칙 수정쀍 "
chk "  표기의 일부인 일반 낱말은 용어로 처리하지 않음" "$(jq '.releases[0].items[0].ko = "transcript 수정쀍"' "$ALIAS" > "$TMP/alias2.json"; ALIAS="$TMP/alias2.json" alias_find 대화)" ""
chk "  모드로 mod 는 찾고 model 은 제외" "$(alias_find 모드)" "mod 수정쀍 "
GENERAL="$TMP/general.json"
jq '.releases[0].items = [("비정상 종료 수정쀍", "전체 화면 수정쀍", "푸시 수정쀍", "effort 수정쀍") | {kind: "fixed", impact: "user", weight: 1, ko: ., en: "x"}]' "$CACHE" > "$GENERAL"
general_find() { ALIAS="$GENERAL" alias_find "$1"; }
chk "  바꾸기 전의 일반 용어로도 검색" "$(general_find 크래시)$(general_find 전체화면)$(general_find push)$(general_find '노력 수준')" "비정상 종료 수정쀍 전체 화면 수정쀍 푸시 수정쀍 effort 수정쀍 "
# 용어표에 대문자가 있는 용어를 추가하여 검색한다. 요약은 소문자로 바꾸어 비교하므로 용어도 같은 기준이어야 한다.
jq '.terms += [{term: "Autosave", en: "autosave", ko: ["자동저장", "Auto저장"]}]' "$HERE/../data/terms.json" > "$TMP/pkg/data/terms.json"
jq '.releases[0].items = [{kind: "fixed", impact: "user", weight: 1, ko: "Autosave 수정쀍", en: "x"}]' "$CACHE" > "$TMP/upper.json"
upper_find() { RELEASE_HERALD_CACHE="$TMP/upper.json" RELEASE_HERALD_STATE="$STATE" "$TMP/pkg/hooks/show.sh" --find "$1" 2>/dev/null | grep -c 'Autosave 수정쀍'; }
chk "  대문자가 있는 용어도 이전 표기로 검색" "$(upper_find 자동저장)$(upper_find auto저장)" "11"
jq '.terms[-1].undecided = true' "$TMP/pkg/data/terms.json" > "$TMP/undecided.json"; cp "$TMP/undecided.json" "$TMP/pkg/data/terms.json"
chk "  미정 용어는 다른 표기로 검색하지 않음"       "$(upper_find 자동저장)$(upper_find autosave)" "01"
chk "  앞 낱말만으로도 검색"        "$(general_find 노력)" "effort 수정쀍 "
chk "  다른 뜻이 있는 낱말은 제외" "$(general_find 충돌)" ""
INTWORD="$(jq -r --arg v "$INT" '.releases[]|select(.version==$v)|.items[]|select(.impact=="internal")|.en' "$CACHE" | head -1)"
chk "  internal 은 기본 검색에서 제외" "$(code --find "$INTWORD" "$INT")" "1"
chk "  --all 을 지정하면 검색"            "$(run --all --find "$INTWORD" "$INT" | grep -c ' · 알림 제외\]')" "1"

echo "── 영역 ──"
HOOKS_N="$(jq '[.releases[] | select(.version | ltrimstr("v2.1.") | tonumber | . >= 270 and . <= 275) | .items[] | select(.impact=="user" and .area==["hooks"])] | length' "$CACHE")"
chk "그 영역의 항목만 출력"          "$(run --area hooks 270..275 | grep -c '\[hooks\]')" "$HOOKS_N"
chk "  다른 영역은 제외"    "$(run --area hooks 270..275 | grep -vc '\[hooks\]')" "0"
chk "찾기와 함께 지정하면 두 조건을 모두 적용"  "$(run --area remote-control --find '세션 이름' | grep -c "^  $RC ")" "1"
chk "  다른 영역이면 제외"      "$(code --area hooks --find 'Remote Control 세션 이름')" "1"
chk "없는 영역은 실패"               "$(code --area hook)" "2"
chk "  사용 가능한 영역을 표시"        "$(err --area hook | grep -c '사용 가능한 영역: .*hooks')" "1"
# 영역은 선택 필드이므로 영역이 없는 데이터에서도 찾기가 동작해야 한다.
jq 'del(.releases[].items[].area)' "$SRC" > "$TMP/noarea.json"
chk "영역이 없는 항목은 영역 없음으로 표시"   "$(RELEASE_HERALD_CACHE="$TMP/noarea.json" RELEASE_HERALD_STATE="$STATE" "$TMP/lonely/show.sh" --find 'Remote Control 세션 이름' 2>/dev/null | grep -c "^  $RC .*영역 없음")" "1"

echo "── 옵션 ──"
chk "--en 을 지정하면 원문을 추가" "$(run --en "$W0" | grep -c '^       [A-Z]')" "2"
chk "옵션 순서는 무관"      "$(run "$W0" --en | grep -c '^       [A-Z]')" "2"
chk "지원하지 않는 옵션은 실패"    "$(code --nope)" "2"
chk "대상 중복도 실패"      "$(code 260 261)" "2"
chk "--help 는 성공"        "$(code --help)" "0"
chk "--find 값이 없으면 실패"   "$(code --find)" "2"
chk "--find 값이 공백뿐이면 실패"    "$(code --find '   ')" "2"
chk "--area 뒤의 옵션을 영역으로 처리하지 않음" "$(code --area --all)" "2"
FLAG="$(jq -r '[.releases[].items[] | select(.impact=="user") | .en | scan("--[a-z][a-z-]+")][0]' "$CACHE")"
# 출력에는 ko 만 있고 검색은 ko 와 en 을 모두 대상으로 하므로, 출력에서 낱말을 찾지 않고 건수를 데이터와 비교한다.
WANT="$(jq --arg f "$FLAG" '[.releases[].items[] | select(.impact=="user" and ((.ko + " " + .en) | ascii_downcase | contains($f)))] | length' "$CACHE")"
chk "--find 는 옵션 이름도 낱말로 처리" "$(run --find "$FLAG" | grep -c '^  v')" "$WANT"

echo
printf '통과 %d · 실패 %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
