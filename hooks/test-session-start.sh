#!/usr/bin/env bash
# session-start.sh 회귀 테스트 — 실제 세션 없이 실행할 수 있는 모든 경로를 검사한다.
#
# 이 훅은 **실패하면 출력 없이 끝나므로** 정상적으로 출력이 없는 경우와 장애가 화면에서 구분되지 않는다. 그래서
# 출력뿐 아니라 통지 기록과 진단 문구도 함께 검사한다.
#
# 실제 세션이 필요한 동작(resume·compact 에서 표시하지 않는지, 생략된 항목을 질문하면 답하는지)은 검사하지 않는다.
#
#   사용법: ./hooks/test-session-start.sh
#   전제:   jq · data/summaries.json (fixture 원본)

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
HOOK="$HERE/session-start.sh"
SRC="$HERE/../data/summaries.json"

command -v jq >/dev/null 2>&1 || { echo "jq 가 필요합니다"; exit 2; }
[ -r "$SRC" ] || { echo "fixture 원본이 없습니다: $SRC"; exit 2; }

# 테스트가 네트워크를 사용하거나 사용자의 캐시를 변경하지 않도록 갱신을 끈다.
export RELEASE_HERALD_NO_UPDATE=1
# Claude Code 안에서 실행하면 그 세션의 `AI_AGENT` 가 전달되어 기대값이 달라지므로 제거한다.
unset AI_AGENT

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
STATE="$TMP/state"

# fixture 는 실제 데이터에서 만든다.
CACHE="$TMP/cache.json";  cp "$SRC" "$CACHE"
BROKEN="$TMP/broken.json"; printf '{"schema":1,"releases":[' > "$BROKEN"
SCHEMA2="$TMP/schema2.json"; jq '.schema = 2' "$CACHE" > "$SCHEMA2"
# weight 1 항목이 없는 세 경우. impact:user 항목은 v2.1.250 이 weight 3 하나, v2.1.276 이 weight 2 하나,
# v2.1.258 이 weight 2 둘이다.
W3="$TMP/w3.json"; jq '.releases = [.releases[] | select(.version=="v2.1.250" or .version=="v2.1.248")]' "$CACHE" > "$W3"
# 미통지 릴리스에 impact:user 항목이 없는 경우.
W0="$TMP/w0.json"; jq '.releases[0].items |= map(.impact = "internal")' "$W3" > "$W0"
W2A="$TMP/w2a.json"; jq '.releases = [.releases[] | select(.version=="v2.1.276" or .version=="v2.1.275")]' "$CACHE" > "$W2A"
W2B="$TMP/w2b.json"; jq '.releases = [.releases[] | select(.version=="v2.1.258" or .version=="v2.1.257")]' "$CACHE" > "$W2B"
# 미통지 릴리스가 둘(v2.1.276 · v2.1.258)이고 모두 weight 1 항목이 없는 경우. 최신 버전의 항목 하나만 표시하는지 검사한다.
# 실제 데이터에서는 두 버전이 연속하지 않으므로 선택하여 연결한다.
W2M="$TMP/w2m.json"; jq '.releases = [.releases[] | select(.version=="v2.1.276" or .version=="v2.1.258" or .version=="v2.1.257")]' "$CACHE" > "$W2M"
# 미통지 릴리스가 하나인 경우. 최신 릴리스를 사용하면 데이터가 갱신될 때마다 대상이 바뀌므로 버전을 고정한다.
W1="$TMP/w1.json"; jq '.releases = [.releases[] | select(.version=="v2.1.261" or .version=="v2.1.260")]' "$CACHE" > "$W1"

# 데이터가 갱신되어도 테스트가 실패하지 않도록 최신 버전은 데이터에서 읽는다.
LATEST="$(jq -r '.releases[0].version' "$SRC")"

