#!/usr/bin/env bash
# 표기가 갈린 용어마다 권장 표기를 모델에 한 번 묻는다. 기준은 prompts/terms.md 에 있다.
#
#   사용법: scripts/advise-terms.sh <입력> <출력>
#   입력은 `propose-terms.sh ask` 가 만들고 출력은 `propose-terms.sh open` 이 검사한 뒤 PR 코멘트에 싣는다.
#
#   ADVISE_CMD  모델 호출을 대체하는 명령. 입력과 출력 두 인자를 받는다. 없으면 claude CLI 를 호출한다.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/judge.sh
. "$ROOT/scripts/judge.sh"
in="${1:?입력 파일을 지정해야 합니다}"
out="${2:?출력 파일을 지정해야 합니다}"

# 이전 실행의 답을 이번 답으로 사용하지 않도록 삭제한다.
rm -f "$out"

if [ -n "${ADVISE_CMD:-}" ]; then
  $ADVISE_CMD "$in" "$out"
else
  judge_call "$ROOT/prompts/terms.md" "$in" "$out"
fi || { echo "::warning::표기 권장안을 받지 못했다"; exit 1; }

# 모델이 0 으로 끝나고도 파일을 쓰지 않을 수 있다.
[ -s "$out" ] || { echo "::warning::모델이 정상 종료했지만 표기 권장안이 없다"; exit 1; }
