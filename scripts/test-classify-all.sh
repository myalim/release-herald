#!/usr/bin/env bash
# classify-all.sh 회귀 테스트 — 판정 루프가 실패를 어떻게 다루나.
#
# **이 네 경로가 이 테스트의 존재 이유다** — 루프가 워크플로 `run:` 안에 있을 때는
# 17분짜리 CI 실행 말고는 밟아볼 방법이 없었고, 그중 "0 으로 끝났는데 출력이 없다" 는
# 실제로 일어나야만 관측됐다. 판정기를 가짜로 바꾸면 넷 다 즉시 재현된다.
#
#   사용법: ./scripts/test-classify-all.sh
#   전제:   없음 (판정기를 부르지 않으므로 네트워크·사용량 0)

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
RUN="$HERE/classify-all.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
chk() { # chk <이름> <실제> <기대>
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  ✓ %s\n' "$1"
  else FAIL=$((FAIL+1)); printf '  ✗ %s — 기대=%s 실제=%s\n' "$1" "$3" "$2"; fi
}

# 대기 디렉터리를 새로 짓는다. 내용은 루프가 안 보므로 버전 이름만 맞으면 된다.
seed() { # seed <버전...>
  PEND="$TMP/pending"; JUDGED="$TMP/judged"
  rm -rf "$PEND"; mkdir -p "$PEND"
  for v in "$@"; do echo '{"releases":[]}' > "$PEND/$v.json"; done
}

# 가짜 판정기 — 이름에 따라 성공·침묵·실패를 갈라 낸다. 실제 CLI 자리에 그대로 꽂힌다.
FAKE="$TMP/fake.sh"
cat > "$FAKE" <<'EOF'
#!/bin/sh
# $1 입력 · $2 출력
case "$(basename "$1" .json)" in
  *-silent) exit 0 ;;                 # 0 으로 끝나는데 아무것도 안 쓴다
  *-fail)   exit 1 ;;                 # 판정 자체가 실패
  *)        echo '{"version":"x"}' > "$2" ;;
esac
EOF
chmod +x "$FAKE"

# CMD 로 판정기를 바꾼다 — 빈 값이면 CLASSIFY_CMD 없이 judge_call(가짜 claude) 경로를 밟는다.
run() { CLASSIFY_CMD="${CMD-$FAKE}" "$RUN" "$PEND" "$JUDGED" >"$TMP/out" 2>&1; echo $?; }

echo "── 전부 성공 ──"
seed v2.1.301 v2.1.302
chk "종료코드 0"           "$(run)" "0"
chk "판정 파일이 둘"       "$(find "$JUDGED" -name '*.json' | wc -l | tr -d ' ')" "2"
chk "판정한 개수를 알린다" "$(grep -c '판정 호출 2 ' "$TMP/out")" "1"

echo "── 0 으로 끝났는데 출력이 없다 ──"
seed v2.1.303-silent
chk "종료코드 1"       "$(run)" "1"
chk "침묵을 짚는다"    "$(grep -c '출력 파일이 없다' "$TMP/out")" "1"

echo "── 판정기가 실패로 끝난다 ──"
seed v2.1.304-fail
chk "종료코드 1"       "$(run)" "1"
chk "실패를 짚는다"    "$(grep -c '판정이 실패로 끝났다' "$TMP/out")" "1"

echo "── 일부만 실패 ──"
# **루프가 멈추면 안 되는 자리다** — 한 건이 어긋났다고 뒤 릴리스를 통째로 버리면 정체가 생긴다.
seed v2.1.305 v2.1.306-fail v2.1.307
chk "종료코드 1"                 "$(run)" "1"
chk "성공분은 그대로 남는다"     "$(find "$JUDGED" -name '*.json' | wc -l | tr -d ' ')" "2"
chk "실패한 버전만 보고한다"     "$(grep -c '판정 실패: v2.1.306-fail$' "$TMP/out")" "1"

echo "── 앞선 실행분 ──"
# 지난 실행의 판정이 남아 있으면 이번 실패가 그것에 가려진다.
seed v2.1.308-fail
mkdir -p "$JUDGED"; echo stale > "$JUDGED/v2.1.299.json"
run >/dev/null
chk "묵은 판정 파일을 지운다" "$([ -e "$JUDGED/v2.1.299.json" ] && echo y || echo n)" "n"

