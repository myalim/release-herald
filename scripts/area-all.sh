#!/usr/bin/env bash
# 영역 판정 — 영역이 없는 릴리스의 영역만 묻고 결과를 영역 디렉터리에 저장한다.
#
# 입력은 `build.py area-pending` 이 만들고 결과의 검증과 추가는 `build.py attach-area` 가 한다.
#
#   사용법: scripts/area-all.sh [pending-dir] [areas-dir]
#   기본값: data/area-pending · data/areas
#
#   AREA_CMD  판정 호출을 대체할 명령. 입력과 출력 두 인자를 받아야 한다. 지정하지 않으면 claude CLI 를 호출한다.
#   CI_NOTE   판정 프롬프트 끝에 추가하는 안내 (Actions 의 기본값은 judge.sh).
#
# 판정이 실패해도 계속 진행하고 0 으로 끝낸다. 영역 파일이 없는 릴리스는 attach-area 가 "영역 누락" 으로 알리고
# 다음 실행에서 다시 대상이 된다.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/judge.sh
. "$ROOT/scripts/judge.sh"
PENDING_DIR="${1:-$ROOT/data/area-pending}"
AREAS_DIR="${2:-$ROOT/data/areas}"

[ -d "$PENDING_DIR" ] || { echo "영역 판정 대기 디렉터리가 없습니다: $PENDING_DIR" >&2; exit 2; }

# 이전 실행의 영역이 추가되지 않도록 삭제한다.
rm -rf "$AREAS_DIR"
mkdir -p "$AREAS_DIR"

area_one() {
  if [ -n "${AREA_CMD:-}" ]; then
    $AREA_CMD "$1" "$2"
    return
  fi
  judge_call "$ROOT/prompts/area.md" "$1" "$2"
}

found=0
for f in "$PENDING_DIR"/*.json; do
  # 일치하는 파일이 없으면 glob 이 문자열 그대로 남는다. 영역이 없는 릴리스가 없는 경우다.
  [ -e "$f" ] || break
  found=$((found + 1))
  v=$(basename "$f" .json)
  echo "::group::영역 $v"
  area_one "$f" "$AREAS_DIR/$v.json" || echo "::warning::$v — 영역 판정이 실패로 끝났다"
  echo "::endgroup::"
done

echo "영역을 물은 릴리스 $found"