PASS=0; FAIL=0
chk() { # chk <이름> <실제> <기대>
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  ✓ %s\n' "$1"
  else FAIL=$((FAIL+1)); printf '  ✗ %s — 기대=%s 실제=%s\n' "$1" "$3" "$2"; fi
}
run() { RELEASE_HERALD_CACHE="$1" RELEASE_HERALD_STATE="$STATE" "$HOOK" 2>/dev/null; }
# stderr 만 받고 stdout 은 버리는 순서이며 SC2069 가 지적하는 오류가 아니다.
# shellcheck disable=SC2069
run_err() { RELEASE_HERALD_CACHE="$1" RELEASE_HERALD_STATE="$STATE" "$HOOK" 2>&1 >/dev/null; }
len() { printf '%s' "$1" | wc -c | tr -d ' '; }

echo "── 출력이 없는 경로 (모두 정상 동작) ──"
rm -f "$STATE"
chk "캐시 없음 → 출력 없음"            "$(len "$(run /nonexistent.json)")" "0"
chk "캐시 없음 → 기록 만들지 않음"  "$([ -f "$STATE" ] && echo y || echo n)" "n"

rm -f "$STATE"
chk "기록 없음 → 출력 없음 (소급 통지하지 않음)" "$(len "$(run "$CACHE")")" "0"
chk "기록 없음 → 기준 버전만 기록"          "$(cat "$STATE")" "$LATEST"

echo v2.1.247 > "$STATE"
chk "손상된 JSON → 출력 없음"     "$(len "$(run "$BROKEN")")" "0"
chk "  기록을 변경하지 않음"  "$(cat "$STATE")" "v2.1.247"
chk "지원하지 않는 스키마 → 출력 없음"  "$(len "$(run "$SCHEMA2")")" "0"
chk "  기록을 변경하지 않음"  "$(cat "$STATE")" "v2.1.247"

echo "── 출력이 없는 이유 ──"
# 출력이 없는지만 확인하면 진단 문구가 잘못되어도 통과하므로 이유를 정확히 출력하는지 검사한다.
diag() { RELEASE_HERALD_CACHE="$1" RELEASE_HERALD_STATE="$STATE" RELEASE_HERALD_DEBUG=1 \
         "$HOOK" >/dev/null 2>"$TMP/diag"; tail -1 "$TMP/diag"; }
echo "$LATEST" > "$STATE"; D_NONE="$(diag "$CACHE")"
echo "$LATEST" > "$STATE"; D_SCHEMA="$(diag "$SCHEMA2")"
echo "$LATEST" > "$STATE"; D_BROKEN="$(diag "$BROKEN")"
# case 를 명령 치환에 직접 넣으면 패턴의 닫는 괄호가 치환의 끝으로 해석된다.
has() { case "$2" in *"$1"*) echo y ;; *) echo n ;; esac; }
chk "미통지분이 없음을 출력"   "$(has "미통지분 없음" "$D_NONE")" "y"
chk "계약 불일치를 출력"     "$(has "계약 버전" "$D_SCHEMA")" "y"
chk "JSON 해석 실패를 출력"       "$(has "읽지 못했" "$D_BROKEN")" "y"
chk "세 이유가 서로 다름"           "$([ "$D_NONE" != "$D_SCHEMA" ] && [ "$D_SCHEMA" != "$D_BROKEN" ] && [ "$D_NONE" != "$D_BROKEN" ] && echo y || echo n)" "y"

echo "── stderr 에도 출력 없음 ──"
rm -f "$STATE";           chk "기록 없음 경로 stderr 없음"  "$(len "$(run_err "$CACHE")")" "0"
echo v2.1.247 > "$STATE"; chk "캐시 없음 경로 stderr 없음"  "$(len "$(run_err /nonexistent.json)")" "0"
echo v2.1.247 > "$STATE"; chk "손상된 캐시 경로 stderr 없음"  "$(len "$(run_err "$BROKEN")")" "0"