echo "── 대기가 0 ──"
# 이 경로가 로컬에서 안 돌면 "판정할 게 없는 날에는 고쳐도 못 돌려본다" 가 그대로 남는다.
seed
chk "종료코드 0"        "$(run)" "0"
chk "0건이라고 알린다"  "$(grep -c '판정 호출 0 ' "$TMP/out")" "1"

echo "── 판정 로그 (JUDGE_LOG_DIR) ──"
BIN="$TMP/bin"; mkdir -p "$BIN"
cat > "$BIN/claude" <<'EOF'
#!/bin/sh
case "$*" in
  *-maxturns.json*) echo '{"type":"result","subtype":"error_max_turns","num_turns":11,"duration_ms":1061042,"usage":{"output_tokens":94675}}'; exit 1 ;;
  *-noresult.json*) echo '{"type":"assistant"}'; exit 0 ;;
  *) echo 'Update available: plain text line'
     echo '{"type":"result","subtype":"success","num_turns":3,"duration_ms":42000,"usage":{"output_tokens":5000},"result":"출력 파일에 썼습니다"}'
     out=$(printf '%s' "$*" | sed 's/.*출력은 \([^ ]*\) 이다.*/\1/'); echo '{}' > "$out" ;;
esac
EOF
chmod +x "$BIN/claude"
seed v2.1.311 v2.1.312-maxturns v2.1.313-noresult
LOGS="$TMP/logs"
chk "종료코드 1"                  "$(CMD='' PATH="$BIN:$PATH" JUDGE_LOG_DIR="$LOGS" run)" "1"
chk "JSON 아닌 줄을 건너뛰고 요약"  "$(grep -c '판정기: success · 턴 3 · 출력 토큰 5000 · 42초' "$TMP/out")" "1"
chk "판정기의 마지막 말"           "$(grep -c '└ 출력 파일에 썼습니다' "$TMP/out")" "1"
chk "턴 상한 요약 한 줄"          "$(grep -c '판정기: error_max_turns · 턴 11 · 출력 토큰 94675 · 1061초' "$TMP/out")" "1"
chk "턴 상한의 종료 코드가 살아남음" "$(grep -c 'v2.1.312-maxturns — 판정이 실패로 끝났다' "$TMP/out")" "1"
chk "결과 이벤트가 없으면 짚음"   "$(grep -c '판정기: 결과 이벤트를 읽지 못했다' "$TMP/out")" "1"
chk "호출마다 로그 파일"          "$(find "$LOGS" -name 'classify-v2.1.31[123]*.jsonl' | wc -l | tr -d ' ')" "3"

echo "── 무인 실행 안내 ──"
# 프롬프트를 그대로 출력하는 가짜 claude — 안내가 빠지면 CI 의 판정 세션이 승인을 기다리다 조용히 끝난다.
cat > "$BIN/claude" <<'EOF'
#!/bin/sh
printf '%s\n' "$*"
EOF
noted() { # noted <GITHUB_ACTIONS 값>
  seed v2.1.314
  CMD='' PATH="$BIN:$PATH" GITHUB_ACTIONS="$1" CI_NOTE='' run >/dev/null
  grep -c '이 실행은 무인 CI 다' "$TMP/out"
}
chk "Actions 에서는 붙음"     "$(noted true)" "1"
chk "로컬에서는 붙지 않음"    "$(noted '')" "0"

echo "── API 크레딧 우선 · 구독 전환 ──"
# 가짜 claude 는 구독 토큰이 있으면 구독, 없으면 크레딧 호출로 본다. 오류 줄은 실제 CLI(2.1.357)를 가짜 API 서버에
# 붙여 받은 출력이다.
cat > "$BIN/claude" <<'EOF'
#!/bin/sh
out=$(printf '%s' "$*" | sed 's/.*출력은 \([^ ]*\) 이다.*/\1/')
fail() { # fail <error 값> <메시지>
  echo "{\"type\":\"assistant\",\"error\":\"$1\"}"
  echo "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":true,\"num_turns\":1,\"usage\":{\"output_tokens\":0},\"result\":\"$2\"}"
  exit 1
}
if [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ]; then
  echo "subscription rule=${ANTHROPIC_FEDERATION_RULE_ID:-none}" >> "$CALLS"
  [ -e "$out" ] && echo "leftover" >> "$CALLS"
