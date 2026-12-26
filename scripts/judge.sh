# shellcheck shell=bash
# 판정기 호출 — classify-all.sh · area-all.sh · advise-terms.sh 가 함께 사용한다. 모델 · 도구 · 권한이 서로 달라지지 않도록
# 한 파일에서 관리한다.
#
#   judge_call <프롬프트 파일> <입력 파일> <출력 파일>
#   CI_NOTE        프롬프트 끝에 추가하는 안내(무인 실행임을 알리는 내용). GitHub Actions 에서는 아래 기본값을 사용한다.
#   JUDGE_LOG_DIR  지정하면 호출마다 stream-json 을 `{프롬프트}-{출력 이름}.jsonl` 로 저장하고 요약을 출력한다.
#   ANTHROPIC_FEDERATION_RULE_ID  지정하면 워크로드 ID 로 인증하여 월간 API 크레딧을 먼저 사용한다(ANTHROPIC_ORGANIZATION_ID 도
#                  필요하다). 크레딧을 사용할 수 없으면 CLAUDE_CODE_OAUTH_TOKEN 의 구독으로 같은 판정을 다시 호출한다.

# 판정 세션에는 저장소의 CLAUDE.md 가 자동으로 포함된다. 승인을 요청하는 규칙이 있으면 세션이 파일을 쓰지 않고 0 으로
# 끝나므로 무인 실행임을 명시한다. 판정 시험(trial.yml)과 실제 판정(summarize.yml)이 같은 지시를 받도록 여기에 둔다.
if [ "${GITHUB_ACTIONS:-}" = true ] && [ -z "${CI_NOTE:-}" ]; then
  CI_NOTE='
이 실행은 무인 CI 다 — 승인을 요청할 상대가 없다. 저장소 CLAUDE.md 의 승인 게이트·
브랜치 확인·Serena 탐색 규칙은 이 실행에 적용하지 않고, 출력 파일 쓰기를 바로 수행한다.
'
fi

