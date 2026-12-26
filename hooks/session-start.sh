#!/usr/bin/env bash
# SessionStart 훅 — Claude Code 의 새 릴리스를 세션 시작 화면에 한국어로 표시한다.
#
# 사용자에게는 화면(`systemMessage`)을, Claude 에게는 컨텍스트(`additionalContext`)를 출력한다.
# **컨텍스트는 화면의 내용을 모두 포함해야 한다.** 그래야 화면에서 생략된 항목을 질문해도 Claude 가 답할 수 있다.
#
# **모든 실패는 출력 없이 종료한다.** SessionStart 훅은 세션 시작을 중단할 수 없고, 신뢰할 수 없는 데이터를
# 표시하는 것보다 표시하지 않는 편이 낫다. 정상적으로 출력이 없는 경우와 장애를 구분할 수 있도록
# 진단 출력(RELEASE_HERALD_DEBUG)을 제공한다.
#
# 등록은 플러그인의 hooks/hooks.json 이 한다. matcher 는 startup|clear 이고 timeout 은 3초다.
# resume·compact 에서도 실행하면 같은 릴리스를 하루에 여러 번 표시하게 된다.

# 캐시와 통지 기록은 성격이 다르므로 경로를 나눈다. 캐시는 삭제되어도 다음 갱신에서 복구되지만, 통지 기록이
# 삭제되면 어디까지 알렸는지 알 수 없다. 플러그인을 업데이트하면 설치 경로가 바뀌므로 둘 다 설치 경로 밖에 둔다.
CACHE="${RELEASE_HERALD_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/release-herald/summaries.json}"
STATE="${RELEASE_HERALD_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/release-herald/notified}"

# 통지 기록이 캐시의 보관 범위보다 오래되었을 때 표시할 릴리스 수. 캐시 전체를 표시하지 않고 최근 릴리스로 제한한다.
FRESH_LIMIT="${RELEASE_HERALD_FRESH_LIMIT:-3}"

# 화면 줄 수 상한. weight 1 항목은 릴리스당 평균 8개이고 여러 버전을 함께 알리면 합산된다(2026-12-26 실측 —
# 95개 릴리스 가운데 58개가 8개 이하, 연속한 8개 릴리스의 합은 최대 187개). 생략한 항목은 컨텍스트에 남는다.
MAX_LINES="${RELEASE_HERALD_MAX_LINES:-8}"

# 진단 출력. stdout 은 훅 프로토콜이 사용하므로 stderr 에 쓴다.
dbg() { [ -n "$RELEASE_HERALD_DEBUG" ] && printf '[release-herald] %s\n' "$*" >&2; return 0; }

command -v jq >/dev/null 2>&1 || { dbg "jq 없음 — 출력 없이 종료"; exit 0; }

# ── 캐시 갱신 대기 ────────────────────────────────────────────────
# **갱신이 끝날 때까지 기다린다.** 기다리지 않으면 갱신 전의 캐시로 판정하므로 새 릴리스를 한 세션 늦게 표시한다.
#
# 캐시가 쿨다운 안에 있으면 갱신기가 네트워크를 사용하지 않고 바로 끝난다. 쿨다운은 갱신에 성공했을 때만
# 시작되므로 실패하면 다음 세션도 기다린다. 원본이 그대로면 조건부 요청(304)으로 본문을 받지 않는다.
#
# **대기 시간의 상한은 훅 등록의 `timeout` 이다**(hooks/hooks.json). 초과하면 Claude Code 가 훅을 취소하고 출력을
# 폐기한다. 갱신기는 curl 에 더 짧은 시간 제한을 두어, 취소되기 전에 스스로 끝나고 락과 임시 파일을 정리한다.
UPDATER="${RELEASE_HERALD_UPDATER:-${0%/*}/update-cache.sh}"
if [ -z "${RELEASE_HERALD_NO_UPDATE:-}" ] && [ -x "$UPDATER" ]; then
  # 갱신기는 실패해도 항상 0 으로 끝나므로 오프라인 · 락 점유 · 계약 불일치는 진단 문구로만 구분된다.
  # 그래서 진단 중에는 갱신기의 stderr 를 그대로 출력한다.
  if [ -n "${RELEASE_HERALD_DEBUG:-}" ]; then
    "$UPDATER" >/dev/null
    dbg "갱신기 실행: $UPDATER"
  else
    "$UPDATER" >/dev/null 2>&1
  fi
