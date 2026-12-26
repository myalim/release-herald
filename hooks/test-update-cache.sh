#!/usr/bin/env bash
# update-cache.sh 회귀 테스트 — 네트워크 없이 전체 흐름을 검사한다.
#
# `curl` 을 모의 명령으로 대체한다. 실제 원격을 사용하면 네트워크 상태와 요청 수 제한에 따라 결과가 달라지고, 계약과 다른
# 응답 같은 실패를 재현할 수 없다. 실제 원격과의 연결은 검사하지 않는다.
#
#   사용법: ./hooks/test-update-cache.sh

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
UPDATER="$HERE/update-cache.sh"
SRC="$HERE/../data/summaries.json"

command -v jq >/dev/null 2>&1 || { echo "jq 가 필요합니다"; exit 2; }
[ -r "$SRC" ] || { echo "fixture 원본이 없습니다: $SRC"; exit 2; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
CACHE="$TMP/cache/summaries.json"
STATE_DIR="$TMP/state"
STUB_DIR="$TMP/bin"
mkdir -p "$STUB_DIR"

# 모의 curl. 실제 `curl -i` 처럼 상태 줄 · 헤더 · 빈 줄 · 본문을 출력한다. ETag 는 본문의 cksum 이므로 본문을 바꾸면
# 함께 바뀌고, If-None-Match 가 같으면 304 를 출력한다.
#   fetch-response  본문
#   fetch-exit      0 이 아니면 출력 없이 이 코드로 끝난다(오프라인)
#   fetch-noetag    파일이 있으면 ETag 헤더를 제외한다
#   fetch-args      받은 인자를 한 줄씩 기록한다
cat > "$STUB_DIR/curl" <<'STUB'
#!/bin/sh
D="$TMPDIR_FOR_STUB"
printf '%s\n' "$*" >> "$D/fetch-args"
code=$(cat "$D/fetch-exit" 2>/dev/null || echo 0)
[ "$code" -ne 0 ] && exit "$code"
etag="\"$(cksum < "$D/fetch-response" | awk '{print $1}')\""
case "$*" in
  *"If-None-Match: $etag"*)
    printf 'HTTP/2 304 \r\netag: %s\r\n\r\n' "$etag"; exit 0 ;;
esac
printf 'HTTP/2 200 \r\n'
[ -e "$D/fetch-noetag" ] || printf 'etag: %s\r\n' "$etag"
printf 'Content-Type: text/plain\r\n\r\n'
cat "$D/fetch-response"
STUB
chmod +x "$STUB_DIR/curl"
export TMPDIR_FOR_STUB="$TMP"

PASS=0; FAIL=0
chk() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  ✓ %s\n' "$1"
        else FAIL=$((FAIL+1)); printf '  ✗ %s — 기대=%s 실제=%s\n' "$1" "$3" "$2"; fi; }

run() { # run [--force] — 쿨다운은 $T_COOLDOWN(기본 1시간)
  PATH="$STUB_DIR:$PATH" \
  RELEASE_HERALD_COOLDOWN="${T_COOLDOWN:-3600}" \
  RELEASE_HERALD_CACHE="$CACHE" \
  RELEASE_HERALD_STATE_DIR="$STATE_DIR" \
    "$UPDATER" "$@" >/dev/null 2>&1
}
count() { jq -r '.releases | length' "$CACHE" 2>/dev/null || echo "-"; }

echo 0 > "$TMP/fetch-exit"
cp "$SRC" "$TMP/fetch-response"

echo "── 정상 경로 ──"
run --force
chk "캐시 생성됨"            "$([ -f "$CACHE" ] && echo y || echo n)" "y"
chk "보관 상한(8) 적용"      "$(count)" "8"
chk "최신 우선 정렬 보존"     "$(jq -r '.releases[0].version' "$CACHE")" "$(jq -r '.releases[0].version' "$SRC")"
chk "갱신 시각 기록"          "$([ -s "$STATE_DIR/last-update" ] && echo y || echo n)" "y"

PATH="$STUB_DIR:$PATH" RELEASE_HERALD_CACHE="$CACHE" RELEASE_HERALD_STATE_DIR="$STATE_DIR" \
  RELEASE_HERALD_CACHE_KEEP=2 "$UPDATER" --force >/dev/null 2>&1
chk "보관 개수의 변경이 반영됨" "$(count)" "2"
run --force

echo "── 쿨다운 ──"
# 원격의 내용을 바꾼 뒤 실행한다. 쿨다운이 적용되면 캐시가 유지된다.
jq '.releases = .releases[0:2]' "$SRC" > "$TMP/fetch-response"
run
chk "쿨다운 중에는 받지 않음"  "$(count)" "8"
run --force
chk "--force 는 쿨다운 무시"   "$(count)" "2"
cp "$SRC" "$TMP/fetch-response"

echo "── 실패 경로 (모두 캐시 유지) ──"
run --force   # 정상 상태로 복원
BEFORE="$(count)"

