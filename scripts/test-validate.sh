#!/usr/bin/env bash
# build.py 검증 회귀 테스트 — 영역(area) 필드의 계약과, 병합이 계약 위반을 릴리스 단위로 거르는지를 밟는다.
#
# **검증기는 jsonschema 없이 스키마를 직접 읽는 손구현이다** — 스키마에 제약을 적어도 검증기가
# 그 키워드를 모르면 조용히 통과한다. 그래서 스키마가 아니라 검증기의 실제 판정을 본다.
#
#   사용법: ./scripts/test-validate.sh
#   전제:   python3 · jq · data/summaries.json (fixture 원본)

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"

PASS=0; FAIL=0
chk() { # chk <이름> <실제> <기대>
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  ✓ %s\n' "$1"
  else FAIL=$((FAIL+1)); printf '  ✗ %s — 기대=%s 실제=%s\n' "$1" "$3" "$2"; fi
}

# 실제 데이터의 첫 항목에 area 를 넣어 검증 결과의 오류 수를 낸다.
# 기존 데이터를 쓰는 것은 다른 필드가 이미 계약을 지키고 있어, 걸리는 것이 area 뿐이기 때문이다.
errs() { # errs <area JSON | __none__>
  python3 - "$HERE" "$1" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
import build
data = json.loads((build.ROOT / "data/summaries.json").read_text(encoding="utf-8"))
item = next(r for r in data["releases"] if r["items"])["items"][0]
if sys.argv[2] != "__none__":
    item["area"] = json.loads(sys.argv[2])
print(len(build.validate_data(data)))
PY
}

echo "── 영역 필드 ──"
chk "영역이 없어도 통과(선택 필드)"     "$(errs __none__)"                    "0"
chk "영역 하나"                         "$(errs '["hooks"]')"                 "0"
chk "둘은 거부(둘째 영역은 아직 열지 않음)" "$(errs '["permissions","hooks"]')"   "1"
chk "목록에 없는 값은 거부"             "$(errs '["security"]')"              "1"
chk "빈 배열은 거부"                    "$(errs '[]')"                        "1"
chk "배열이 아니면 거부"                "$(errs '"hooks"')"                   "1"

echo "── 병합 — 계약 위반은 그 릴리스만 거부한다 ──"
# 최신 두 릴리스를 판정 대기로 되돌려 다시 병합한다. 하나에만 80자를 넘는 ko 를 넣는다 — 판정
# (classify.md)은 영역을 내지 않으므로 병합에 실제로 올 수 있는 위반이 이것이다.
# 합친 전체를 한 번에 검증하면 멀쩡한 쪽까지 함께 막히던 형태가 이 경로다.
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
python3 - "$HERE" "$TMP" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
import build
tmp = sys.argv[2]
data = json.loads((build.ROOT / "data/summaries.json").read_text(encoding="utf-8"))
withitems = [r for r in data["releases"] if r["items"]][:2]
good, bad = json.loads(json.dumps(withitems[0])), json.loads(json.dumps(withitems[1]))
bad["items"][0]["ko"] = "가" * 81
data["releases"] = [r for r in data["releases"] if r["version"] not in (good["version"], bad["version"])]
open(f"{tmp}/summaries.json", "w").write(json.dumps(data, ensure_ascii=False))
pend = [build.judge_input(r) for r in (good, bad)]
open(f"{tmp}/pending.json", "w").write(json.dumps({"releases": pend}, ensure_ascii=False))
import os; os.makedirs(f"{tmp}/judged")
for r in (good, bad):
    items = [{"n": n} | {k: i[k] for k in ("impact", "weight", "ko")} for n, i in enumerate(r["items"], 1)]
    open(f"{tmp}/judged/{r['version']}.json", "w").write(json.dumps({"version": r["version"], "items": items}, ensure_ascii=False))
open(f"{tmp}/names", "w").write(f"{good['version']} {bad['version']}")
PY
read -r GOOD BAD < "$TMP/names"
OUT="$(python3 "$HERE/build.py" merge --pending "$TMP/pending.json" --judged-dir "$TMP/judged" --summaries "$TMP/summaries.json" 2>&1)"
chk "멀쩡한 릴리스는 들어감"            "$(jq --arg v "$GOOD" '[.releases[].version] | index($v) != null' "$TMP/summaries.json")" "true"
chk "위반한 릴리스는 빠짐"              "$(jq --arg v "$BAD" '[.releases[].version] | index($v) != null' "$TMP/summaries.json")" "false"
chk "위반은 사유와 함께 보고됨"         "$(printf '%s' "$OUT" | grep -c "거부: $BAD: 계약 위반")" "1"
chk "병합 결과가 계약을 지킴"           "$(python3 "$HERE/build.py" validate "$TMP/summaries.json" >/dev/null 2>&1 && echo y || echo n)" "y"