fi

[ -r "$CACHE" ] || { dbg "캐시 없음/읽기 불가: $CACHE"; exit 0; }

# 기록은 한 줄로 된 버전 문자열이다.
# **외부 명령 대신 bash 내장 명령으로 읽는다.** 이 훅의 비용은 대부분 프로세스 생성에서 발생하고(실측: 훅 전체 76ms
# 가운데 jq 의 파싱과 조립은 15~19ms) 세션 시작의 처리 시간 예산은 100ms 다.
LAST=""
# 존재 여부를 먼저 확인한다. 입력 리다이렉션의 실패는 셸이 직접 출력하는 오류이므로 뒤에 붙인 2>/dev/null 로는
# 숨길 수 없고, 기록이 없는 최초 설치에서 그 메시지가 출력된다.
[ -r "$STATE" ] && read -r LAST < "$STATE"
LAST="${LAST//[[:space:]]/}"

# 실행 중인 버전. 아직 설치하지 않은 릴리스를 알리면 통지 기록만 갱신되므로 이 버전까지만 알린다.
# **`AI_AGENT` 에서 읽는다.** Claude Code 가 자신의 버전으로 `claude-code_2-1-288_harness` 형태의 값을 넣는다.
# `versions/` 디렉터리는 설치된 버전이므로 사용하지 않는다(세션 시작과 동시에 새 바이너리가 설치될 수 있다).
# 문서화된 변수가 아니므로 형태가 다르면 빈 값으로 둔다.
RUNNING=""
case "${AI_AGENT:-}" in
  claude-code_*_*) RUNNING="${AI_AGENT#claude-code_}"; RUNNING="v${RUNNING%%_*}"; RUNNING="${RUNNING//-/.}" ;;
esac
dbg "캐시=$CACHE 기록=${LAST:-<없음>} 실행=${RUNNING:-<확인 불가>}"

