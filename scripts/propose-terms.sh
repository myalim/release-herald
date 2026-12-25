#!/usr/bin/env bash
# 새 용어 확인 PR — 표기가 갈린 용어를 용어표에 더하는 PR 을 하나만 열어 두고 거기 더한다.
#
#   scripts/propose-terms.sh open           갈린 용어가 있으면 PR 을 열거나 열린 PR 에 더한다
#   scripts/propose-terms.sh table <파일>   열린 PR 의 용어표를 받는다. PR 이 없거나 표가 틀리면 파일을 만들지 않는다
#
#   전제: gh 인증(GH_TOKEN) · origin 에 push 할 권한 · 요약과 기록이 origin 에 올라간 뒤의 체크아웃
#
# 무엇을 더할지는 new_terms.py 가 정한다. 오너가 PR 에서 고친 줄은 다시 쓰지 않는다.

set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BRANCH='bot/new-terms'
# release-please 는 fix 커밋이 있어야 새 버전을 낸다. 용어표는 플러그인 업데이트로만 사용자에게 가서, chore 로 넣으면
# 바뀐 요약을 예전 표기로 찾지 못한다.
TITLE='fix: 표기가 갈린 용어를 용어표에 추가'

# 포크에서도 같은 이름의 브랜치로 PR 을 열 수 있어 이 저장소의 브랜치만 본다.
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
    out="${2:?받을 파일을 주어야 합니다}"
    rm -f "$out"
    [ -n "$number" ] || exit 0
    git -C "$ROOT" fetch -q origin "$BRANCH"
    git -C "$ROOT" show FETCH_HEAD:data/terms.json > "$TMP/terms.json"
    if python3 "$ROOT/scripts/new_terms.py" check "$TMP/terms.json"; then
      cp "$TMP/terms.json" "$out"
      echo "PR $number 의 표기를 임시 기준으로 쓴다"
    else
      echo "::warning::PR $number 의 용어표가 틀려 main 의 용어표를 쓴다"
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
    # 오너가 고치다 틀린 표에 더 얹지 않는다. 여기서 실패로 끝나야 오너에게 알려진다.
    python3 "$ROOT/scripts/new_terms.py" check "$table"
    python3 "$ROOT/scripts/new_terms.py" propose --table "$table" --body "$TMP/body.md" > "$TMP/added"
    # 표에 더하지 못한 용어의 경고도 표준 출력으로 온다.
    grep '^::' "$TMP/added" || true
    if ! grep -qv '^::' "$TMP/added"; then
      echo '더할 용어가 없다'
      exit 0
    fi
    git -C "$TMP/tree" -c user.name='github-actions[bot]' \
      -c user.email='41898282+github-actions[bot]@users.noreply.github.com' commit -qam "$TITLE"
    # push 는 체크아웃에서 한다 — actions/checkout 이 인증을 그 저장소 경로에 걸어 두어 임시 작업 트리에는 닿지 않을 수 있다.
    commit="$(git -C "$TMP/tree" rev-parse HEAD)"
    if [ -n "$number" ]; then
      # 그 사이 오너가 push 했으면 거부된다 — 덮지 않고 다음 실행이 다시 더한다.
      git -C "$ROOT" push -q origin "$commit:refs/heads/$BRANCH"
      gh pr edit "$number" --body-file "$TMP/body.md"
    else
      # 열린 PR 이 없으면 남은 브랜치는 이미 merge 했거나 닫은 PR 의 것이다.
      git -C "$ROOT" push -q --force origin "$commit:refs/heads/$BRANCH"
      gh pr create --head "$BRANCH" --base "${BASE_BRANCH:-main}" --title "$TITLE" --body-file "$TMP/body.md"
    fi
    ;;
  *)
    echo "사용법: $0 open | table <파일>" >&2
    exit 2
    ;;
esac
