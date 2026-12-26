#!/usr/bin/env bash
# watch-pipeline.sh 회귀 테스트 — 이슈를 생성하고, 유지하고, 닫는 조건을 검사한다.
#
# 모의 `gh` 로 장애 상태를 만든다.
#
#   사용법: ./scripts/test-watch-pipeline.sh
#   전제:   jq (네트워크·GitHub 호출 없음)

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
RUN="$HERE/watch-pipeline.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
chk() { # chk <이름> <실제> <기대>
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  ✓ %s\n' "$1"
  else FAIL=$((FAIL+1)); printf '  ✗ %s — 기대=%s 실제=%s\n' "$1" "$3" "$2"; fi
}

# 모의 gh. 호출을 로그에 기록하고 원본 저장소의 릴리스 · 열린 이슈 · 이슈의 표시는 파일에서 읽는다.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'EOF'
#!/bin/sh
# 호출 수를 grep 으로 셀 수 있도록 여러 줄인 본문을 한 줄로 바꾸어 기록한다.
printf '%s ' "$@" | tr '\n' ' ' >> "$FAKE/log"; echo >> "$FAKE/log"
case "$1 $2" in
  "api repos/"*)   [ -f "$FAKE/upstream_fail" ] && exit 1; cat "$FAKE/upstream" ;;
  "issue list")    [ -f "$FAKE/list_fail" ] && exit 1; cat "$FAKE/open" 2>/dev/null ;;
  "issue view")    [ -f "$FAKE/view_fail" ] && exit 1; cat "$FAKE/last" 2>/dev/null ;;
  "issue create")  [ -f "$FAKE/create_fail" ] && exit 1 ;;
esac
exit 0
EOF
chmod +x "$TMP/bin/gh"

NOW=$(jq -n '"2026-10-20T00:00:00Z" | fromdateiso8601')
DAY=86400
iso() { jq -nr --argjson t "$1" '$t | todateiso8601'; }

# 요약에는 v1 만 있다.
echo '{"releases":[{"version":"v1"}]}' > "$TMP/summaries.json"

# 상황을 새로 만든다.
setup() { # setup <열린 이슈|""> <마지막 표시|""> <원본 저장소의 릴리스...>
  export FAKE="$TMP/fake"; rm -rf "$FAKE"; mkdir -p "$FAKE"; : > "$FAKE/log"
  [ -n "$1" ] && echo "$1" > "$FAKE/open"
  [ -n "$2" ] && echo "$2" > "$FAKE/last"
  shift 2
  : > "$FAKE/upstream"
  for l in "$@"; do echo "$l" >> "$FAKE/upstream"; done
}
run() { # run <RESULT>
  PATH="$TMP/bin:$PATH" RESULT="$1" REPO=o/r OWNER=me NOW="$NOW" \
    SUMMARIES="$TMP/summaries.json" bash "$RUN" >/dev/null 2>&1
}
calls() { grep -c "$1" "$FAKE/log" | tr -d ' '; }

echo "정상 — 이슈를 변경하지 않음"
setup "" "" "v1 $(iso $((NOW - 5*DAY)))"
run success
chk "이슈 생성 없음" "$(calls 'issue create')" 0
chk "댓글 없음" "$(calls 'issue comment')" 0

echo "실패 — 열린 이슈가 없으면 생성"
setup "" "" "v1 $(iso $((NOW - 5*DAY)))"
run failure
chk "이슈 생성" "$(calls 'issue create')" 1
chk "오너 멘션" "$(grep 'issue create' "$FAKE/log" | grep -c '@me')" 1
chk "failure 표시" "$(grep 'issue create' "$FAKE/log" | grep -c 'watch:failure')" 1

echo "같은 경보가 계속되면 댓글을 작성하지 않음"
setup 7 failure "v1 $(iso $((NOW - 5*DAY)))"
run failure
chk "댓글 없음" "$(calls 'issue comment')" 0
chk "이슈 생성 없음" "$(calls 'issue create')" 0

echo "경보의 종류가 바뀌면 댓글 작성"
setup 7 failure "v2 $(iso $((NOW - 4*DAY)))"
run success
chk "댓글 1" "$(calls 'issue comment')" 1
chk "새 stale 표시" "$(grep 'issue comment' "$FAKE/log" | grep -c 'watch:stale')" 1

echo "기간의 경계 — 3일 미만과 9일 이상은 제외"
setup "" "" "v2 $(iso $((NOW - 2*DAY)))" "v3 $(iso $((NOW - 10*DAY)))"
run success
chk "이슈 생성 없음" "$(calls 'issue create')" 0
setup "" "" "v2 $(iso $((NOW - 3*DAY)))"
run success
chk "정확히 3일은 포함" "$(calls 'issue create')" 1

echo "복구 — 열린 이슈를 닫음"
setup 7 stale "v1 $(iso $((NOW - 5*DAY)))"
run success
chk "복구 댓글" "$(calls 'issue comment')" 1
chk "닫기" "$(calls 'issue close')" 1

echo "원본 저장소 조회 실패 — 지연을 판정하지 않음"
setup "" "" "v2 $(iso $((NOW - 5*DAY)))"
touch "$FAKE/upstream_fail"
run success
chk "이슈 생성 없음" "$(calls 'issue create')" 0

echo "열린 이슈 조회 실패 — 이슈를 중복 생성하지 않음"
setup "" "" "v1 $(iso $((NOW - 5*DAY)))"
touch "$FAKE/list_fail"
run failure; rc=$?
chk "이슈 생성 없음" "$(calls 'issue create')" 0
chk "실행은 실패로 종료" "$rc" 1

echo "이슈 표시 조회 실패 — 같은 경보의 댓글을 작성하지 않음"
setup 7 failure "v1 $(iso $((NOW - 5*DAY)))"
touch "$FAKE/view_fail"
run failure; rc=$?
chk "댓글 없음" "$(calls 'issue comment')" 0
chk "실행은 실패로 종료" "$rc" 1

echo "이슈 생성 실패 — 경보를 보내지 못하면 실패로 종료"
setup "" "" "v1 $(iso $((NOW - 5*DAY)))"
touch "$FAKE/create_fail"
run failure; rc=$?
chk "실행은 실패로 종료" "$rc" 1

echo
echo "통과 $PASS · 실패 $FAIL"
[ "$FAIL" -eq 0 ]
