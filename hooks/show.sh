#!/usr/bin/env bash
# 지난 릴리스의 요약을 조회한다. 세션 시작 화면에서 생략된 변경을 사용자가 직접 확인하는 수단이다. 사용법은 --help.
#
# **세션 시작 화면의 표시 기준을 적용하지 않는다.** 화면에서 생략된 변경(weight 2 이상)을 찾는 용도다.
#
# 사용자가 직접 실행하는 명령이므로 훅과 달리 실패한 이유를 출력한다.

set -u

# 캐시를 우선한다. 플러그인에 포함된 data/ 는 설치 · 업데이트 시점의 사본이라 최신이 아닐 수 있다. 다만 캐시에는 최신
# 릴리스 일부만 있으므로(update-cache.sh 의 KEEP) 캐시에 없는 릴리스는 그 사본에서 보충한다.
CACHE="${RELEASE_HERALD_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/release-herald/summaries.json}"
STATE="${RELEASE_HERALD_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/release-herald/notified}"
FALLBACK="${0%/*}/../data/summaries.json"
# 용어의 다른 표기. 요약은 `hook` 으로 적으므로 `훅` 으로 검색해도 찾을 수 있게 한다.
TERMS="${0%/*}/../data/terms.json"
# 목록에 표시할 릴리스 수. --help 의 문구와 test-show.sh 에도 같은 값이 있다.
LIST_MAX=10

usage() {
  cat <<'USAGE'
지난 Claude Code 릴리스 요약을 조회합니다.

  /release-herald:show                     릴리스 목록 (최신 10개 — 이전 릴리스는 찾기나 버전으로 조회합니다)
  /release-herald:show 260                 한 릴리스 (v2.1.260 · 2.1.260 · 260 모두 가능)
  /release-herald:show 257..263            여러 릴리스 (양끝 포함)
  /release-herald:show --find 권한 확인    모든 낱말을 포함한 변경을 최신순으로 표시 (요약과 원문, 대소문자 무시)
  /release-herald:show --area hooks        해당 영역의 변경을 최신순으로 표시

  --find 와 --area 를 함께 지정하면 두 조건을 모두 충족하는 변경만, 버전을 지정하면 그 범위에서만 찾습니다.

옵션
  --all   알림에서 제외된 변경도 함께 표시
  --en    원문(영어)도 함께 표시 — 요약에서 생략된 옵션 이름을 확인할 때
USAGE
}

command -v jq >/dev/null 2>&1 || { echo "jq 가 필요합니다." >&2; exit 1; }

ALL=false
EN=false
TARGET=""
FIND=""
AREA=""
# 찾을 낱말이 `--resume` 같은 옵션 이름일 수 있으므로 다음 인자를 그대로 값으로 받는다. --area 에 잘못 들어온 옵션은
# 아래의 영역 확인에서 거부된다. 공백만 있는 값도 누락으로 처리한다. 낱말이 0개면 모든 항목이 일치한다.
need_value() { [ $# -ge 2 ] && [ -n "${2//[[:space:]]/}" ] && return 0; echo "$1 에는 값이 필요합니다." >&2; exit 2; }
while [ $# -gt 0 ]; do
  a="$1"
  case "$a" in
    --all)     ALL=true ;;
    --en)      EN=true ;;
    --find)    need_value "$@"; FIND="$2"; shift ;;
    --area)    need_value "$@"; AREA="$2"; shift ;;
    -h|--help) usage; exit 0 ;;
    -*)        echo "지원하지 않는 옵션입니다: $a" >&2; usage >&2; exit 2 ;;
    # 버전을 둘 이상 지정하면 앞의 버전이 무시되므로 오류로 처리한다. 범위는 `..` 로 지정한다.
    *)         [ -n "$TARGET" ] && { echo "버전은 하나만 지정합니다. 여러 릴리스는 257..263 형식으로 지정합니다." >&2; exit 2; }
               TARGET="$a" ;;
  esac
  shift
done