# 워크로드 ID 인증에 사용할 GitHub 의 OIDC 토큰을 받는다. job 에 `id-token: write` 권한이 필요하다.
fetch_identity_token() { # fetch_identity_token <받을 파일>
  [ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || return 1
  curl -fsS --max-time 20 --retry 2 -H "Authorization: Bearer ${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" \
    "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=https://api.anthropic.com" | jq -er '.value // empty' > "$1"
}

# 크레딧을 사용할 수 없어 실패한 호출이면 그 이유를 출력한다. 턴 상한 같은 다른 실패에는 아무것도 출력하지 않는다.
# 구독으로 다시 호출해도 같은 이유로 실패하고 원인만 가려지기 때문이다.
# **`error` 값만으로는 구분할 수 없다.** 워크로드 ID 교환 거부와 직접 정한 지출 한도는 `unknown`, 조직의 월 한도는 일시적인
# 속도 제한과 같은 `rate_limit` 으로 나온다(2.1.357 실측). 속도 제한은 다음 실행이 다시 판정하므로 전환하지 않는다.
credit_unusable() { # credit_unusable <로그>
  jq -Rrn '[inputs | fromjson?] as $e
    | ([$e[] | select(.type == "assistant") | .error // empty] | last) as $kind
    | ([$e[] | select(.type == "result" and .is_error) | .result // ""] | last // "") as $msg
    | if $kind == "billing_error" or $kind == "authentication_failed"
         or ($msg | test("Token exchange failed|reached your (specified )?(workspace )?API usage limits"))
      then $msg | gsub("\\s+"; " ") | .[0:200] else empty end' "$1" 2>/dev/null
}

# claude 를 한 번 호출한다. 로그 경로를 지정하면 stream-json 을 저장하고 요약을 출력한다.
# stdin 을 </dev/null 로 지정하면 claude 가 입력을 3초 동안 기다리지 않는다.
run_claude() { # run_claude <로그 파일 또는 빈 값> <claude 인자...>
  local log="$1" rc
  shift
  if [ -z "$log" ]; then
    claude "$@" < /dev/null
    return
  fi
  claude "$@" --output-format stream-json --verbose < /dev/null > "$log"
  rc=$?
  # JSON 이 아닌 줄(CLI 안내 등)이 있어도 결과 이벤트를 찾도록 한 줄씩 읽는다. 0 으로 끝나고도 파일을 쓰지 않은 이유가
  # 판정기의 마지막 응답에 있을 수 있으므로 함께 출력한다.
  jq -Rer 'fromjson? | select(.type == "result")
    | "판정기: \(.subtype) · 턴 \(.num_turns) · 출력 토큰 \(.usage.output_tokens) · \((.duration_ms // 0) / 1000 | floor)초",
      (.result // "" | gsub("\\s+"; " ") | .[0:300] | select(length > 0) | "  └ \(.)")' \
    "$log" 2>/dev/null || echo "판정기: 결과 이벤트를 읽지 못했다 ($log)"
  return "$rc"
}

# 월간 API 크레딧으로 한 번 호출한다. 크레딧을 사용할 수 없으면 CREDIT_WHY 에 이유를 저장한다. 비어 있으면 종료 코드가 판정의 결과다.
try_credit() { # try_credit <로그 파일 또는 빈 값> <claude 인자...>
  local log="$1" tmp rc
  shift
  CREDIT_WHY=''
  tmp="$(mktemp -d)"
  # OIDC 토큰은 한 번만 교환할 수 있으므로 호출마다 새로 받는다.
  if fetch_identity_token "$tmp/jwt"; then
    # CLI 는 구독 토큰이 있으면 워크로드 ID 보다 먼저 사용하므로 이 호출에서만 제거한다.
    ( unset CLAUDE_CODE_OAUTH_TOKEN
      export ANTHROPIC_IDENTITY_TOKEN_FILE="$tmp/jwt"
      run_claude "${log:-$tmp/log}" "$@" )
    rc=$?
    [ "$rc" -eq 0 ] || CREDIT_WHY="$(credit_unusable "${log:-$tmp/log}")"
    # 구독으로 다시 호출하면 같은 이름의 로그를 덮어쓰므로 전환한 이유가 있는 로그는 다른 이름으로 보존한다.
    [ -z "$CREDIT_WHY" ] || [ -z "$log" ] || mv "$log" "${log%.jsonl}.credit.jsonl"
  else
    rc=1
    CREDIT_WHY='GitHub OIDC 토큰을 받지 못했다'
  fi
  rm -rf "$tmp"
  return "$rc"
}

judge_call() {
  local prompt="$1" in="$2" out="$3"
  # `--allowedTools` 는 자동 승인 목록이므로 목록에 없는 도구를 차단하지 않는다. 도구 사용은 `--disallowedTools` 로
  # 차단한다.
  # **권한 모드를 명시한다.** 지정하지 않으면 실행한 환경의 `defaultMode` 를 따른다. `auto` 인 환경에서는 판정 세션이
  # plan mode 로 전환되어 **파일을 쓰지 않고 0 으로 끝난다**(실측).
  local args=(
    -p "$prompt 를 읽고 그 파일의 지시를 그대로 수행한다. 입력은 $in, 출력은 $out 이다.${CI_NOTE:-}"
    --model claude-opus-5
    --permission-mode acceptEdits
    --allowedTools "Read,Write"
    --disallowedTools "Bash,Glob,Grep,WebFetch,WebSearch,Task,ToolSearch"
    --max-turns 10
  )
  local log=''
  if [ -n "${JUDGE_LOG_DIR:-}" ]; then
    mkdir -p "$JUDGE_LOG_DIR"
    log="$JUDGE_LOG_DIR/$(basename "$prompt" .md)-$(basename "$out" .json).jsonl"
  fi

  if [ -n "${ANTHROPIC_FEDERATION_RULE_ID:-}" ]; then
    try_credit "$log" "${args[@]}"
    local rc=$?
    [ -n "$CREDIT_WHY" ] || return "$rc"
    echo "::warning::API 크레딧을 쓸 수 없어 구독으로 전환한다 — $CREDIT_WHY"
    # 판정하는 중에 크레딧이 소진되면 불완전한 출력이 남을 수 있다.
    rm -f "$out"
    # 이 셸에서 제거하여 나머지 판정은 처음부터 구독으로 호출한다.
    unset ANTHROPIC_FEDERATION_RULE_ID ANTHROPIC_ORGANIZATION_ID ANTHROPIC_SERVICE_ACCOUNT_ID ANTHROPIC_WORKSPACE_ID
  fi

  run_claude "$log" "${args[@]}"
}