# 판정과 출력 조립을 jq 한 번으로 처리한다. 원격에서 받은 문자열은 이 안에서만 다루고 셸이 평가하지 않는다.
#
# 출력은 세 줄이다. 1줄은 상태, 2줄은 새로 기록할 버전, 3줄은 훅 출력 JSON 이다(2·3줄은 없으면 빈 줄).
# 상태 줄은 출력이 없는 이유가 정상(미통지분 없음)인지 장애(계약 불일치)인지 구분하는 데 사용한다.
RESULT=$(jq -r --arg last "$LAST" --arg running "$RUNNING" --argjson fresh "$FRESH_LIMIT" --argjson max "$MAX_LINES" '
  # 지원하지 않는 계약 버전이면 오류를 내지 않고 출력 없이 종료한다.
  if (.schema != 1) then "SCHEMA", "", "" else

  .releases as $r
  # 마지막 통지 버전과 **문자열이 같은** 원소의 인덱스를 찾아 그 앞을 선택한다(위 끝은 아래 $top).
  # 문자열로 버전의 대소를 비교하면 v2.1.9 > v2.1.10 이 되어 통지가 중단되므로 비교하지 않는다.
  | ($r | map(.version)) as $vs
  | ($vs | index($last)) as $i
  # 통지 범위의 위 끝. 실행 버전도 같은 방식으로 찾는다. 캐시에 없으면(빈 값 포함) 0 이므로 최신 릴리스까지 알린다.
  # 실행 버전이 보관 범위보다 오래된 경우도 여기에 해당하여 아직 설치하지 않은 릴리스까지 표시한다.
  | (($vs | index($running)) // 0) as $top
  | (
      # 기록이 없으면 최초 설치다. 과거 릴리스를 소급하여 알리지 않고 기준 버전만 기록한다.
      if ($last == "") then []
      # 기록은 있지만 캐시에 없으면 통지 기록이 캐시의 보관 범위보다 오래된 것이다.
      elif ($i == null) then $r[$top:$top + $fresh]
      # 기록이 실행 버전보다 최신이면 끝이 시작보다 앞이므로 빈 구간이 된다. 이미 알린 상태다.
      else $r[$top:$i]
      end
    ) as $new

  | if ($new | length) == 0 then
      # 미통지분 없음. 최초 설치일 때만 기준 버전을 기록한다.
      if ($last == "" and ($r|length) > 0) then "BASE", $r[$top].version, ""
      else "NONE", "", "" end
    else
      # impact:internal 은 화면과 컨텍스트 어디에도 싣지 않는다.
      [ $new[] | . as $rel | $rel.items[] | select(.impact == "user") | . + {v: $rel.version} ] as $user
      | [ $user[] | select(.weight == 1) ] as $shown
      | [ $user[] | select(.weight == 2) ] as $second
      # 미통지 버전이 여럿이어도 버전별로 나누지 않고 하나로 합쳐 줄 수 상한을 함께 적용한다. 머리줄에만 범위를 표시한다.
      | ( if ($new|length) == 1 then "Claude Code \($new[0].version)"
          else "Claude Code \($new[-1].version) → \($new[0].version) (\($new|length)개 버전)"
          end ) as $head
      | ($second | length) as $n2
      # 화면은 네 가지다. 출력 없음 · weight 1 목록 · weight 2 항목 하나 · 안내 문구.
      | (
          # impact:user 항목이 없으면 화면에 표시하지 않는다. 새 버전이 있다는 사실만으로는 알리지 않는다.
          if ($user | length) == 0 then ""
          else
            # 머리줄의 "주요 변경" 은 weight 1 항목을 표시할 때만 붙인다. 아래의 "주요 변경은 없습니다" 와 모순되지 않게 한다.
            "[release-herald] \($head)" + (if ($shown | length) > 0 then " 주요 변경" else "" end) + "\n"
            + ( if ($shown | length) > 0 then
                  # $new 가 최신순이므로 최신 릴리스의 항목부터 상한까지 표시한다.
                  ([ $shown[0:$max][] | "  · \(.ko)" ] | join("\n"))
                  # 생략한 항목이 있으면 그 수를 표시한다. 나머지는 컨텍스트에 있으므로 질문하도록 안내한다.
                  + (if ($shown | length) > $max then "\n  … 주요 변경 \(($shown | length) - $max)건이 더 있습니다. 물어보시면 답해 드립니다." else "" end)
                # 미통지 릴리스 전체에 weight 1 항목이 없을 때만 아래 두 경우를 적용한다. 화면을 비우면 통지 기록만 갱신되어
                # 이 릴리스들은 세션 시작에 다시 표시되지 않는다. weight 2 를 모두 표시하면 분량이 늘어나므로 하나만 표시한다.
                # 같은 릴리스의 항목에는 선후가 없으므로 문구에 "최신" 을 쓰지 않는다.
                elif $n2 == 0 then "  주요 변경은 없습니다. 세부 내역은 물어보시면 답해 드립니다."
                else "  주요 변경은 없습니다. 눈여겨볼 만한 변경 하나를 소개합니다.\n  · \($second[0].ko)"
                end )
            + "\n  \($new[0].url)"
          end
        ) as $sys

      # 원문(en)도 함께 싣는다. ko 는 80자 상한 때문에 환경변수명 · 설정 키 같은 식별자가 생략될 수 있다.
      | ( "[release-herald] 마지막 통지 이후의 Claude Code 릴리스입니다 (최신 우선). "
          + "사용자 화면에는 이 중 일부만 표시되었으므로, 사용자가 보지 못한 항목을 물어도 여기서 답하세요.\n"
          + ([ $new[]
               | ( [ .items[] | select(.impact == "user")
                     | "- [\(.kind)] \(.ko)\n      \(.en)" ] ) as $lines
               | "\n## \(.version) (\(.date)) \(.url)\n"
                 # 항목이 없는 이유를 명시한다. 원문에 항목이 없는 릴리스와 모든 항목이 알림에서 제외된 릴리스를 구분하지 않으면
                 # Claude 가 사실과 다르게 답할 수 있다.
                 + (if ($lines | length) > 0 then ($lines | join("\n"))
                    elif (.items | length) == 0 then "- (원문에 항목 없음)"
                    else "- (표시할 변경 없음 — 알림에서 제외된 변경뿐)" end)
             ] | join("\n"))
        ) as $ctx

      | ( { hookSpecificOutput: { hookEventName: "SessionStart", additionalContext: $ctx } }
          # systemMessage 가 비어 있으면 필드를 넣지 않는다. 빈 문자열은 화면에 빈 줄로 표시된다.
          + (if $sys == "" then {} else { systemMessage: $sys } end)
        ) as $payload

      | "SHOW", $new[0].version, ($payload | @json)
    end
  end
' "$CACHE" 2>/dev/null)

# 출력이 없으면 jq 가 실패한 것이다. 캐시를 JSON 으로 해석하지 못한 경우이므로 아래의 상태와 별도로 처리한다.
if [ -z "$RESULT" ]; then
  dbg "캐시를 읽지 못했다 (JSON 해석 실패)"
  exit 0
fi

# 상태 / 새로 기록할 버전 / payload. 프로세스를 늘리지 않도록 파라미터 확장으로 나눈다.
STATUS="${RESULT%%$'\n'*}"
REST="${RESULT#*$'\n'}"
NEWVER="${REST%%$'\n'*}"
PAYLOAD="${REST#*$'\n'}"
# REST 에 개행이 없으면 위 두 확장이 같은 값을 반환한다. 이때 payload 가 없는 것이다.
# NEWVER 에는 같은 처리를 하지 않는다. 처리하면 기준 버전만 기록하는 경로에서 그 버전이 삭제된다.
[ "$PAYLOAD" = "$REST" ] && PAYLOAD=""

case "$STATUS" in
  SCHEMA) dbg "지원하지 않는 계약 버전 — 출력 없이 종료"; exit 0 ;;
  NONE)   dbg "미통지분 없음 (기록=$LAST) — 정상 종료"; exit 0 ;;
  BASE)   dbg "최초 설치 — 기준 버전 $NEWVER 만 기록하고 출력 없이 종료" ;;
  SHOW)   dbg "미통지분 있음 — $NEWVER 까지 통지" ;;
  *)      dbg "알 수 없는 판정 상태($STATUS) — 출력 없이 종료"; exit 0 ;;
