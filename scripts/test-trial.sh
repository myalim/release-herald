#!/usr/bin/env bash
# trial.py 회귀 테스트 — 판정 입력을 실제 판정과 같게 나누는지, 오답 · 잠정 · 받지 못한 판정을 구분하여 집계하는지 검사한다.
#
# 모의 판정기를 classify-all.sh 로 실행하여 조각의 이름과 결합 순서가 실제 판정과 일치하는지도 검사한다.
#
#   사용법: ./scripts/test-trial.sh
#   전제:   python3 · jq (네트워크·사용량 0)

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
TRIAL="$HERE/trial.py"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
chk() { # chk <이름> <실제> <기대>
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  ✓ %s\n' "$1"
  else FAIL=$((FAIL+1)); printf '  ✗ %s — 기대=%s 실제=%s\n' "$1" "$3" "$2"; fi
}
has() { grep -cF -- "$1" "$TMP/out"; }

# v9.0.2 는 조각 셋(40·40·10)으로 나뉘고 정답은 첫 조각과 셋째 조각에만 있다. v9.0.3 은 아직 판정되지 않은 버전이다.
python3 - "$TMP" <<'PY'
import json, sys
tmp = sys.argv[1]
def item(v, n): return {"kind": "fixed", "impact": "user", "weight": 2, "ko": "수정", "en": f"Fixed {v} item {n} | `x`"}
def rel(v, d, n): return {"version": v, "date": d, "url": f"https://example.com/{v}", "items": [item(v, i) for i in range(1, n + 1)]}
def dump(name, d): open(f"{tmp}/{name}", "w").write(json.dumps(d, ensure_ascii=False))
dump("summaries.json", {"schema": 1, "generated": "2026-01-01T00:00:00Z", "releases": [rel("v9.0.2", "2026-01-02", 90), rel("v9.0.1", "2026-01-01", 3)]})
new = rel("v9.0.3", "2026-01-03", 2)
new["items"] = [{"kind": i["kind"], "en": i["en"]} for i in new["items"]]
dump("extracted.json", {"releases": [new]})
def ans(v, n, w, **k): return {"version": v, "en": item(v, n)["en"], "weight": w, "lane": "major", "set": "tune", **k}
dump("answers.json", {"answers": [
    ans("v9.0.2", 1, 2), ans("v9.0.2", 85, 1), ans("v9.0.1", 1, 2, set="holdout"), ans("v9.0.1", 2, 1, set="holdout", tentative=True)]})
PY

# 모의 판정기. 모두 user·2 로 답하되 FLIP 의 원문은 internal·1 로 답하고 SILENT 의 버전에는 파일을 쓰지 않는다.
FAKE="$TMP/fake.sh"
cat > "$FAKE" <<'SH'
#!/bin/sh
case "$(basename "$1")" in "${SILENT:-none}"*) exit 0 ;; esac
jq --arg flip "${FLIP:-}" --arg ko "${KO:-수정}" '{version, items: (.items | map({n, impact: "user", weight: 2, ko: $ko}
  + if .en == $flip then {impact: "internal", weight: 1} else {} end))}' "$1" > "$2"
SH
chmod +x "$FAKE"

