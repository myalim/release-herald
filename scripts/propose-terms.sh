#!/usr/bin/env bash
# 새 용어 확인 PR 을 관리한다. 표기가 갈린 용어를 용어표에 추가하는 PR 을 하나만 유지한다.
#
#   scripts/propose-terms.sh open           표기가 갈린 용어가 있으면 PR 을 생성하거나 열린 PR 에 추가한다
#   scripts/propose-terms.sh table <파일>   열린 PR 의 용어표를 저장한다. PR 이 없거나 용어표에 오류가 있으면 파일을 만들지 않는다
#
#   전제: gh 인증(GH_TOKEN) · origin 에 push 할 권한 · 요약과 기록을 origin 에 push 한 뒤의 체크아웃
#
# 추가할 용어는 new_terms.py 가 결정한다. 오너가 PR 에서 수정한 행은 변경하지 않는다.

set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BRANCH='bot/new-terms'
# release-please 는 fix 커밋이 있어야 새 버전을 배포한다. 용어표는 플러그인 업데이트로만 사용자에게 전달되므로 chore 로
# 커밋하면 사용자가 변경된 요약을 이전 표기로 검색하지 못한다.
TITLE='fix: 표기가 갈린 용어를 용어표에 추가'

# 포크에서도 같은 이름의 브랜치로 PR 을 생성할 수 있으므로 이 저장소의 브랜치만 확인한다.
open_pr() {
  gh pr list --head "$BRANCH" --state open --json number,isCrossRepository \
    --jq '[.[] | select(.isCrossRepository | not)][0].number // empty'
}

TMP="$(mktemp -d)"
cleanup() {
  git -C "$ROOT" worktree remove --force "$TMP/tree" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

number="$(open_pr)"

case "${1:-}" in
  table)
    out="${2:?저장할 파일을 지정해야 합니다}"
    rm -f "$out"
    [ -n "$number" ] || exit 0
    git -C "$ROOT" fetch -q origin "$BRANCH"
    git -C "$ROOT" show FETCH_HEAD:data/terms.json > "$TMP/terms.json"
    if python3 "$ROOT/scripts/new_terms.py" check "$TMP/terms.json"; then
      python3 "$ROOT/scripts/new_terms.py" overlay --table "$TMP/terms.json" --out "$out"
      echo "PR $number 의 표기를 임시 기준으로 사용한다"
    else
      echo "::warning::PR $number 의 용어표에 오류가 있어 main 의 용어표를 사용한다"
    fi
    ;;
  open)
    base=HEAD
    if [ -n "$number" ]; then
      git -C "$ROOT" fetch -q origin "$BRANCH"
      base=FETCH_HEAD
    fi
    git -C "$ROOT" worktree add -q --detach "$TMP/tree" "$base"
    table="$TMP/tree/data/terms.json"
    # 오류가 있는 용어표에는 용어를 추가하지 않는다. 이 단계가 실패로 끝나야 오너에게 통지된다.
    python3 "$ROOT/scripts/new_terms.py" check "$table"
    python3 "$ROOT/scripts/new_terms.py" propose --table "$table" --body "$TMP/body.md" > "$TMP/added"
    # 용어표에 추가하지 못한 용어의 경고도 표준 출력에 포함된다.
    skipped=0
    if grep '^::' "$TMP/added"; then skipped=1; fi
    if ! grep -qv '^::' "$TMP/added"; then
      echo '추가할 용어가 없다'
      exit "$skipped"
    fi
    git -C "$TMP/tree" -c user.name='github-actions[bot]' \
      -c user.email='41898282+github-actions[bot]@users.noreply.github.com' commit -qam "$TITLE"
    # push 는 원래 체크아웃에서 실행한다. actions/checkout 의 인증 설정은 저장소 경로 기준이라 임시 작업 트리에는 적용되지 않을 수 있다.
    commit="$(git -C "$TMP/tree" rev-parse HEAD)"
    if [ -n "$number" ]; then
      # 그 사이 오너가 push 했으면 거부된다. 오너의 커밋을 덮어쓰지 않고 다음 실행에서 다시 추가한다.
      git -C "$ROOT" push -q origin "$commit:refs/heads/$BRANCH"
      gh pr edit "$number" --body-file "$TMP/body.md"
    else
      # 열린 PR 이 없으면 원격에 남은 브랜치는 merge 했거나 닫은 PR 의 브랜치이므로 덮어쓴다.
      git -C "$ROOT" push -q --force origin "$commit:refs/heads/$BRANCH"
      gh pr create --head "$BRANCH" --base "${BASE_BRANCH:-main}" --title "$TITLE" --body-file "$TMP/body.md"
    fi
    # 나머지 용어를 제안한 뒤 실패로 끝내 추가하지 못한 용어가 있음을 통지한다.
    exit "$skipped"
    ;;
  *)
    echo "사용법: $0 open | table <파일>" >&2
    exit 2
    ;;
esac