# 손상된 캐시를 사용하면 사본에 있는 릴리스도 찾지 못하거나 jq 오류로 끝나므로 읽을 수 있고 형식이 맞는 파일만 사용한다.
usable() { [ -r "$1" ] && jq -e '.releases | type == "array"' "$1" >/dev/null 2>&1; }
SOURCES=()
usable "$CACHE" && SOURCES+=("$CACHE")
usable "$FALLBACK" && SOURCES+=("$FALLBACK")

case ${#SOURCES[@]} in
  2)
    # 같은 버전은 캐시의 것을 사용한다. 플러그인을 업데이트한 직후에는 사본에 더 최신인 릴리스가 있을 수 있어 캐시 뒤에
    # 이어 붙이기만 하면 최신순이 유지되지 않는다. 생성 측과 같은 키(날짜, 버전의 정수 배열)로 다시 정렬하며 아래의 범위
    # 선택이 이 순서를 사용한다.
    DATA="$(mktemp)"
    trap 'rm -f "$DATA"' EXIT
    jq -s '
      .[0] + {releases: (
        ([.[0].releases[].version]) as $have
        | (.[0].releases + [.[1].releases[] | select(.version as $v | $have | index($v) | not)])
        | sort_by([.date, (.version | [scan("[0-9]+") | tonumber])]) | reverse )}
    ' "$CACHE" "$FALLBACK" > "$DATA" ;;
  1)
    DATA="${SOURCES[0]}" ;;
  *)
    echo "요약을 읽지 못했습니다. 잠시 후 새 세션을 시작하면 다시 내려받습니다." >&2
    if [ -n "${RELEASE_HERALD_DEBUG:-}" ]; then
      echo "  캐시: $CACHE" >&2
      echo "  내려받기: ${0%/*}/update-cache.sh --force" >&2
    fi
    exit 1 ;;
esac

# **통지 기록은 화면에 표시되었다는 뜻이 아니다.** 미통지 릴리스를 함께 알릴 때 다른 버전에 `weight 1` 항목이 있으면
# `weight 1` 항목이 없는 릴리스는 화면에 나오지 않는다. 그래서 목록에는 "마지막으로 알린 버전" 으로만 표시한다.
LAST=""
[ -r "$STATE" ] && read -r LAST < "$STATE"
LAST="${LAST//[[:space:]]/}"

# 버전 해석과 범위 선택. 확인 · 찾기 · 출력이 같은 규칙을 사용한다.
# 배열이 최신순이므로 버전의 대소를 비교하지 않고 인덱스로 선택한다. 이유는 session-start.sh 의 주석에 있다.
# shellcheck disable=SC2016  # jq 프로그램이라 \$ 는 jq 변수다
JQ_DEFS='
  def ver_is($q): .version == $q or .version == ("v" + $q) or (.version | endswith("." + $q));
  def idx($q): . as $r | [range(0; length) | select($r[.] | ver_is($q))] | first;
  def pick($from; $to):
    if $from == "" then .[]
    else idx($from) as $a | idx($to) as $b | .[([$a, $b] | min) : ([$a, $b] | max) + 1][] end;
  def pad: (. + "           ")[0:11];
'