echo 1 > "$TMP/fetch-exit"
run --force
chk "내려받기 실패 → 캐시 유지"    "$(count)" "$BEFORE"
echo 0 > "$TMP/fetch-exit"

printf '{"schema":2,"releases":[]}' > "$TMP/fetch-response"
run --force
chk "지원하지 않는 스키마 → 캐시 유지" "$(count)" "$BEFORE"

printf '<!DOCTYPE html><html>login</html>' > "$TMP/fetch-response"
run --force
chk "JSON 아닌 응답 → 캐시 유지" "$(count)" "$BEFORE"

printf '{"schema":1}' > "$TMP/fetch-response"
run --force
chk "releases 없는 응답 → 캐시 유지" "$(count)" "$BEFORE"
cp "$SRC" "$TMP/fetch-response"

echo "── 락 ──"
mkdir -p "$STATE_DIR/update.lock"
jq '.releases = .releases[0:1]' "$SRC" > "$TMP/fetch-response"
run --force
chk "락이 있으면 갱신하지 않음"       "$(count)" "$BEFORE"
rmdir "$STATE_DIR/update.lock"

mkdir -p "$STATE_DIR/update.lock"
touch -t "$(date -v-20M +%Y%m%d%H%M 2>/dev/null || date -d '20 min ago' +%Y%m%d%H%M)" "$STATE_DIR/update.lock"
run --force
chk "오래된 락은 무시하고 진행"  "$(count)" "1"
chk "락 정리됨"                "$([ -d "$STATE_DIR/update.lock" ] && echo y || echo n)" "n"

echo "── 조건부 요청 (ETag) ──"
# --force 는 조건부 요청도 생략하므로 쿨다운을 0 으로 지정하여 실행한다.
ETAG_F="$STATE_DIR/etag"
last_args() { tail -1 "$TMP/fetch-args"; }
cp "$SRC" "$TMP/fetch-response"
run --force
chk "받으면 ETag 기록"              "$([ -s "$ETAG_F" ] && echo y || echo n)" "y"
chk "--force 는 조건 없이 받음"     "$(last_args | grep -c 'If-None-Match')" "0"

echo 0 > "$STATE_DIR/last-update"
CACHE_SUM="$(cksum < "$CACHE")"
T_COOLDOWN=0 run
chk "원본이 그대로면 조건부로 요청"    "$(last_args | grep -c 'If-None-Match')" "1"
chk "304 → 캐시 유지"             "$(cksum < "$CACHE")" "$CACHE_SUM"
chk "304 도 갱신 시각을 기록"        "$([ "$(cat "$STATE_DIR/last-update")" -gt 0 ] && echo y || echo n)" "y"

jq '.releases = .releases[0:3]' "$SRC" > "$TMP/fetch-response"
OLD_ETAG="$(cat "$ETAG_F")"
T_COOLDOWN=0 run
chk "원본이 바뀌면 200 으로 받음"    "$(count)" "3"
chk "ETag 도 새 값으로 바뀜"         "$([ "$(cat "$ETAG_F")" != "$OLD_ETAG" ] && echo y || echo n)" "y"

# 캐시가 손상되고 ETag 만 남은 상태. 조건부로 요청하면 304 가 반환되어 캐시를 복구할 수 없다.
printf 'broken' > "$CACHE"
T_COOLDOWN=0 run
chk "캐시가 손상되면 조건 없이 요청"   "$(last_args | grep -c 'If-None-Match')" "0"
chk "손상된 캐시가 복구됨"             "$(count)" "3"
rm -f "$CACHE"
T_COOLDOWN=0 run
chk "캐시가 없어도 조건 없이 받음"   "$(count)" "3"

KEEP_ETAG="$(cat "$ETAG_F")"
echo 1 > "$TMP/fetch-exit"
T_COOLDOWN=0 run
chk "내려받기 실패 → ETag 유지"          "$(cat "$ETAG_F")" "$KEEP_ETAG"
echo 0 > "$TMP/fetch-exit"

printf '{"schema":2,"releases":[]}' > "$TMP/fetch-response"
T_COOLDOWN=0 run
chk "계약 불일치 → ETag 유지"        "$(cat "$ETAG_F")" "$KEEP_ETAG"
chk "계약 불일치 → 캐시 유지"        "$(count)" "3"

# 이전 ETag 를 남기면 새 캐시와 이전 원본의 ETag 가 짝이 된다.
cp "$SRC" "$TMP/fetch-response"
touch "$TMP/fetch-noetag"
T_COOLDOWN=0 run
chk "ETag 없는 응답 → 기록 삭제"     "$([ -e "$ETAG_F" ] && echo y || echo n)" "n"
chk "ETag 없는 응답도 캐시 교체"     "$(count)" "8"
rm -f "$TMP/fetch-noetag"

echo "── 임시 파일 정리 ──"
chk "임시 파일을 남기지 않음" "$(find "$TMP/cache" -name '*.fetch.*' -o -name '*.trim.*' -o -name '*.resp.*' | wc -l | tr -d ' ')" "0"

echo
echo "통과 $PASS · 실패 $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
