#!/usr/bin/env bash
# 캐시 갱신 — 원격의 요약 파일을 로컬 캐시에 저장한다. 세션 시작 훅이 실행하고 **끝날 때까지 기다린다**.
#
# 표시할 항목은 이 스크립트가 아니라 세션 시작 훅이 캐시를 읽고 결정한다.
#
# 오프라인 · 요청 수 제한 · 잘못된 응답을 비롯한 모든 실패는 기존 캐시를 유지하고 출력 없이 종료한다.
#
# **훅이 기다리므로 이 스크립트의 실행 시간만큼 세션 시작이 늦어진다.** 상한은 훅 등록의 `timeout` 이고, 네트워크를
# 사용하는 빈도는 아래 쿨다운이 정한다. 진단 출력은 RELEASE_HERALD_DEBUG=1 로 켠다.
#
#   수동 실행: ./hooks/update-cache.sh [--force]
#     --force  쿨다운과 조건부 요청(ETag)을 생략하고 즉시 전체를 받는다 (진단 · 설정 변경 후 재수신용)

set -u

CACHE="${RELEASE_HERALD_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/release-herald/summaries.json}"
STATE_DIR="${RELEASE_HERALD_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/release-herald}"
STAMP="$STATE_DIR/last-update"
LOCK="$STATE_DIR/update.lock"
ETAG_FILE="$STATE_DIR/etag"   # 캐시와 짝인 원본의 ETag

# 세션을 시작할 때마다 네트워크를 사용하지 않도록 최소 간격을 둔다. 생성 주기(3시간, summarize.yml)보다 길면 새로
# 생성된 요약의 반영이 늦어지므로 그 1/3 로 정했다.
COOLDOWN="${RELEASE_HERALD_COOLDOWN:-3600}"   # 1시간

# 캐시에 보관할 릴리스 수. **훅의 비용은 파일 크기가 아니라 한 번에 조립하는 미통지 릴리스 수에 비례한다.**
# 11개를 모두 알리는 경우 세션 시작의 처리 시간 예산을 초과했고 8개에서는 절반으로 줄었다(실측).
KEEP="${RELEASE_HERALD_CACHE_KEEP:-8}"

REPO="${RELEASE_HERALD_REPO:-myalim/release-herald}"
# 사용자에게 `gh` 로그인을 요구하지 않도록 공개 저장소의 raw 경로에서 인증 없이 받는다.
# raw 는 ETag 와 304 를 지원하고 CDN 캐시의 유효 시간은 5분이다. 인증 없는 요청에는 IP 단위의 횟수 제한이 있으나
# 갱신에 성공하면 쿨다운 동안 다시 요청하지 않는다. 실패하면 다음 세션이 다시 요청한다.
REF="${RELEASE_HERALD_REF:-main}"
SRC_PATH="${RELEASE_HERALD_SRC_PATH:-data/summaries.json}"
SRC_URL="https://raw.githubusercontent.com/$REPO/$REF/$SRC_PATH"

dbg() { [ -n "${RELEASE_HERALD_DEBUG:-}" ] && printf '[release-herald/update] %s\n' "$*" >&2; return 0; }

FORCE=""
[ "${1:-}" = "--force" ] && FORCE=1

command -v jq >/dev/null 2>&1 || { dbg "jq 없음"; exit 0; }
command -v curl >/dev/null 2>&1 || { dbg "curl 없음"; exit 0; }

# ── 쿨다운 ──────────────────────────────────────────────────────────
# stat 의 옵션이 macOS 와 Linux 에서 다르므로 파일의 수정 시각을 읽지 않고 시각을 숫자로 기록한다.
NOW=$(date +%s)
LAST=0
[ -r "$STAMP" ] && read -r LAST < "$STAMP"
case "$LAST" in '' | *[!0-9]*) LAST=0 ;; esac
if [ -z "$FORCE" ] && [ $((NOW - LAST)) -lt "$COOLDOWN" ]; then
  dbg "쿨다운 중 (마지막 갱신 $((NOW - LAST))초 전)"
  exit 0
fi

[ -d "$STATE_DIR" ] || mkdir -p "$STATE_DIR" 2>/dev/null || { dbg "상태 디렉터리 생성 실패"; exit 0; }

# ── 중복 실행 방지 ──────────────────────────────────────────────────
# 여러 세션을 동시에 시작하면 같은 파일을 중복하여 받으므로 락으로 방지한다. mkdir 은 원자적이라 락으로 쓸 수 있다.
if ! mkdir "$LOCK" 2>/dev/null; then
  # 비정상 종료된 프로세스가 남긴 락은 갱신을 계속 차단하므로 10분이 지난 락은 제거한다.
  if [ -d "$LOCK" ] && [ -z "$(find "$LOCK" -maxdepth 0 -mmin -10 2>/dev/null)" ]; then
    dbg "오래된 락 제거 후 진행"
    rmdir "$LOCK" 2>/dev/null
    mkdir "$LOCK" 2>/dev/null || exit 0
  else
    dbg "다른 인스턴스가 갱신 중"
    exit 0
  fi
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

# ── 받기 ────────────────────────────────────────────────────────────
CACHE_DIR="${CACHE%/*}"
[ -d "$CACHE_DIR" ] || mkdir -p "$CACHE_DIR" 2>/dev/null || { dbg "캐시 디렉터리 생성 실패"; exit 0; }

# rename 은 같은 파일 시스템 안에서만 원자적이므로 임시 파일을 캐시와 **같은 디렉터리**에 만든다.
RESP="$CACHE.resp.$$"
TMP="$CACHE.fetch.$$"
TRIM="$CACHE.trim.$$"
trap 'rm -f "$RESP" "$TMP" "$TRIM" 2>/dev/null; rmdir "$LOCK" 2>/dev/null' EXIT