echo "── 출력 경로 ──"
echo v2.1.247 > "$STATE"
OUT="$(run "$CACHE")"
chk "미통지분 있음 → 출력"      "$(printf '%s' "$OUT" | jq -e 'has("systemMessage")' >/dev/null && echo y || echo n)" "y"
chk "  화면 8줄 상한"           "$(printf '%s' "$OUT" | jq -r .systemMessage | grep -c '·')" "8"
chk "  생략한 항목 수를 표시"       "$(printf '%s' "$OUT" | jq -r .systemMessage | grep -c '주요 변경 .*건이 더 있습니다')" "1"
chk "  기록 갱신"               "$(cat "$STATE")" "$LATEST"
chk "같은 버전 재실행 → 출력 없음"    "$(len "$(run "$CACHE")")" "0"

echo v2.1.260 > "$STATE"
chk "릴리스 하나는 상한에 도달하지 않음"   "$(run "$W1" | jq -r .systemMessage | grep -c '·')" "4"

echo v2.0.0 > "$STATE"
chk "기록이 캐시 밖 → 최근 3개만" "$(run "$CACHE" | jq -r .systemMessage | grep -c '3개 버전')" "1"

echo v2.1.248 > "$STATE"
OUT="$(run "$W0")"
chk "impact:user 항목 0 → 화면 표시 없음"     "$(printf '%s' "$OUT" | jq 'has("systemMessage")')" "false"
chk "  컨텍스트는 전달"     "$(printf '%s' "$OUT" | jq '.hookSpecificOutput.additionalContext | length > 0')" "true"

echo "── weight 1 항목이 없는 경우 ──"
sysmsg() { run "$1" | jq -r '.systemMessage // ""'; }
echo v2.1.248 > "$STATE"
OUT="$(sysmsg "$W3")"
chk "weight 3 항목만 있음 → 안내 문구"      "$(printf '%s' "$OUT" | grep -c '주요 변경은 없습니다. 세부 내역은')" "1"
chk "  항목은 표시하지 않음"          "$(printf '%s' "$OUT" | grep -c '·')" "0"
echo v2.1.275 > "$STATE"
OUT="$(sysmsg "$W2A")"
chk "weight 2 하나 → 그 항목 표시"      "$(printf '%s' "$OUT" | grep -c '·')" "1"
chk "  주요 변경이 아님을 표시"               "$(printf '%s' "$OUT" | grep -c '눈여겨볼 만한 변경 하나를 소개합니다')" "1"
echo v2.1.257 > "$STATE"
OUT="$(sysmsg "$W2B")"
chk "weight 2 여럿 → 하나만 표시"       "$(printf '%s' "$OUT" | grep -c '·')" "1"
chk "  주요 변경이 아님을 표시(여럿)"         "$(printf '%s' "$OUT" | grep -c '눈여겨볼 만한 변경 하나를 소개합니다')" "1"
echo v2.1.257 > "$STATE"
OUT="$(sysmsg "$W2M")"
chk "미통지 버전이 여럿이어도 하나만 표시"      "$(printf '%s' "$OUT" | grep -c '·')" "1"
chk "  최신 버전의 항목을 선택"       "$(printf '%s' "$OUT" | grep -c 'ANTHROPIC_BASE_URL')" "1"
# 아래의 "화면과 컨텍스트" 는 weight 1 항목만 검사하므로 weight 2 항목은 여기서 검사한다.
echo v2.1.257 > "$STATE"
OUT="$(run "$W2M")"
SUP="$(jq -r '.releases[] | select(.version=="v2.1.276") | [.items[] | select(.impact=="user" and .weight==2)][0].ko' "$W2M")"
CTX="$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext')"
chk "  그 항목도 컨텍스트에 있음"     "$(has "$SUP" "$CTX")" "y"
# 함께 알리는 다른 릴리스에 weight 1 항목이 있는 경우.
echo v2.1.275 > "$STATE"
chk "다른 릴리스에 weight 1 이 있으면 안내 문구 없음" "$(sysmsg "$CACHE" | grep -c '주요 변경은 없습니다')" "0"