echo "── 병합 — 번호로 원문에 붙인다 ──"
# 판정기가 낼 수 있는 어긋남을 하나씩 만든다. 원문을 잘못 옮겨 적은 판정도 원문에 닿지 않아야 한다(v2.1.347).
N="$TMP/num"; mkdir -p "$N/judged"
cat > "$N/pending.json" <<'JSON'
{"releases": [{"version": "v9.0.1", "date": "2026-12-16", "url": "https://example.com/v9.0.1", "items": [
  {"n": 1, "kind": "fixed", "en": "Fixed `--alpha` and `--gamma` after you sent a message"},
  {"n": 2, "kind": "added", "en": "Added `--beta` to `/compact` and `tool --gamma`, `-p`, `/cd`"},
  {"n": 3, "kind": "other", "en": "Plain item after a compaction or cd"}]}]}
JSON
# shellcheck disable=SC2016  # 백틱은 요약에 실제로 쓰는 글자다
OK='{version: "v9.0.1", items: [{n: 1, impact: "user", weight: 1, ko: "`--alpha` 수정"}, {n: 2, impact: "user", weight: 2, ko: "`--beta` 추가"}, {n: 3, impact: "internal", weight: 3, ko: "나머지"}]}'
merge_n() { python3 "$HERE/build.py" merge --pending "$N/pending.json" --judged-dir "$N/judged" --summaries "$N/summaries.json" 2>&1; }
num() { # num <정상 판정을 어긋나게 하는 jq 식> — 병합 출력을 낸다
  echo '{"schema": 1, "generated": "2026-01-01T00:00:00Z", "releases": []}' > "$N/summaries.json"
  jq -n "$OK | $1" > "$N/judged/v9.0.1.json"
  merge_n
}
merged() { jq -r "[.releases[0].items[]? | $1] | join(\",\")" "$N/summaries.json"; }
refused() { # refused <이름> <jq 식> <사유>
  chk "$1" "$(num "$2" | grep -cF "거부: v9.0.1: $3")$(jq '.releases | length' "$N/summaries.json")" "10"
}
accepted() { # accepted <이름> <jq 식>
  num "$2" >/dev/null
  chk "$1" "$(jq '.releases | length' "$N/summaries.json")" "1"
}
SRC_EN="$(jq -r '[.releases[0].items[].en] | join(",")' "$N/pending.json")"
num . >/dev/null
chk "원문과 종류는 입력에서 옴"         "$(merged .en)|$(merged .kind)" "$SRC_EN|fixed,added,other"
chk "번호는 데이터에 남지 않음"         "$(jq -c '.releases[0].items[0] | keys' "$N/summaries.json")" '["en","impact","kind","ko","weight"]'
cp "$N/pending.json" "$N/orig-pending.json"
jq '.releases[0].items[0].en |= "[VSCode] " + . | .releases[0].items[1].en |= "[Remote Control] " + .' "$N/orig-pending.json" > "$N/pending.json"
num . >/dev/null
chk "터미널 밖의 머리말은 판정과 무관하게 숨김" "$(merged '"\(.impact)\(.weight)"')" 'internal1,user2,internal3'
refused "머리말이 있어도 빠진 표시 여부는 거부" 'del(.items[0].impact)'         '계약 위반'
cp "$N/orig-pending.json" "$N/pending.json"
num '.items |= reverse' >/dev/null
# shellcheck disable=SC2016  # 백틱은 요약에 실제로 쓰는 글자다
chk "순서를 바꿔 답해도 제자리"         "$(merged .ko)" '`--alpha` 수정,`--beta` 추가,나머지'
# shellcheck disable=SC2016  # 백틱은 요약에 실제로 쓰는 글자다
num '.items[0].en = "Fixed `--alpha`" | .items[0].kind = "added"' >/dev/null
chk "원문을 잘못 옮겨 적어도 원문 그대로" "$(merged .en)|$(merged .kind)" "$SRC_EN|fixed,added,other"
# shellcheck disable=SC2016  # 백틱은 요약에 실제로 쓰는 글자다
accepted "어디에도 없는 식별자는 받음" '.items[0].ko = "`--alpha|-a` 수정"'
# 3번 원문에는 백틱 없는 "item" 이 있다 — 우연히 겹친 글자로 릴리스를 버리지 않는다.
# shellcheck disable=SC2016  # 백틱은 요약에 실제로 쓰는 글자다
accepted "우연히 겹친 글자와 대소문자 차이는 받음" '.items[0].ko = "`item` 과 `--ALPHA` 수정"'
refused "빠진 번호는 거부"              'del(.items[1])'                       '번호가 다름 (빠짐 2 ·'
refused "묻지 않은 번호는 거부"         '.items[2].n = 4'                      '번호가 다름 (빠짐 3 · 묻지 않음 4 ·'
refused "같은 번호 두 번은 거부"        '.items += [.items[0]]'                '번호가 다름 (빠짐 없음 · 묻지 않음 없음 · 두 번 1)'
refused "문자열 번호는 거부"            '.items[0].n = "1"'                    '판정이 번호 붙은 객체 배열이 아님'
refused "배열이 아니면 거부"            '.items = null'                        '판정이 번호 붙은 객체 배열이 아님'
refused "빠진 값은 거부"                'del(.items[0].weight)'                '계약 위반'
refused "다른 버전의 판정은 거부"       '.version = "v9.0.2"'                  '버전이 다름'
# shellcheck disable=SC2016  # jq 변수와 백틱이다
SWAP='.items[0].ko as $a | .items[0].ko = .items[1].ko | .items[1].ko = $a'
refused "서로 바뀐 요약은 거부"         "$SWAP"                                '다른 항목의 요약이 붙은 것으로 보임 (1, 2번)'
refused "한쪽에만 식별자가 있어도 거부" '.items[2].ko = .items[1].ko'          '다른 항목의 요약이 붙은 것으로 보임 (3번)'
# 2번 원문의 `/compact` 와 같은 글자지만 3번 원문의 compaction 을 풀어 적은 것이다(v2.1.348).
# shellcheck disable=SC2016  # 백틱은 요약에 실제로 쓰는 글자다
accepted "원문의 낱말을 명령으로 풀어 적어도 받음" '.items[2].ko = "`/compact` 뒤 나머지"'
# shellcheck disable=SC2016  # 백틱은 요약에 실제로 쓰는 글자다
accepted "원문의 옵션에 명령 이름을 붙여 적어도 받음" '.items[0].ko = "`tool --gamma` 수정"'
# shellcheck disable=SC2016  # 백틱은 요약에 실제로 쓰는 글자다
accepted "원문의 짧은 낱말을 명령으로 적어도 받음" '.items[2].ko = "`/cd` 뒤 나머지"'
# shellcheck disable=SC2016  # 백틱은 요약에 실제로 쓰는 글자다
refused "짧은 옵션이 낱말 속 글자와 겹쳐도 거부" '.items[2].ko = "`-p` 수정"'  '다른 항목의 요약이 붙은 것으로 보임 (3번)'
# jq 는 중복 키를 만들 수 없으므로 판정 파일의 문자열을 직접 수정한다.
dup() { # dup <찾을 문자열> <바꿀 문자열> — 병합한 릴리스 수를 출력한다
  num '.new_terms = [{en: "e", ko: "k"}]' >/dev/null
  echo '{"schema": 1, "generated": "2026-01-01T00:00:00Z", "releases": []}' > "$N/summaries.json"
  python3 -c 'import sys, pathlib; p = pathlib.Path(sys.argv[1]); s = p.read_text(); assert sys.argv[2] in s; p.write_text(s.replace(sys.argv[2], sys.argv[3], 1))' "$N/judged/v9.0.1.json" "$1" "$2"
  merge_n >/dev/null; jq '.releases | length' "$N/summaries.json"
}
chk "새 용어의 중복 키는 허용하고 판정의 중복 키는 거부" "$(dup '"ko": "k"' '"ko": "k", "ko": "j"')$(dup '"weight": 1' '"weight": 1, "weight": 2')" "10"
rm -f "$N/judged/v9.0.1.json"
chk "판정 파일이 없으면 사유를 냄"      "$(merge_n | grep -c '거부: v9.0.1: 판정이 없음')" "1"