# ── 목록 ────────────────────────────────────────────────────────────
if [ -z "$TARGET" ] && [ -z "$FIND" ] && [ -z "$AREA" ]; then
  # 최신 릴리스가 화면에서 밀려나지 않도록 LIST_MAX 개만 표시하고 나머지는 찾기와 버전 조회로 안내한다.
  jq -r --arg last "$LAST" --argjson max "$LIST_MAX" "$JQ_DEFS"'
    # 안내 명령에 쓸 짧은 버전. 끝자리가 더 최신인 다른 릴리스와 같으면(마이너 버전이 바뀐 뒤) 조회가 그 릴리스를
    # 선택하므로 v 를 뺀 전체 버전을 사용한다.
    def short($i): (.[$i].version | split(".")[-1]) as $t
      | if idx($t) == $i then $t else (.[$i].version | ltrimstr("v")) end;
    .releases as $r
    | ($r[0:$max]) as $shown
    | ($r[$max:]) as $hidden
    | (if ($hidden | length) == 0 then "릴리스 \($r|length)개 · 최신순"
       else "릴리스 \($r|length)개 중 최신 \($shown|length)개 · 최신순" end),
      "",
      ( $shown[]
        | ([.items[] | select(.impact == "user")] | length) as $u
        | ([.items[] | select(.impact == "user" and .weight == 1)] | length) as $w
        | "  " + (.version | pad)
          + .date
          + "   주요 \($w) / 전체 \($u)"
          + (if .version == $last then "   ← 마지막으로 알린 버전" else "" end)
      ),
      ( if ($hidden | length) == 0 then empty
        else "",
             "  이전 릴리스 \($hidden|length)개는 생략했습니다 · 찾기: /release-herald:show --find 낱말 · 한 릴리스: /release-herald:show \($r | short($max))",
             # 마지막으로 알린 버전이 생략된 구간에 있으면 목록에 표시되지 않으므로 별도로 알린다.
             ( [$hidden[] | select(.version == $last)] | first
               | if . == null then empty
                 else "  마지막으로 알린 버전(\(.version))은 생략된 구간에 있습니다" end )
        end ),
      "",
      "  주요: 세션 시작 화면에서 알리는 변경 · 전체: 사용자에게 의미 있는 변경 전부",
      # 릴리스가 0개면 안내할 버전이 없다. 이 줄을 출력하면 jq 가 오류로 끝난다.
      ( if ($r | length) == 0 then empty
        elif ($hidden | length) > 0 then "  상세 조회: /release-herald:show \($r | short(0))"
        else "  상세 조회: /release-herald:show \($r | short(0)) · 찾기: /release-herald:show --find 낱말" end )
  ' "$DATA"
  exit 0
fi

# ── 대상 확정 ───────────────────────────────────────────────────────
# 버전을 지정하지 않으면 FROM 이 비어 있고 pick 이 전체 범위를 반환한다.
case "$TARGET" in
  *..*) FROM="${TARGET%%..*}"; TO="${TARGET##*..}" ;;
  *)    FROM="$TARGET";        TO="$TARGET" ;;
esac

if [ -n "$FROM" ]; then
  MISSING="$(jq -r --arg from "$FROM" --arg to "$TO" "$JQ_DEFS"'
    .releases as $r | [$from, $to] | unique[] | select(. as $q | $r | idx($q) == null)
  ' "$DATA" | head -1)"
  if [ -n "$MISSING" ]; then
    echo "'$MISSING' 에 해당하는 릴리스 요약이 없습니다. 목록은 /release-herald:show 로 확인합니다." >&2
    exit 1
  fi
fi