echo "── 실행 버전까지만 통지 ──"
# 실행 버전이 v2.1.258 이면 W2M 의 v2.1.276 은 아직 설치하지 않은 릴리스다.
A258=claude-code_2-1-258_harness
A276=claude-code_2-1-276_harness
head1() { sysmsg "$W2M" | head -1; }
BOTH="[release-herald] Claude Code v2.1.258 → v2.1.276 (2개 버전)"
echo v2.1.257 > "$STATE"
OUT="$(AI_AGENT=$A258 run "$W2M")"
chk "실행 버전보다 최신인 릴리스는 제외"   "$(printf '%s' "$OUT" | jq -r .systemMessage | head -1)" "[release-herald] Claude Code v2.1.258"
chk "  컨텍스트에도 싣지 않음"         "$(has "v2.1.276" "$(printf '%s' "$OUT" | jq -r .hookSpecificOutput.additionalContext)")" "n"
chk "  기록은 실행 버전까지"           "$(cat "$STATE")" "v2.1.258"
chk "설치한 뒤의 세션에서 표시"            "$(AI_AGENT=$A276 head1)" "[release-herald] Claude Code v2.1.276"
chk "  기록도 갱신"             "$(cat "$STATE")" "v2.1.276"
# 다른 세션이 더 최신인 버전으로 먼저 실행된 경우.
echo v2.1.276 > "$STATE"
chk "기록이 실행 버전보다 최신이면 출력 없음"        "$(len "$(AI_AGENT=$A258 run "$W2M")")" "0"
chk "  기록을 되돌리지 않음"           "$(cat "$STATE")" "v2.1.276"
# 실행 버전을 캐시에서 찾지 못하면 캐시의 최신 릴리스까지 알린다.
echo v2.1.257 > "$STATE"
chk "실행 버전이 캐시에 없으면 최신까지 표시" "$(AI_AGENT=claude-code_9-9-999_harness head1)" "$BOTH"
echo v2.1.257 > "$STATE"
chk "형식이 다른 값도 최신까지 표시"        "$(AI_AGENT=unknown head1)" "$BOTH"
rm -f "$STATE"
AI_AGENT=$A258 run "$W2M" >/dev/null
chk "최초 설치의 기준 버전은 실행 버전"     "$(cat "$STATE")" "v2.1.258"
echo v2.0.0 > "$STATE"
chk "기록이 캐시 밖이면 실행 버전부터 표시" "$(AI_AGENT=$A258 head1)" "[release-herald] Claude Code v2.1.257 → v2.1.258 (2개 버전) 주요 변경"

echo "── 화면과 컨텍스트 ──"
echo v2.1.247 > "$STATE"
OUT="$(run "$CACHE")"
CTX="$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext')"
MISS=0
# grep -q 는 처음 일치하면 바로 끝나 앞의 printf 에 SIGPIPE 가 발생하므로 case 를 사용한다.
while IFS= read -r line; do
  case "$CTX" in *"$line"*) ;; *) MISS=$((MISS+1)) ;; esac
done < <(printf '%s' "$OUT" | jq -r .systemMessage | grep '·' | sed 's/^  · //')
chk "additionalContext ⊇ systemMessage" "$MISS" "0"