trial() { python3 "$TRIAL" --answers "$TMP/answers.json" --summaries "${SUMMARIES:-$TMP/summaries.json}" "$@" > "$TMP/out" 2>&1; echo $?; }
prepare() { rm -rf "$TMP/pending"; trial prepare --extracted "$TMP/extracted.json" --out-dir "$TMP/pending" "$@"; }
judge() { # judge <회차>
  for d in "$TMP/pending"/*/; do
    CLASSIFY_CMD="$FAKE" "$HERE/classify-all.sh" "${d%/}" "$TMP/one" >/dev/null 2>&1
    mkdir -p "$TMP/judged/run-$1"; cp "$TMP/one/"*.json "$TMP/judged/run-$1/" 2>/dev/null
  done
}
report() { trial report --pending-dir "$TMP/pending" --judged-dir "$TMP/judged" --runs "$1"; }
files() { (cd "$TMP/pending" && find . -name '*.json' | sort | tr '\n' ' '); }

echo "── 정답 목록 ──"
chk "저장소의 정답 목록이 데이터와 일치" "$(python3 "$TRIAL" check >/dev/null 2>&1; echo $?)" "0"
chk "올바른 목록은 통과"                   "$(trial check)" "0"
jq '.answers[0].en = "없는 원문" | .answers[1].lane = "x"' "$TMP/answers.json" > "$TMP/bad.json"
chk "잘못된 목록은 거부"                 "$(trial --answers "$TMP/bad.json" check)" "1"
chk "없는 원문과 알 수 없는 lane 을 출력"     "$(has '0개')$(has '알 수 없는 lane')" "11"

jq '.answers[0].set = "holdout"' "$TMP/answers.json" > "$TMP/bad.json"
chk "한 버전에 두 set 이 섞이면 거부"    "$(trial --answers "$TMP/bad.json" check)$(has '섞임')" "11"

echo "── 판정 입력 ──"
chk "정답이 있는 조각만"                   "$(prepare --versions answers)$(files)" "0./v9.0.1/v9.0.1.json ./v9.0.2/v9.0.2@001.json ./v9.0.2/v9.0.2@003.json "
chk "버전 전체"                          "$(prepare --versions 'v9.0.2' --scope all)$(files)" "0./v9.0.2/v9.0.2@001.json ./v9.0.2/v9.0.2@002.json ./v9.0.2/v9.0.2@003.json "
chk "정답 없는 새 버전은 전체 · v 생략 · 쉼표" "$(prepare --versions '9.0.3,9.0.1')$(files)" "0./v9.0.1/v9.0.1.json ./v9.0.3/v9.0.3.json "
chk "입력에 기존 판정이 없음"            "$(jq -c '[.items[] | keys[]] | unique' "$TMP/pending/v9.0.1/v9.0.1.json")" '["en","kind","n"]'
chk "용어 표기를 함께 전달"                "$(jq -c '.terms' "$TMP/pending/v9.0.1/v9.0.1.json")" '{}'
chk "없는 버전은 거부"                   "$(prepare --versions v1.2.3)$(has '없는 버전')" "21"
chk "경로로 해석되는 버전은 거부"            "$(prepare --versions 'v/../x')$(has '버전 형식이 아님')" "21"
chk "빈 목록은 거부"                     "$(prepare --versions ' ')" "2"
chk "job 상한을 초과하면 거부"             "$(prepare --versions answers --runs 129)$(has 'job 상한')" "21"
GITHUB_OUTPUT="$TMP/gh" prepare --versions answers --runs 2 >/dev/null
chk "matrix 값을 출력"                     "$(tr '\n' ' ' < "$TMP/gh")" 'versions=["v9.0.2", "v9.0.1"] runs=[1, 2] '

echo "── 대조 ──"
judge 1
FLIP="Fixed v9.0.2 item 1 | \`x\`" judge 2
chk "오답이 있어도 실패가 아님"          "$(report 2)" "0"
chk "첫 부분에 정답 수"                  "$(sed -n 3p "$TMP/out")" "- 정답 3개 중 **1개**를 매번 맞음 · 1개는 회차마다 답이 다름 · 1개는 매번 틀림"
chk "기존 판정과의 차이는 접고 회차별 차이를 구분" "$(has '<summary>참고: 기존 판정과 다른 항목 1 (매번 동일하게 다름 0 · 회차마다 다름 1)</summary>')" "1"
chk "회차별 정답 비율"                   "$(has '1회 1/2 (50.0%) · 2회 0/2 (0.0%)')" "1"
chk "확인용은 별도로 집계"                      "$(has '1회 1/1 (100.0%) · 2회 1/1 (100.0%)')" "1"
chk "한 회차만 오답이어도 표시하고 internal 을 명시" "$(has '| v9.0.2 | 2 | 2 | 1 (internal) | Fixed v9.0.2 item 1 \|')" "2"
chk "잠정은 비율에서 제외"                     "$(has '1회 0/1 (0.0%) · 2회 0/1 (0.0%)')" "1"
chk "기존 판정과의 비교는 판정한 항목만"   "$(has '비교한 53항목 가운데 중요도나 표시 여부가 달라진 것 1')" "1"

echo "── 받지 못한 판정 ──"
rm -rf "$TMP/judged"; SILENT=v9.0.2@003 judge 1
chk "종료코드 1"                         "$(report 1)" "1"
chk "사유를 표시"                        "$(has '| v9.0.2 | 1 | 판정이 없음 (v9.0.2.json)')" "1"
chk "받지 못한 판정은 오답으로 집계"                 "$(has '1회 0/2 (0.0%)')" "1"
chk "다른 버전은 정상적으로 대조"            "$(has '1회 1/1 (100.0%)')" "1"
rm -rf "$TMP/judged"; judge 1
jq 'del(.items[0])' "$TMP/judged/run-1/v9.0.1.json" > "$TMP/x" && mv "$TMP/x" "$TMP/judged/run-1/v9.0.1.json"
chk "번호가 누락된 판정은 거부"       "$(report 1)$(has '번호 불일치 (누락 1 ')" "11"
rm -rf "$TMP/judged"; judge 1
for broken in null '["a","b","c"]'; do
  jq --argjson x "$broken" '.items = $x' "$TMP/judged/run-1/v9.0.1.json" > "$TMP/x" && mv "$TMP/x" "$TMP/judged/run-1/v9.0.1.json"
  chk "형식이 잘못된 판정 $broken 이 있어도 나머지는 대조" "$(report 1)$(has '번호가 있는 객체의 배열이 아님')$(has '1회 1/2 (50.0%)')" "111"
done

echo "── 요약의 길이 ──"
ko_of() { printf "가%.0s" $(seq 1 "$1"); }
rm -rf "$TMP/judged"; KO="$(ko_of 100)" judge 1
chk "실제 병합과 같이 100자까지 허용" "$(report 1)" "0"
rm -rf "$TMP/judged"; KO="$(ko_of 101)" judge 1
chk "101자는 거부"                    "$(report 1)$(has '100자 상한 초과 (101자)')" "12"

echo "── 용어 표기 ──"
# 원문에 용어가 없으면 집계하지 않으므로 원문을 hook 으로 바꾼 버전을 사용한다.
export SUMMARIES="$TMP/terms.json"
jq '.releases[1].items[].en |= sub("item"; "hook")' "$TMP/summaries.json" > "$SUMMARIES"
prepare --versions v9.0.1 --scope all >/dev/null
rm -rf "$TMP/judged"; KO='훅 수정' judge 1
jq '.items[0].ko = "hook 수정"' "$TMP/judged/run-1/v9.0.1.json" > "$TMP/x" && mv "$TMP/x" "$TMP/judged/run-1/v9.0.1.json"
report 1 >/dev/null
chk "용어표와 다른 표기의 수를 첫 부분에 표시"      "$(has '용어표의 용어가 나오는 요약 3개 중 **2개**를 표와 다르게 적음')" "1"
chk "한글로 적은 요약과 바꾼 표기"       "$(has '| v9.0.1 | 1 | 훅 수정 | hook 수정 |')" "2"

echo
echo "통과 $PASS · 실패 $FAIL"
[ "$FAIL" -eq 0 ]
