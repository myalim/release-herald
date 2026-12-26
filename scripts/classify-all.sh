#!/usr/bin/env bash
# 판정 — 대기 중인 릴리스를 하나씩 판정기에 전달하고, 실패를 모아 마지막에 한 번 알린다.
#
# 워크플로의 `run:` 이 아니라 파일로 두어 로컬에서도 실행할 수 있다. `CLASSIFY_CMD` 로 판정 호출을 대체하면 모델
# 사용량 없이 흐름을 확인할 수 있다.
#
#   사용법: scripts/classify-all.sh [pending-dir] [judged-dir]
#   기본값: data/pending · data/judged
#
#   CLASSIFY_CMD  판정 호출을 대체할 명령. 입력과 출력 두 인자를 받아야 한다. 지정하지 않으면 claude CLI 를 호출한다.
#   CI_NOTE       판정 프롬프트 끝에 추가하는 안내 (Actions 의 기본값은 judge.sh).
#
# 한 릴리스가 실패해도 계속 진행하고 마지막에 1 로 끝낸다. 중단하면 나머지 릴리스도 판정하지 못하고, 원본 피드(최근
# 10개)에서 빠진 릴리스는 다시 받을 수 없다.

set -u

# 실행한 위치에 따라 `rm -rf` 의 대상과 프롬프트의 경로가 달라지지 않도록 스크립트의 위치에서 저장소 루트를 구한다.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/judge.sh
. "$ROOT/scripts/judge.sh"

PENDING_DIR="${1:-$ROOT/data/pending}"
JUDGED_DIR="${2:-$ROOT/data/judged}"

[ -d "$PENDING_DIR" ] || { echo "대기 디렉터리가 없습니다: $PENDING_DIR" >&2; exit 2; }

# 이전 실행의 판정이 남아 있으면 이번 실패를 확인할 수 없으므로 삭제한다.
rm -rf "$JUDGED_DIR"
mkdir -p "$JUDGED_DIR"

classify_one() {
  local in="$1" out="$2"
  if [ -n "${CLASSIFY_CMD:-}" ]; then
    $CLASSIFY_CMD "$in" "$out"
    return
  fi
  judge_call "$ROOT/prompts/classify.md" "$in" "$out"
}

# 조각(`{버전}@{번호}`, build.py `_chunks`)의 판정을 저장할 디렉터리. 합친 판정만 `$JUDGED_DIR` 에 둔다.
PARTS="$JUDGED_DIR/parts"
mkdir -p "$PARTS"

# 조각이 하나라도 실패한 릴리스는 합치지 않는다. 판정 파일이 없는 릴리스는 merge 가 거부한다.
join_release() { # join_release <버전>
  local base="$1"
  case "$failed " in *" $base@"*) echo "::warning::$base — 실패한 조각이 있어 합치지 않는다"; return ;; esac
  jq -s 'if (map(.version) | unique | length) == 1 then {version: .[0].version, items: map(.items[]),
      new_terms: [.[].new_terms | arrays[]]}
    else error("조각마다 버전이 다름") end' "$PARTS/$base"@*.json \
    > "$JUDGED_DIR/$base.json" 2>/dev/null || {
    rm -f "$JUDGED_DIR/$base.json"
    echo "::warning::$base — 조각의 판정을 합치지 못했다"
    failed="$failed $base"
  }
}

failed=''
found=0
for f in "$PENDING_DIR"/*.json; do
  # 일치하는 파일이 없으면 glob 이 문자열 그대로 남는다. 대기 중인 릴리스가 없는 경우다.
  [ -e "$f" ] || break
  found=$((found + 1))
  v=$(basename "$f" .json)
  case "$v" in *@*) out="$PARTS/$v.json" ;; *) out="$JUDGED_DIR/$v.json" ;; esac
  echo "::group::판정 $v"
  if classify_one "$f" "$out"; then
    # 판정기가 0 으로 끝나고도 파일을 쓰지 않을 수 있다.
    test -s "$out" || {
      echo "::warning::$v — 판정이 0 으로 끝났으나 출력 파일이 없다"
      failed="$failed $v"
    }
  else
    echo "::warning::$v — 판정이 실패로 끝났다"
    failed="$failed $v"
  fi
  echo "::endgroup::"
  # 마지막 조각을 판정하면 바로 합친다. 모든 판정이 끝난 뒤에 합치면 단계의 시간 제한에 도달했을 때 판정을 마친 릴리스도
  # 합치지 못한다.
  case "$v" in
    *@*)
      last=$(printf '%s\n' "$PENDING_DIR/${v%@*}"@*.json | tail -1)
      [ "$f" = "$last" ] && join_release "${v%@*}"
      ;;
  esac
done

echo "판정 호출 $found (큰 릴리스는 조각마다 한 번)"

if [ -n "$failed" ]; then
  echo "::error::판정 실패:$failed"
  exit 1
fi