echo "── 단조 증가 가드 ──"
# 다른 세션이 "기록 읽기 → 쓰기" 사이에 기록을 바꾼 상황을 만든다. 미리 바꾸면 그 값이 LAST 로 읽혀 가드가 실행되지
# 않고, 시간 간격으로 맞추면 훅의 실행 속도에 따라 결과가 달라진다. 그래서 jq 를 감싸 호출이 끝날 때마다 기록을 바꾼다.
# 첫 호출(판정) 직후의 쓰기가 경합이고 이후의 쓰기는 같은 값이라 영향이 없다.
OLDCACHE="$TMP/old.json"
jq '.releases = [.releases[] | select(.version < "v2.1.258")]' "$CACHE" > "$OLDCACHE"
mkdir "$TMP/racebin"
cat > "$TMP/racebin/jq" <<'SHIM'
#!/bin/bash
"$RACE_JQ" "$@"; rc=$?
echo "$RACE_WRITE" > "$RELEASE_HERALD_STATE"
exit $rc
SHIM
chmod +x "$TMP/racebin/jq"
# race <캐시> <시작 기록> <다른 세션의 기록> — 훅이 갱신을 취소하고 다른 세션의 기록이 남으면 y.
# AI_AGENT 는 호출 앞에 지정한다.
race() {
  local err
  echo "$2" > "$STATE"
  err="$(RACE_JQ="$(command -v jq)" RACE_WRITE="$3" PATH="$TMP/racebin:$PATH" RELEASE_HERALD_DEBUG=1 run_err "$1")"
  [ "$(has "갱신 취소" "$err")" = y ] && [ "$(cat "$STATE")" = "$3" ] && echo y || echo n
}
# 다른 세션이 더 최신인 캐시로 먼저 기록한 경우.
chk "경합에서 기록이 이전 버전으로 돌아가지 않음" "$(race "$OLDCACHE" v2.1.252 v2.1.261)" "y"
# 같은 캐시를 사용하지만 다른 세션의 실행 버전이 더 최신인 경우.
chk "  실행 버전이 더 최신인 세션의 기록도 유지" "$(AI_AGENT=$A258 race "$W2M" v2.1.257 v2.1.276)" "y"
# **가드는 경합을 완전히 방지하지 않는다.** 읽기와 쓰기 사이(실측 약 30ms)에 다른 세션이 쓰면 그 값을 덮어쓴다.
# 이미 알린 릴리스를 한 번 더 표시하는 데 그치므로 허용한다.


echo "── 조정 변수 ──"
echo v2.1.247 > "$STATE"
chk "화면 줄 수 상한이 반영됨" \
  "$(RELEASE_HERALD_MAX_LINES=3 run "$CACHE" | jq -r .systemMessage | grep -c '·')" "3"
echo v2.1.247 > "$STATE"
chk "  상한을 바꿔도 생략을 표시"  \
  "$(RELEASE_HERALD_MAX_LINES=3 run "$CACHE" | jq -r .systemMessage | grep -c '주요 변경 .*건이 더 있습니다')" "1"
echo v2.0.0 > "$STATE"
chk "캐시 밖 기록의 표시 릴리스 수가 반영됨" \
  "$(RELEASE_HERALD_FRESH_LIMIT=1 run "$CACHE" | jq -r .systemMessage | grep -c '개 버전')" "0"

echo "── 갱신 대기 ──"
# 3초 걸리는 갱신기를 사용하여 훅이 끝날 때까지 기다리는지 검사한다. 대기 시간의 상한은 훅 등록의 `timeout` 이
# 적용하므로 여기서 검사하지 않는다.
SLOW="$TMP/slow-updater.sh"
printf '#!/bin/sh\nsleep 3\n' > "$SLOW"; chmod +x "$SLOW"
echo v2.1.260 > "$STATE"
T0=$(date +%s)
# 훅은 RELEASE_HERALD_NO_UPDATE 가 빈 문자열이면 갱신을 실행한다.
RELEASE_HERALD_CACHE="$CACHE" RELEASE_HERALD_STATE="$STATE" \
  RELEASE_HERALD_NO_UPDATE='' RELEASE_HERALD_UPDATER="$SLOW" "$HOOK" >/dev/null 2>&1
T1=$(date +%s)
chk "갱신기가 끝날 때까지 대기"       "$([ $((T1 - T0)) -ge 2 ] && echo y || echo n)" "y"
chk "  끝난 뒤에 판정"    "$(pgrep -f "$SLOW" >/dev/null && echo y || echo n)" "n"

echo v2.1.260 > "$STATE"
T0=$(date +%s)
RELEASE_HERALD_CACHE="$CACHE" RELEASE_HERALD_STATE="$STATE" \
  RELEASE_HERALD_NO_UPDATE=1 RELEASE_HERALD_UPDATER="$SLOW" "$HOOK" >/dev/null 2>&1
T1=$(date +%s)
chk "NO_UPDATE 를 지정하면 갱신하지 않음" "$([ $((T1 - T0)) -lt 2 ] && echo y || echo n)" "y"
pkill -f "$SLOW" 2>/dev/null

echo
echo "통과 $PASS · 실패 $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