# ── 찾기 ────────────────────────────────────────────────────────────
# 변경 시점을 찾는 용도이므로 주요 변경과 그 밖의 변경으로 나누지 않고 항목마다 버전을 붙여 한 줄로 출력한다.
if [ -n "$FIND" ] || [ -n "$AREA" ]; then
  # 없는 영역을 먼저 거부한다. 잘못 입력한 영역의 결과가 0건이면 그 영역에 변경이 없었던 것과 구분되지 않는다.
  if [ -n "$AREA" ]; then
    AREAS="$(jq -r '[.releases[].items[].area[]?] | unique[]' "$DATA")"
    if ! grep -qxF -- "$AREA" <<<"$AREAS"; then
      echo "'$AREA' 영역이 없습니다." >&2
      echo "  사용 가능한 영역: $(paste -sd' ' - <<<"$AREAS")" >&2
      exit 2
    fi
  fi
  # 용어표를 읽지 못해도 찾기는 계속한다. 이 경우 한글 표기로 영어 용어를 찾을 수 없다. 미정 용어는 요약에도 적용되지 않으므로 제외한다.
  ALIASES="$(jq -c '[.terms[] | select(.undecided | not) | .term as $t | (.ko + (.find // []))[] | select(type == "string" or .search != false)
    | {term: ($t | ascii_downcase), ko: (.text? // . | ascii_downcase)}]' "$TERMS" 2>/dev/null)"
  OUT="$(jq -r --argjson aliases "${ALIASES:-[]}" --arg from "$FROM" --arg to "$TO" --argjson all "$ALL" --argjson en "$EN" \
              --arg find "$FIND" --arg area "$AREA" "$JQ_DEFS"'
    # 공백이나 가운뎃점으로 나눈 낱말이 모두 포함된 항목을 찾는다. 순서와 인접 여부는 확인하지 않는다.
    # 용어표의 표기에 공백이 있으면(`하위 에이전트`) 전체가 한 낱말이므로 나누기 전에 그 공백을 다른 문자로 바꾼다.
    def words:
      reduce ($aliases[].ko | select(contains(" "))) as $k
        (ascii_downcase | gsub("[\\s·]+"; " "); split($k) | join($k | gsub(" "; "\u0000")))
      | split(" ") | map(select(length > 0) | gsub("\u0000"; " "));
    # 조사를 붙인 낱말(`훅을`)도 용어로 인식한다. 표기의 일부만 입력하면 인식하지 않는다.
    # 인식하면 `대화` 로 검색할 때 transcript 항목이 모두 나온다.
    # 영어 표기는 낱말 단위로 비교한다. mod 가 mode · model 과 일치하면 `모드` 의 검색 결과가 지나치게 많아진다.
    def matcher:
      . as $w
      | [$aliases[] | select(.ko as $k | $w | startswith($k) and (.[($k | length):] | test("^[가-힣]*$"))) | .term] | unique
      | {word: $w, terms: (if length > 0 then "(^|[^a-z])(" + join("|") + ")s?([^a-z]|$)" else null end)};
    ($find | words | map(matcher)) as $words
    | .releases | pick($from; $to)
    | . as $rel
    | .items[]
    | select($all or .impact == "user")
    | select($area == "" or ((.area // []) | index($area)))
    # 용어 안의 백틱 · 따옴표(`deny` 규칙)가 검색을 방해하지 않도록 이를 제거한 요약도 함께 비교한다.
    | ((.ko + " " + .en + " " + (.ko | gsub("[`\"]"; ""))) | ascii_downcase) as $text
    | select(all($words[]; . as $q | $text | contains($q.word) or ($q.terms != null and test($q.terms))))
    | "  " + ($rel.version | pad)
      + "[" + ((.area // ["영역 없음"]) | join(","))
      + (if .impact == "internal" then " · 알림 제외" else "" end) + "] "
      + .ko + (if $en then "\n" + (" " * 13) + .en else "" end)
  ' "$DATA")"
  if [ -z "$OUT" ]; then
    echo "조건에 해당하는 변경이 없습니다${FIND:+ (낱말: $FIND)}${AREA:+ (영역: $AREA)}." >&2
    $ALL || echo "  알림에서 제외된 변경도 찾으려면 --all 옵션을 추가합니다." >&2
    exit 1
  fi
  printf '%s\n' "$OUT"
  exit 0
fi

jq -r --arg from "$FROM" --arg to "$TO" --argjson all "$ALL" --argjson en "$EN" "$JQ_DEFS"'

  def line($it; $tag):
    "   · " + $tag + $it.ko + (if $en then "\n       " + $it.en else "" end);

  .releases | pick($from; $to)
  | . as $rel
  | ( [ "\($rel.version) · \($rel.date)", "\($rel.url)", "" ]

      + ( [$rel.items[] | select(.impact == "user" and .weight == 1)] as $w1
          | if ($w1 | length) == 0
            then [ "  주요 변경 없음" ]
            else [ "  주요 변경" ] + [ $w1[] | line(.; "") ]
            end )
      + [ "" ]

      + ( [$rel.items[] | select(.impact == "user" and .weight != 1)]
          | sort_by(.weight) as $rest
          | if ($rest | length) == 0 then []
            else [ "  그 밖의 변경" ]
                 + [ $rest[] | line(.; "") ] + [ "" ]
            end )

      + ( if $all then
            ( [$rel.items[] | select(.impact == "internal")] | sort_by(.weight) as $int
              | if ($int | length) == 0 then []
                else [ "  알림에서 제외된 변경" ]
                     + [ $int[] | line(.; "") ] + [ "" ]
                end )
          else [] end )
    )[]
' "$DATA"
