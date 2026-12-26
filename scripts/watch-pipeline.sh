#!/usr/bin/env bash
# 요약 파이프라인 감시 — 요약 생성이 중단되면 오너에게 이슈로 알린다.
#
# 생성이 중단되어도 사용자 화면에는 오류가 표시되지 않아 새 릴리스가 없는 것과 구분되지 않는다. 원본(atom)에는 최근
# 릴리스 10개만 있으므로 중단이 길어지면 그 사이의 릴리스를 다시 받을 수 없다.
#
# 감지하는 장애는 두 가지다.
#   failure  요약 job 이 성공으로 끝나지 않았다 (실패·취소·시간 초과)
#   stale    요약이 반영되지 않았다(요약 job 의 결과와 관계없이 확인한다). 게시된 지 STALE_DAYS 일 이상 WINDOW_DAYS 일 미만인 릴리스가 요약에 없다
# 예약 실행 자체가 중단되면 이 스크립트도 실행되지 않으므로 감지할 수 없다.
#
# 이슈는 경보 라벨이 있는 열린 이슈 하나만 사용한다.
#   장애가 있고 열린 이슈가 없으면 오너를 멘션하여 생성한다. 열린 이슈가 있으면 장애의 종류가 바뀔 때만 댓글을 작성한다
#   장애가 없고 열린 이슈가 있으면 복구 댓글을 작성하고 닫는다
# 3시간마다 같은 경보를 댓글로 작성하면 알림이 지나치게 많아진다.
#
#   사용법: RESULT=<success|failure|cancelled> scripts/watch-pipeline.sh
#   환경:   GH_TOKEN(issues: write) · REPO · OWNER · RUN_URL
#           STALE_DAYS(기본 3) · WINDOW_DAYS(기본 9) · SUMMARIES · UPSTREAM · NOW(테스트용 epoch)

set -u

RESULT="${RESULT:?RESULT 를 지정해야 한다}"
REPO="${REPO:?REPO 를 지정해야 한다}"
OWNER="${OWNER:?OWNER 를 지정해야 한다}"
RUN_URL="${RUN_URL:-}"
STALE_DAYS="${STALE_DAYS:-3}"
WINDOW_DAYS="${WINDOW_DAYS:-9}"
SUMMARIES="${SUMMARIES:-data/summaries.json}"
UPSTREAM="${UPSTREAM:-anthropics/claude-code}"
NOW="${NOW:-$(date +%s)}"
LABEL="pipeline-alert"
TITLE="요약 파이프라인 경보"

# 이슈를 읽고 쓰는 gh 호출이 실패하면 이번 실행도 실패로 끝낸다. 조회 실패를 "열린 이슈 없음" 으로 처리하면 같은 경보의
# 이슈가 중복되고, 쓰기 실패를 무시하면 경보를 보내지 못했는데도 job 이 성공으로 표시된다.
must() { "$@" || { echo "gh 호출 실패 — 이번 실행은 실패로 끝낸다: $1 $2 $3" >&2; exit 1; }; }

kinds=()
detail=""

if [ "$RESULT" != "success" ]; then
  kinds+=("failure")
  detail+="- 요약 job 이 \`$RESULT\` 로 끝났습니다${RUN_URL:+ — $RUN_URL}"$'\n'
fi

# 게시된 지 WINDOW_DAYS 일이 지난 릴리스는 원본 피드에서 빠져 다시 받을 수 없으므로 경보에서 제외한다.
# 릴리스 조회가 실패하면 반영 여부를 알 수 없으므로 stale 은 판정하지 않는다.
if releases=$(gh api "repos/$UPSTREAM/releases?per_page=30" \
      --jq '.[] | select(.draft | not) | "\(.tag_name) \(.published_at)"' 2>/dev/null); then
  missing=$(printf '%s\n' "$releases" | jq -R -r -s \
      --slurpfile s "$SUMMARIES" --argjson now "$NOW" \
      --argjson stale "$STALE_DAYS" --argjson window "$WINDOW_DAYS" '
    ([$s[0].releases[].version]) as $have
    | split("\n") | map(select(length > 0) | split(" "))
    | map({tag: .[0], age: (($now - (.[1] | fromdateiso8601)) / 86400)})
    | map(select(.age >= $stale and .age < $window and (.tag as $t | $have | index($t) | not)))
    | .[] | "- 요약에 없는 릴리스: \(.tag) (게시 \(.age | floor)일 경과)"')
  if [ -n "$missing" ]; then
    kinds+=("stale")
    detail+="$missing"$'\n'
  fi
else
  echo "원본 저장소의 릴리스 조회 실패 — 반영 지연은 이번 실행에서 판정하지 않는다" >&2
fi

open=$(must gh issue list --repo "$REPO" --label "$LABEL" --state open --json number --jq '.[0].number // empty') || exit 1

if [ "${#kinds[@]}" -eq 0 ]; then
  if [ -n "$open" ]; then
    must gh issue comment "$open" --repo "$REPO" --body "복구되었습니다${RUN_URL:+ — $RUN_URL}"
    must gh issue close "$open" --repo "$REPO"
    echo "경보 이슈 #$open 을 닫았다"
  fi
  exit 0
fi

# 다음 실행이 같은 경보인지 구분할 수 있도록 장애의 종류를 본문에 표시한다.
kind_key=$(IFS=,; echo "${kinds[*]}")
marker="<!-- watch:$kind_key -->"
body="$detail"$'\n'"$marker"

if [ -z "$open" ]; then
  # 라벨이 없으면 이슈 생성이 실패하므로 먼저 생성한다.
  must gh label create "$LABEL" --repo "$REPO" --color B60205 --force >/dev/null
  must gh issue create --repo "$REPO" --title "$TITLE" --label "$LABEL" --assignee "$OWNER" \
    --body "@$OWNER 요약 파이프라인이 중단된 것으로 보입니다. 원본 피드에는 약 ${WINDOW_DAYS}일분의 릴리스만 포함되므로, 이 기간 안에 수정해야 누락된 릴리스가 자동으로 처리됩니다."$'\n\n'"$body"
  exit 0
fi

# 열린 이슈의 마지막 표시와 같으면 이미 알린 경보다.
last=$(must gh issue view "$open" --repo "$REPO" --json body,comments \
  --jq '[.body, (.comments[].body)] | map(capture("<!-- watch:(?<k>[a-z,]+) -->").k // empty) | last // ""') || exit 1
if [ "$last" != "$kind_key" ]; then
  must gh issue comment "$open" --repo "$REPO" --body "경보가 바뀌었습니다."$'\n\n'"$body"
fi
