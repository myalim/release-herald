#!/usr/bin/env bash
# 새 용어 확인 PR 을 관리한다. 표기가 갈린 용어를 용어표에 추가하는 PR 을 하나만 유지한다.
#
#   scripts/propose-terms.sh ask <파일>     표기가 갈린 용어를 모델의 입력으로 저장한다. 없으면 파일을 만들지 않는다
#   scripts/propose-terms.sh open [파일]    표기가 갈린 용어가 있으면 PR 을 생성하거나 열린 PR 에 추가하고, 추가한 용어의 권장안을
#                                           코멘트로 남긴다. 파일은 모델의 답이며 없어도 된다
#   scripts/propose-terms.sh table <파일>   열린 PR 의 용어표를 저장한다. PR 이 없거나 용어표에 오류가 있으면 파일을 만들지 않는다
#
#   전제: gh 인증(GH_TOKEN) · origin 에 push 할 권한 · 요약과 기록을 origin 에 push 한 뒤의 체크아웃
#
# 추가할 용어는 new_terms.py 가 결정한다. 오너가 PR 에서 수정한 행은 변경하지 않는다. 공개 저장소이므로 PR 의 댓글은 읽지 않는다.
# 모델은 이 스크립트가 아니라 advise-terms.sh 가 호출한다. 모델을 호출하는 단계에 GitHub 토큰을 주지 않기 위해서다.

set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BRANCH='bot/new-terms'
# release-please 는 chore 커밋만으로는 새 버전을 배포하지 않는다. 용어표는 플러그인 업데이트로만 사용자에게 전달되므로 chore 로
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

# 용어를 추가할 기준 커밋. 열린 PR 이 있으면 그 브랜치를 사용한다.
fetch_base() {
  base=HEAD
  [ -n "$number" ] || return 0
  git -C "$ROOT" fetch -q origin "$BRANCH"
  base=FETCH_HEAD
}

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
  ask)
    out="${2:?저장할 파일을 지정해야 합니다}"
    rm -f "$out"
    fetch_base
    git -C "$ROOT" show "$base:data/terms.json" > "$TMP/terms.json"
    python3 "$ROOT/scripts/new_terms.py" check "$TMP/terms.json"
    python3 "$ROOT/scripts/new_terms.py" ask --table "$TMP/terms.json" --out "$out"
    ;;
  open)
    fetch_base
    git -C "$ROOT" worktree add -q --detach "$TMP/tree" "$base"
    table="$TMP/tree/data/terms.json"
    # 오류가 있는 용어표에는 용어를 추가하지 않는다. 이 단계가 실패로 끝나야 오너에게 통지된다.
    python3 "$ROOT/scripts/new_terms.py" check "$table"
    python3 "$ROOT/scripts/new_terms.py" propose --table "$table" --body "$TMP/body.md" --comment "$TMP/comment.md" \
      ${2:+--advice "$2"} > "$TMP/warnings"
    skipped=0
    if [ -s "$TMP/warnings" ]; then cat "$TMP/warnings"; skipped=1; fi
    if git -C "$TMP/tree" diff --quiet; then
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
      pr="$number"
    else
      # 열린 PR 이 없으면 원격에 남은 브랜치는 merge 했거나 닫은 PR 의 브랜치이므로 덮어쓴다.
      git -C "$ROOT" push -q --force origin "$commit:refs/heads/$BRANCH"
      pr="$(gh pr create --head "$BRANCH" --base "${BASE_BRANCH:-main}" --title "$TITLE" --body-file "$TMP/body.md")"
      echo "$pr"
    fi
    # 추가한 용어는 다음 실행에서 다시 제안하지 않으므로 코멘트도 다시 작성되지 않는다. 실패하면 내용을 로그에 남기고 통지한다.
    gh pr comment "$pr" --body-file "$TMP/comment.md" || {
      cat "$TMP/comment.md"
      echo "::error::PR $pr 에 권장안 코멘트를 작성하지 못했다. 내용은 위 로그에 있다"
      exit 1
    }
    # 나머지 용어를 제안한 뒤 실패로 끝내 추가하지 못한 용어가 있음을 통지한다.
    exit "$skipped"
    ;;
  *)
    echo "사용법: $0 ask <파일> | open [파일] | table <파일>" >&2
    exit 2
    ;;
esac