# 쓰는 도중에 중단되어도 불완전한 파일이 남지 않도록 임시 파일에 쓰고 rename 한다.
atomic_write() { printf '%s\n' "$2" > "$1.tmp" 2>/dev/null && mv -f "$1.tmp" "$1" 2>/dev/null; }
# 캐시 계약. 조건부 요청 여부를 정할 때와 받은 내용을 검증할 때 같은 식을 사용한다.
CONTRACT='.schema == 1 and (.releases | type) == "array"'

# 조건부 요청. 직전 응답의 ETag 를 보내 원본이 그대로면 304 를 받고 본문은 받지 않는다. 원본은 릴리스가 누적될수록
# 커지지만 대부분의 갱신에서는 바뀌지 않는다.
# **캐시가 계약을 충족할 때만 ETag 를 보낸다.** 캐시가 없거나 손상되었는데 ETag 를 보내면 304 가 반환되어 캐시를 복구할
# 수 없다. --force 는 설정(보관 수 등)을 바꾼 뒤 다시 받는 용도이므로 조건 없이 받는다.
COND=()
if [ -z "$FORCE" ] && [ -s "$ETAG_FILE" ] \
   && jq -e "$CONTRACT" "$CACHE" >/dev/null 2>&1; then
  read -r PREV_ETAG < "$ETAG_FILE"
  [ -n "$PREV_ETAG" ] && COND=(-H "If-None-Match: $PREV_ETAG")
fi

# -i 로 헤더를 함께 받는다. curl 은 4xx·5xx 에도 0 으로 끝나므로 종료 코드가 아니라 상태 줄로 구분한다.
# 프록시의 CONNECT 응답을 상태 줄로 읽지 않도록 제외한다. 시간 상한은 훅 등록의 timeout(3초)보다 짧게 두어,
# 네트워크가 응답하지 않아도 이 스크립트가 먼저 끝나고 락과 임시 파일을 정리하게 한다.
curl -sS -i --suppress-connect-headers --connect-timeout 1 --max-time 2 ${COND[@]+"${COND[@]}"} \
   "$SRC_URL" > "$RESP" 2>/dev/null
STATUS=""
[ -s "$RESP" ] && read -r _ STATUS _ < "$RESP"
STATUS="${STATUS%$'\r'}"

if [ "$STATUS" = "304" ]; then
  # 변경이 없음을 확인한 경우에도 시각을 기록한다. 기록하지 않으면 다음 세션이 쿨다운 없이 다시 요청한다.
  atomic_write "$STAMP" "$NOW"
  dbg "변경 없음 (304) — 캐시 유지"
  exit 0
fi
if [ "$STATUS" != "200" ]; then
  dbg "내려받기 실패 (오프라인 · 요청 수 제한 · 경로 없음 · 상태 ${STATUS:-없음})"
  exit 0
fi

# 첫 빈 줄 뒤가 본문이다. ETag 는 다음 요청에 그대로 보내야 하므로 따옴표를 포함하여 저장한다. 헤더 이름의 대소문자는
# HTTP 버전에 따라 다르므로 소문자로 변환하여 찾는다.
awk 'f { print; next } /^\r?$/ { f = 1 }' "$RESP" > "$TMP" 2>/dev/null
NEW_ETAG=$(awk '/^\r?$/ { exit } tolower($0) ~ /^etag:/ { sub(/^[^:]*:[ \t]*/, ""); sub(/\r$/, ""); print; exit }' "$RESP" 2>/dev/null)

# ── 검증 ────────────────────────────────────────────────────────────
# 받은 내용이 요약 파일인지 확인한다. 프록시나 로그인 페이지가 200 으로 HTML 을 반환할 수 있다. 훅은 캐시를 신뢰하므로
# **잘못된 내용을 캐시에 넣는 것보다 갱신하지 않는 편이 낫다.**
if ! jq -e "$CONTRACT" "$TMP" >/dev/null 2>&1; then
  dbg "받은 내용이 계약과 다름 — 캐시 유지"
  exit 0
fi

# ── 보관 수 적용 + 원자적 교체 ────────────────────────────────────────────
if ! jq --argjson keep "$KEEP" '.releases = .releases[0:$keep]' "$TMP" > "$TRIM" 2>/dev/null; then
  dbg "보관 수 적용 실패"
  exit 0
fi

# ETag 는 캐시를 교체하기 **전에 삭제하고 교체한 뒤에** 기록한다. 그 사이에 실패하거나 훅의 timeout 으로 중단되어도
# 캐시와 ETag 가 서로 다른 원본을 가리키지 않는다. ETag 가 없으면 다음 실행이 조건 없이 받는다.
rm -f "$ETAG_FILE" 2>/dev/null
if mv -f "$TRIM" "$CACHE" 2>/dev/null; then
  atomic_write "$STAMP" "$NOW"
  if [ -n "$NEW_ETAG" ]; then
    atomic_write "$ETAG_FILE" "$NEW_ETAG"
  fi
  # 명령 치환은 dbg 가 출력하지 않아도 실행되므로, 진단 중이 아니면 릴리스 수를 세는 jq 호출을 생략한다.
  [ -n "${RELEASE_HERALD_DEBUG:-}" ] && dbg "갱신 완료: $(jq -r '.releases | length' "$CACHE" 2>/dev/null)개 릴리스 (원본 ref=$REF)"
else
  dbg "캐시 교체 실패"
fi
exit 0