echo "── 조각 — 큰 릴리스를 판정 입력 여럿으로 나눈다 ──"
# 경계 입력은 CHUNK_SIZE(40)와 CHUNK_SIZE+1 이다 — 상한을 바꾸면 같이 옮긴다. 조각을 잇는 쪽은
# classify-all.sh 라 그 테스트가 갖는다.
CH="$TMP/chunk"; mkdir -p "$CH"
python3 - "$CH" <<'PY'
import json, sys
ch = sys.argv[1]
def rel(v, n):
    return {"version": v, "date": "2026-11-16", "url": f"https://example.com/{v}",
            "items": [{"kind": "fixed", "en": f"Fixed {v} item {i}"} for i in range(n)]}
ext = {"releases": [rel("v9.0.367", 367), rel("v9.0.41", 41), rel("v9.0.40", 40)]}
open(f"{ch}/extracted.json", "w").write(json.dumps(ext))
open(f"{ch}/summaries.json", "w").write(json.dumps({"releases": []}))
PY
python3 "$HERE/build.py" pending --extracted "$CH/extracted.json" --summaries "$CH/summaries.json" \
  --out "$CH/pending.json" --split-dir "$CH/pending" >/dev/null
count() { find "$CH/pending" -name "$1" | wc -l | tr -d ' '; }
chk "상한 이하는 통짜 파일 하나"        "$(count 'v9.0.40.json')" "1"
chk "상한을 넘으면 조각으로 나뉨(41→2)"  "$(count 'v9.0.41@*.json')" "2"
chk "367항목은 조각 10개"               "$(count 'v9.0.367@*.json')" "10"
chk "조각 하나는 상한을 넘지 않음"       "$(jq -s 'map(.items | length) | max' "$CH"/pending/*.json)" "40"
chk "조각 이름 정렬이 항목 순서"         "$(jq -r '.items[0] | "\(.n) \(.en)"' "$(find "$CH/pending" -name 'v9.0.367@*.json' | sort | tail -1)")" "361 Fixed v9.0.367 item 360"
chk "조각에도 릴리스 필드가 그대로"      "$(jq -r '.url' "$CH/pending/v9.0.41@002.json")" "https://example.com/v9.0.41"

echo
echo "통과 $PASS · 실패 $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
