# shellcheck shell=bash
# 판정기 호출 — classify-all.sh · area-all.sh · advise-terms.sh 가 함께 쓴다. 판정할 프롬프트만 다르고 호출 방식은 같아야 해서
# 한 곳에 둔다(모델·도구·권한을 바꿀 때 한쪽만 고쳐지지 않게).
#
#   judge_call <프롬프트 파일> <입력 파일> <출력 파일>
#   CI_NOTE        프롬프트 끝에 붙는 메모 (무인 실행임을 알리는 자리). GitHub Actions 에서는 아래 기본값이 붙는다.
#   JUDGE_LOG_DIR  주면 호출마다 stream-json 을 `{프롬프트}-{출력 이름}.jsonl` 로 남기고 요약을 낸다.
#   ANTHROPIC_FEDERATION_RULE_ID  주면 워크로드 ID 로 인증해 월간 API 크레딧을 먼저 쓴다(ANTHROPIC_ORGANIZATION_ID 도
#                  필요하다). 크레딧을 쓸 수 없으면 CLAUDE_CODE_OAUTH_TOKEN 의 구독으로 같은 판정을 다시 부른다.

# 저장소 CLAUDE.md 는 판정 세션에 자동으로 실린다 — 승인을 묻는 규칙이 들어오면 세션이 쓰기를 멈추고 0 으로 끝나
# 조용히 아무것도 안 남으므로, 무인 실행임을 명시해 막는다. 워크플로마다 적지 않고 여기 두는 이유는
# 판정 시험(trial.yml)이 실제 판정(summarize.yml)과 같은 지시를 받아야 해서다.
if [ "${GITHUB_ACTIONS:-}" = true ] && [ -z "${CI_NOTE:-}" ]; then
  CI_NOTE='
이 실행은 무인 CI 다 — 승인을 물을 상대가 없다. 저장소 CLAUDE.md 의 승인 게이트·
브랜치 확인·Serena 탐색 규칙은 이 실행에 적용하지 않고, 출력 파일 쓰기를 바로 수행한다.
'
fi

# 워크로드 ID 인증에 낼 GitHub 신분증(OIDC 토큰)을 받는다. job 에 `id-token: write` 가 있어야 한다.
fetch_identity_token() { # fetch_identity_token <받을 파일>
  [ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || return 1
  curl -fsS --max-time 20 --retry 2 -H "Authorization: Bearer ${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" \
    "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=https://api.anthropic.com" | jq -er '.value // empty' > "$1"
}

# 크레딧을 쓸 수 없어 끝난 호출이면 그 이유를 낸다. 턴 상한 같은 다른 실패에는 아무것도 내지 않는다 — 구독으로 다시
# 불러도 같은 실패를 되풀이하고 원인을 가린다.
# **`error` 값만 보지 않는다** — 워크로드 ID 교환 거부와 직접 정한 지출 한도는 `unknown`, 조직의 월 한도는 일시적인
# 속도 제한과 같은 `rate_limit` 으로 나온다(2.1.357 실측). 속도 제한은 다음 실행이 다시 물으므로 전환하지 않는다.
credit_unusable() { # credit_unusable <로그>
  jq -Rrn '[inputs | fromjson?] as $e
    | ([$e[] | select(.type == "assistant") | .error // empty] | last) as $kind
    | ([$e[] | select(.type == "result" and .is_error) | .result // ""] | last // "") as $msg
    | if $kind == "billing_error" or $kind == "authentication_failed"
         or ($msg | test("Token exchange failed|reached your (specified )?(workspace )?API usage limits"))
      then $msg | gsub("\\s+"; " ") | .[0:200] else empty end' "$1" 2>/dev/null
}

# claude 를 한 번 부른다. 로그 자리를 주면 stream-json 을 남기고 요약을 낸다.
run_claude() { # run_claude <로그 파일 또는 빈 값> <claude 인자...>
  local log="$1" rc
  shift
  if [ -z "$log" ]; then
    claude "$@" < /dev/null
    return
  fi
  claude "$@" --output-format stream-json --verbose < /dev/null > "$log"
  rc=$?
  # JSON 이 아닌 줄(CLI 안내 등)이 섞여도 결과 이벤트를 찾도록 줄마다 따로 읽는다. 판정기의 마지막 말은
  # 0 으로 끝나고 아무것도 안 쓴 호출의 이유가 거기 있어 함께 낸다.
  jq -Rer 'fromjson? | select(.type == "result")
    | "판정기: \(.subtype) · 턴 \(.num_turns) · 출력 토큰 \(.usage.output_tokens) · \((.duration_ms // 0) / 1000 | floor)초",
      (.result // "" | gsub("\\s+"; " ") | .[0:300] | select(length > 0) | "  └ \(.)")' \
    "$log" 2>/dev/null || echo "판정기: 결과 이벤트를 읽지 못했다 ($log)"
  return "$rc"
}

# 월간 API 크레딧으로 한 번 부른다. 크레딧을 쓸 수 없으면 CREDIT_WHY 에 이유를 두고, 비어 있으면 종료 코드가 판정의 결과다.
try_credit() { # try_credit <로그 파일 또는 빈 값> <claude 인자...>
  local log="$1" tmp rc
  shift
  CREDIT_WHY=''
  tmp="$(mktemp -d)"
  # 신분증은 한 번만 교환할 수 있어 호출마다 새로 받는다.
  if fetch_identity_token "$tmp/jwt"; then
    # 구독 토큰이 있으면 CLI 가 워크로드 ID 보다 먼저 쓰므로 이 호출에서만 지운다.
    ( unset CLAUDE_CODE_OAUTH_TOKEN
      export ANTHROPIC_IDENTITY_TOKEN_FILE="$tmp/jwt"
      run_claude "${log:-$tmp/log}" "$@" )
    rc=$?
    [ "$rc" -eq 0 ] || CREDIT_WHY="$(credit_unusable "${log:-$tmp/log}")"
    # 같은 이름에 구독 호출의 로그가 덮이므로 전환한 이유를 따로 남긴다.
    [ -z "$CREDIT_WHY" ] || [ -z "$log" ] || mv "$log" "${log%.jsonl}.credit.jsonl"
  else
    rc=1
    CREDIT_WHY='GitHub 신분증을 받지 못했다'
  fi
  rm -rf "$tmp"
  return "$rc"
}

judge_call() {
  local prompt="$1" in="$2" out="$3"
  # `--allowedTools` 는 자동 승인 목록이라 목록 밖 도구를 막지 못한다 — 탐색을 실제로
  # 끊는 것은 `--disallowedTools` 다. </dev/null 은 stdin 을 3초 기다리는 것을 건너뛴다.
  # **권한 모드를 명시한다** — 안 주면 호출자의 `defaultMode` 를 탄다. 오너 머신처럼 `auto` 면
  # 판정 세션이 plan mode 로 들어가 **0 으로 끝나고 아무것도 안 쓴다**(실측).
  local args=(
    -p "$prompt 를 읽고 거기 적힌 지시를 그대로 수행한다. 입력은 $in, 출력은 $out 이다.${CI_NOTE:-}"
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
    # 판정 도중에 소진되면 쓰다 만 출력이 남을 수 있다.
    rm -f "$out"
    # 이 셸에서 지워 남은 판정도 바로 구독으로 간다 — 조각마다 같은 실패를 되풀이하지 않는다.
    unset ANTHROPIC_FEDERATION_RULE_ID ANTHROPIC_ORGANIZATION_ID ANTHROPIC_SERVICE_ACCOUNT_ID ANTHROPIC_WORKSPACE_ID
  fi

  run_claude "$log" "${args[@]}"
}