else
  echo "credit $(cat "$ANTHROPIC_IDENTITY_TOKEN_FILE")" >> "$CALLS"
  case "$CREDIT" in
    empty)    echo '{"par' > "$out"; fail billing_error 'Credit balance is too low' ;;
    rejected) fail unknown 'API Error: Token exchange failed with status 401: Authentication failed' ;;
    badtoken) fail authentication_failed 'Invalid bearer token' ;;
    cap)      fail unknown 'API Error: 400 You have reached your specified API usage limits.' ;;
    wscap)    fail unknown 'API Error: 400 You have reached your specified workspace API usage limits.' ;;
    orgcap)   fail rate_limit 'API Error: Request rejected (429) · You have reached your API usage limits: monthly spend cap.' ;;
    rate)     fail rate_limit 'API Error: Request rejected (429) · This request would exceed your rate limit.' ;;
    overload) fail overloaded 'API Error: 529 Overloaded' ;;
    turns)    echo '{"type":"result","subtype":"error_max_turns","is_error":true,"num_turns":11,"usage":{"output_tokens":1}}'; exit 1 ;;
  esac
fi
echo '{"type":"result","subtype":"success","num_turns":3,"usage":{"output_tokens":5}}'
echo '{}' > "$out"
EOF
# 신분증은 받을 때마다 다른 값이다 — 같은 것을 두 번 내면 실제로는 거부된다.
cat > "$BIN/curl" <<'EOF'
#!/bin/sh
[ "$CREDIT" = notoken ] && exit 22
echo x >> "$CALLS.jwt"
echo "{\"value\":\"jwt$(wc -l < "$CALLS.jwt" | tr -d ' ')\"}"
EOF
chmod +x "$BIN/curl"
CALLS="$TMP/calls"
credit() { # credit <크레딧 상태> — 릴리스 둘을 판정하고 종료 코드를 낸다
  seed v2.1.315 v2.1.316
  rm -rf "$CALLS" "$CALLS.jwt" "$TMP/clogs"; : > "$CALLS"
  CMD='' PATH="$BIN:$PATH" CREDIT="$1" CALLS="$CALLS" JUDGE_LOG_DIR="${CLOG-$TMP/clogs}" \
    ANTHROPIC_FEDERATION_RULE_ID=fdrl_x ANTHROPIC_ORGANIZATION_ID=org CLAUDE_CODE_OAUTH_TOKEN=sub \
    ACTIONS_ID_TOKEN_REQUEST_URL='http://x?a=1' ACTIONS_ID_TOKEN_REQUEST_TOKEN=t run
}
calls() { tr '\n' ',' < "$CALLS"; }
chk "크레딧으로 성공"                    "$(credit ok)" "0"
chk "호출마다 신분증을 새로 받는다"      "$(calls)" "credit jwt1,credit jwt2,"
chk "전환 경고가 없다"                   "$(grep -c '구독으로 전환' "$TMP/out")" "0"
for c in empty rejected badtoken cap wscap orgcap; do
  chk "$c — 구독으로 성공"               "$(credit "$c")" "0"
  chk "$c — 한 번만 시도하고 남은 판정은 구독" "$(calls)" "credit jwt1,subscription rule=none,subscription rule=none,"
  chk "$c — 전환을 한 번 경고"           "$(grep -c '::warning::API 크레딧을 쓸 수 없어 구독으로 전환한다 — .' "$TMP/out")" "1"
done
chk "전환 이유가 로그 파일로 남는다"     "$(find "$TMP/clogs" -name '*.credit.jsonl' | wc -l | tr -d ' ')" "1"
chk "신분증을 못 받아도 구독으로 성공"   "$(credit notoken)" "0"
chk "신분증을 못 받으면 크레딧 호출 없음" "$(calls)" "subscription rule=none,subscription rule=none,"
for c in overload rate turns; do
  chk "$c — 다른 실패는 그대로 실패"     "$(credit "$c")" "1"
  chk "$c — 구독으로 다시 부르지 않는다" "$(calls)" "credit jwt1,credit jwt2,"
done
chk "로그 자리가 없어도 전환한다"        "$(CLOG='' credit empty)" "0"

echo "── 조각 — 판정을 릴리스 하나로 잇는다 ──"
# 조각 이름(`{버전}@{번호}`)은 build.py `_chunks` 가 낸다.
JOIN="$TMP/join.sh"
cat > "$JOIN" <<'EOF'
#!/bin/sh
[ "$(basename "$1" .json)" = "${FAIL_PART:-}" ] && exit 1
# 새 용어는 참고 자료이므로 형식이 잘못되어도(002) 조각 판정의 결합을 막지 않아야 한다.
jq --arg f "$(basename "$1" .json)" '{version, items: (.items | map({n, impact: "user", weight: 3, ko: "수정"}))}
  + (if $f | endswith("@002") then {new_terms: "x"} else {new_terms: [{en: $f, ko: "가"}]} end)' "$1" > "$2"
