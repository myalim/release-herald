#!/usr/bin/env bash
# 셸 스크립트와 워크플로를 로컬에서 검사한다. actionlint 는 YAML 문법과 `${{ }}` 표현식을 검사하고, shellcheck 이 있으면
# `run:` 안의 셸도 검사한다.
#
#   사용법: ./scripts/lint-workflows.sh
#   설치:   brew install actionlint

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"

if ! command -v actionlint >/dev/null 2>&1; then
  echo "actionlint 가 없습니다 — brew install actionlint" >&2
  exit 2
fi

ROOT="$(cd "$HERE/.." && pwd)"
rc=0

find "$ROOT/.github/workflows" -type f \( -name '*.yml' -o -name '*.yaml' \) -print0 2>/dev/null \
  | xargs -0 -r actionlint || rc=1

# actionlint 는 워크플로의 `run:` 블록만 shellcheck 에 전달하므로 셸 스크립트 파일은 별도로 검사한다.
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck "$ROOT/scripts/"*.sh "$ROOT/hooks/"*.sh || rc=1
else
  echo "shellcheck 이 없어 셸 스크립트는 건너뜁니다 — brew install shellcheck" >&2
fi

exit "$rc"