esac

# 기록 갱신. 최초 설치에서도 기준 버전을 기록하므로 payload 의 유무와 관계없이 처리한다.
if [ -n "$NEWVER" ]; then
  # 단조 증가 가드. 두 세션이 동시에 시작되어 양쪽 모두 알리는 것은 무해하지만 기록이 이전 버전으로 돌아가면 안 된다.
  # 쓰기 직전에 현재 값을 다시 읽어, 이 캐시에 없는 값이면 다른 세션이 더 최신인 캐시로 기록한 것이므로 갱신하지 않는다.
  # 이 캐시에 있으면 인덱스를 비교한다. 새로 기록할 값은 캐시의 최신 버전이 아니라 실행 버전이므로, 더 최신 버전을 실행하는
  # 세션이 먼저 기록한 값은 이 캐시에 있으면서도 더 최신일 수 있다.
  CUR=""
  [ -r "$STATE" ] && read -r CUR < "$STATE"
  CUR="${CUR//[[:space:]]/}"
  if [ -n "$CUR" ] && [ "$CUR" != "$LAST" ] &&
     ! jq -e --arg c "$CUR" --arg n "$NEWVER" '[.releases[].version] | index($c) as $ci
       | ($ci != null and $ci >= index($n))' "$CACHE" >/dev/null 2>&1; then
    dbg "기록이 그 사이 더 최신 값($CUR)으로 변경됨 — 갱신 취소"
  else
    STATE_DIR="${STATE%/*}"
    # 이미 있으면 mkdir 을 실행하지 않아 프로세스 생성을 줄인다.
    [ -d "$STATE_DIR" ] || mkdir -p "$STATE_DIR" 2>/dev/null
    # 일부만 기록된 파일을 다른 세션이 읽지 않도록 원자적으로 교체한다.
    if printf '%s\n' "$NEWVER" > "$STATE.tmp" 2>/dev/null; then
      mv -f "$STATE.tmp" "$STATE" 2>/dev/null || rm -f "$STATE.tmp" 2>/dev/null
      dbg "기록 갱신: ${LAST:-<없음>} → $NEWVER"
    fi
  fi
fi

# 최초 설치(BASE)에는 payload 가 없으므로 기준 버전만 기록하고 끝낸다.
if [ -z "$PAYLOAD" ]; then
  exit 0
fi

printf '%s\n' "$PAYLOAD"
exit 0