[ "$(basename "$1" .json)" = "${WRONG_PART:-}" ] && { jq '.version = "v0.0.0"' "$2" > "$2.tmp" && mv "$2.tmp" "$2"; }
exit 0
EOF
chmod +x "$JOIN"
seed_chunks() { # 90항목 릴리스를 조각 셋(40·40·10)으로, 5항목 릴리스는 통짜로 둔다
  seed
  python3 - "$PEND" <<'PY'
import json, sys
d = sys.argv[1]
def rel(v, lo, hi):
    return {"version": v, "date": "2026-11-16", "url": "u",
            "items": [{"n": i + 1, "kind": "fixed", "en": f"item {i}"} for i in range(lo, hi)]}
for n, (lo, hi) in enumerate([(0, 40), (40, 80), (80, 90)], 1):
    json.dump(rel("v9.0.90", lo, hi), open(f"{d}/v9.0.90@{n:03d}.json", "w"))
json.dump(rel("v9.0.5", 0, 5), open(f"{d}/v9.0.5.json", "w"))
PY
}
top() { find "$JUDGED" -maxdepth 1 -name '*.json' | wc -l | tr -d ' '; }

seed_chunks
chk "종료코드 0"                      "$(CMD="$JOIN" run)" "0"
chk "판정 파일은 릴리스마다 하나"     "$(top)" "2"
chk "이은 항목 수가 원래대로"         "$(jq '.items | length' "$JUDGED/v9.0.90.json")" "90"
chk "이은 순서가 원래대로"            "$(jq -c '[.items[].n] == [range(1; 91)]' "$JUDGED/v9.0.90.json")" "true"
chk "조각마다 낸 새 용어를 모음"      "$(jq -c '[.new_terms[].en]' "$JUDGED/v9.0.90.json")" '["v9.0.90@001","v9.0.90@003"]'
chk "이은 판정에 버전이 남음"         "$(jq -r .version "$JUDGED/v9.0.90.json")" "v9.0.90"

seed_chunks
chk "조각 하나가 실패하면 종료코드 1" "$(CMD="$JOIN" FAIL_PART='v9.0.90@002' run)" "1"
chk "그 릴리스는 판정 파일이 없음"    "$([ -e "$JUDGED/v9.0.90.json" ] && echo y || echo n)" "n"
chk "다른 릴리스는 그대로"            "$(top)" "1"
chk "실패한 조각을 이름으로 짚음"     "$(grep -c '판정 실패: v9.0.90@002$' "$TMP/out")" "1"
chk "잇지 않았다고 알린다"            "$(grep -c 'v9.0.90 — 실패한 조각이 있어 잇지 않는다' "$TMP/out")" "1"

seed_chunks
chk "조각의 버전이 다르면 종료코드 1" "$(CMD="$JOIN" WRONG_PART='v9.0.90@002' run)" "1"
chk "다른 버전이 섞인 릴리스는 잇지 않음" "$([ -e "$JUDGED/v9.0.90.json" ] && echo y || echo n)" "n"

# 뒤 릴리스를 판정하던 중 단계 시간 제한으로 루프가 끊겨도, 앞서 조각을 다 마친 릴리스는 이어져 있어야 한다.
seed_chunks
echo '{}' > "$PEND/v9.1.0.json"
KILL="$TMP/kill.sh"
cat > "$KILL" <<'EOF'
#!/bin/sh
case "$1" in *v9.1.0*) kill -TERM "$PPID"; sleep 1 ;; *) exec "$JOIN" "$@" ;; esac
EOF
chmod +x "$KILL"
( CMD="$KILL" JOIN="$JOIN" run ) >/dev/null 2>&1
chk "끊기기 전에 마친 릴리스는 이어져 있음" "$(jq '.items | length' "$JUDGED/v9.0.90.json" 2>/dev/null)" "90"

echo "── 대기 디렉터리가 없다 ──"
PEND="$TMP/없는디렉터리"; JUDGED="$TMP/judged2"
chk "종료코드 2" "$(run)" "2"

echo
echo "통과 $PASS · 실패 $FAIL"
[ "$FAIL" -eq 0 ]
