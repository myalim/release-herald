#!/usr/bin/env bash
# 새 용어 회귀 테스트 — 유효한 제출만 기록하는지, 표기가 통일되지 않은 용어만 미정으로 제안하는지, 모델의 권장안을 검사한 뒤에만 싣는지,
# 오너가 수정한 행을 보존하는지 검사한다.
#
#   사용법: ./scripts/test-new-terms.sh
#   전제:   python3 · jq · git (gh 와 모델은 모의 명령으로 대체 · 네트워크·사용량 0)

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
chk() { # chk <이름> <실제> <기대>
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  ✓ %s\n' "$1"
  else FAIL=$((FAIL+1)); printf '  ✗ %s — 기대=%s 실제=%s\n' "$1" "$3" "$2"; fi
}
py() { PYTHONPATH="$HERE" python3 -c "import json, terms, new_terms as n; $1"; }

echo "── 같은 용어 ──"
chk "대소문자 · 하이픈 · 복수형"   "$(py 'print({n.key_of(x) for x in ("Auto-Memory", "auto memory")}, n.key_of("usage limits"), n.key_of("access"))')" "{'auto memori'} usage limit access"
chk "단수형과 복수형의 키가 일치"  "$(py 'print([a for a, b in (("memory", "memories"), ("patch", "patches"), ("cache", "caches"), ("alias", "aliases"), ("release", "releases"), ("cookie", "cookies"), ("access", "accesses")) if n.key_of(a) != n.key_of(b) or not terms.source_pattern(n.pattern_of(b)).search(a) or not terms.source_pattern(n.pattern_of(a)).search(b)])')" "[]"
chk "원문 정규식"                  "$(py 'print(*[bool(terms.source_pattern(n.pattern_of(a)).search(b)) for a, b in (("auto memory", "auto-memories"), ("status line", "status lines"), ("@-mention", "an @ mention"), ("MCP server", "MCP serverless"), ("a.b", "axb"), ("usage limits", "a usage limit"))])')" "True True True False False True"

echo "── 저장소의 용어표 ──"
chk "제출되지 않은 원문 표기도 제안 후보에 포함" "$(py 'r = n.row_of("fast mode", ["fast 모드", "Fast mode"], [{"en": "fast mode", "ko": k} for k in ("fast mode 추가", "fast mode 수정", "fast 모드 수정")]); print(r["term"], "fast mode" in r["ko"])')" "fast mode True"
chk "용어표에 오류 없음"           "$(python3 "$HERE/new_terms.py" check "$HERE/../data/terms.json" >/dev/null 2>&1; echo $?)" "0"

echo "── 수집 ──"
W="$TMP/w"; mkdir -p "$W/scripts" "$W/data/judged" "$W/schema"
mkdir -p "$W/prompts"; cp "$HERE"/*.py "$HERE"/{propose-terms,advise-terms,judge}.sh "$W/scripts/"; cp "$HERE/../prompts/terms.md" "$W/prompts/"; cp "$HERE/../schema/"* "$W/schema/"
cat > "$W/data/terms.json" <<'EOF'
{
  "terms": [
    { "term": "hook", "en": "hooks?", "ko": ["훅"] }
  ],
  "ignored": ["gateway"]
}
EOF
item() { jq -nc --arg en "$1" --arg ko "$2" '{kind: "fixed", impact: "user", weight: 2, ko: $ko, en: $en}'; }
{ item 'Fixed usage limits' '사용량 한도 수정'; item 'Fixed a usage limit' '사용량 한도 개선'; item 'usage limit' '사용 한도 수정'; item 'Fixed auto memory' '자동 메모리 수정'; } \
  | jq -s '{releases: [{version: "v9.0.1", items: .}]}' > "$W/data/summaries.json"
jq '{releases: [.releases[0] | .items |= [to_entries[] | {n: (.key + 1), en: .value.en}]]}' "$W/data/summaries.json" > "$W/data/pending.json"
judged() { # judged <new_terms JSON>
  jq --argjson t "$1" '{version: "v9.0.1", items: [.releases[0].items | to_entries[] | {n: (.key + 1), ko: .value.ko}], new_terms: $t}' "$W/data/summaries.json" > "$W/data/judged/v9.0.1.json"
}
record() { python3 "$W/scripts/new_terms.py" record > "$TMP/out" 2>&1; echo $?; }
log() { jq -c . "$W/data/term-log.json"; }
# shellcheck disable=SC2016  # 백틱은 제출된 문자다
judged '[{"en":"usage limit","ko":"사용량 한도"},{"en":"auto memory","ko":"자동 메모리"},{"en":"hook","ko":"훅"},{"en":"gateways","ko":"게이트웨이"},
  {"en":"auto memory","ko":"기억"},{"en":"no such","ko":"없음"},{"en":"a`b","ko":"수정"},{"en":"x"},"y",{"en":"","ko":"수정"}]'
chk "종료코드 0"                   "$(record)" "0"
chk "요약에 쓴 새 용어만 기록"     "$(log)" '{"auto memory":["자동 메모리"],"usage limit":["사용량 한도"]}'
chk "제외한 제출을 기록"            "$(grep -c '제외한 새 용어' "$TMP/out")" "8"
judged '[{"en":"Usage limits","ko":"사용 한도"},{"en":"usage limit","ko":"사용량 한도"}]'; record >/dev/null
chk "다른 표기를 같은 용어에 추가" "$(log)" '{"auto memory":["자동 메모리"],"usage limit":["사용량 한도","사용 한도"]}'
cp "$W/data/term-log.json" "$TMP/log.json"; jq '. + {hook: ["훅"], gateway: ["게이트웨이"]}' "$TMP/log.json" > "$W/data/term-log.json"; record >/dev/null
chk "그 뒤에 정한 용어는 기록에서 제거" "$(log)" "$(jq -c . "$TMP/log.json")"
judged '"틀린 형식"'
chk "제출이 배열이 아니어도 계속 진행" "$(record) $(log | cksum)" "0 $(printf '%s\n' '{"auto memory":["자동 메모리"],"usage limit":["사용량 한도","사용 한도"]}' | cksum)"
cp "$W/data/pending.json" "$TMP/pending.json"; jq '.releases[0].version = "v9.0.2"' "$TMP/pending.json" > "$W/data/pending.json"
chk "거부된 릴리스는 건너뜀"       "$(record)" "0"

echo "── 확인 PR ──"
# gh 를 모의 명령으로 대체한다. PR 상태는 파일로 관리하고 호출을 기록한다. --jq 는 실제 jq 로 실행하여 포크 제외도 검사한다.
BIN="$TMP/bin"; mkdir -p "$BIN"
cat > "$BIN/gh" <<EOF
#!/usr/bin/env bash
echo "\$2" >> "$TMP/gh.log"
case "\$2" in
  list) while [ "\$1" != --jq ]; do shift; done; jq -r "\$2" "$TMP/prs.json" ;;
  create) echo '[{"number":7,"isCrossRepository":false}]' > "$TMP/prs.json"; echo https://example.com/pull/7 ;;
  comment) echo "\$3" >> "$TMP/target.log"; [ ! -e "$TMP/comment-fails" ] || exit 1 ;;
esac
kind="\$2"
while [ \$# -gt 0 ]; do [ "\$1" = --body-file ] && cp "\$2" "$TMP/\$kind.md"; shift; done
exit 0
EOF
chmod +x "$BIN/gh"
export PATH="$BIN:$PATH"
export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
git init -q --bare "$TMP/origin.git"
git -C "$W" init -q -b main
git -C "$W" remote add origin "$TMP/origin.git"
save() { git -C "$W" add -A && git -C "$W" commit -qm x && git -C "$W" push -q origin main; }
save
run() { "$W/scripts/propose-terms.sh" "$@" > "$TMP/out" 2>&1; echo $?; }
calls() { sort "$TMP/gh.log" | uniq -c | awk '{printf "%s%s ", $2, $1}'; : > "$TMP/gh.log"; }
theirs() { git -C "$TMP/origin.git" show bot/new-terms:data/terms.json; }

echo '[{"number":3,"isCrossRepository":true}]' > "$TMP/prs.json"
chk "포크의 PR 은 열린 PR 로 보지 않음" "$(run open) $(calls)" "0 comment1 create1 list1 "
chk "표기가 통일되지 않은 용어만 추가"             "$(theirs | jq -c '[.terms[].term]')" '["hook","사용량 한도"]'
chk "추가한 행만 변경"               "$(git -C "$TMP/origin.git" diff --numstat main bot/new-terms | cut -f1-3 | tr '\t' ' ')" "2 1 data/terms.json"
chk "봇이 추가한 용어는 미정"        "$(theirs | jq -c '.terms[1] | [.undecided, .batchim]')" '[true,null]'
# shellcheck disable=SC2016  # 백틱은 코멘트의 문자다
chk "모델의 답이 없으면 권장안 없음" "$(grep -c '^| `usage limit` | `사용량 한도` 2 · `사용 한도` 1 · `usage limit` 0 | 권장안 없음 | - |$' "$TMP/comment.md") $(cat "$TMP/target.log")" "1 https://example.com/pull/7"
chk "본문에는 용어별 내용이 없음"    "$(grep -c 'usage limit\|사용량 한도' "$TMP/create.md") $(grep -c 'undecided' "$TMP/create.md")" "0 3"
chk "작업 트리를 남기지 않음"      "$(git -C "$W" worktree list | wc -l | tr -d ' ')" "1"
chk "추가할 용어가 없으면 종료" "$(run open) $(calls)" "0 list1 "

echo "── 임시 기준 ──"
# 판정 입력까지 전달되는지 검사한다.
echo '{"releases":[{"version":"v9.9.9","date":"2026-12-25","url":"u","items":[{"kind":"fixed","en":"a usage limit"}]}]}' > "$W/data/extracted.json"
gloss() { python3 "$W/scripts/build.py" pending --out "$TMP/p.json" --split-dir "$TMP/split" --glossary "$1" >/dev/null && jq -c .terms "$TMP/split/v9.9.9.json"; }
chk "미정 용어는 판정기의 기준에서 제외" "$(run table "$TMP/t.json") $(gloss "$TMP/t.json")" '0 {}'
jq '.terms += [{term: "대화상자", name: "dialog", en: "dialogs?", ko: ["다이얼로그"]}]' "$W/data/terms.json" > "$TMP/m.json"
cp "$W/data/terms.json" "$TMP/keep.json"; cp "$TMP/m.json" "$W/data/terms.json"
chk "  이후 main 에 등록한 용어도 포함" "$(run table "$TMP/t.json") $(jq -c '[.terms[].term]' "$TMP/t.json")" '0 ["hook","대화상자","사용량 한도"]'
cp "$TMP/keep.json" "$W/data/terms.json"
chk "  파일이 없으면 main 의 용어표"     "$(gloss "$TMP/none.json")" "{}"

echo "── 오너가 수정한 PR ──"
owner() { # owner <jq 식> — PR 브랜치의 용어표를 수정하여 push 한다
  rm -rf "$TMP/owner"; git clone -q -b bot/new-terms "$TMP/origin.git" "$TMP/owner"
  jq "$1" "$TMP/owner/data/terms.json" > "$TMP/edit.json"; cp "$TMP/edit.json" "$TMP/owner/data/terms.json"
  git -C "$TMP/owner" commit -qam edit; git -C "$TMP/owner" push -q
}
owner '.terms[1].term = "사용 한도"'
chk "term 을 수정해도 표시가 있으면 미정" "$(run table "$TMP/t.json") $(gloss "$TMP/t.json")" '0 {}'
owner 'del(.terms[1].undecided)'
chk "표시를 삭제한 용어만 판정기에 전달" "$(run table "$TMP/t.json") $(gloss "$TMP/t.json")" '0 {"usage limit":"사용 한도"}'
theirs > "$TMP/chosen.json"
chk "term 만 수정하면 이전 표기를 치환" "$(PYTHONPATH="$W/scripts" python3 -c 'import sys, json, terms; print(terms.normalize("사용량 한도를, 사용 한도를", "usage limit", terms.compile_terms(json.load(open(sys.argv[1])))))' "$TMP/chosen.json")" "사용 한도를, 사용 한도를"
jq '."auto memory" += ["auto memory"]' "$W/data/term-log.json" > "$TMP/l.json"; cp "$TMP/l.json" "$W/data/term-log.json"; save
: > "$TMP/gh.log"
chk "열린 PR 에 추가"              "$(run open) $(calls)" "0 comment1 list1 "
chk "  새로 추가한 용어만 코멘트에 기재" "$(grep -c '^| `' "$TMP/comment.md") $(tail -1 "$TMP/target.log")" "1 7"
chk "  수정한 행은 보존"           "$(theirs | jq -c '[.terms[].term]')" '["hook","사용 한도","자동 메모리"]'
owner '.terms |= map(select(.name != "auto memory")) | .ignored += ["auto memory"]'
chk "제외한 용어는 다시 제안하지 않음" "$(run open) $(calls)" "0 list1 "
owner '.terms[1].typo = 1'
chk "용어표에 오류가 있으면 실패"      "$(run open)" "1"
chk "  임시 기준으로 사용하지 않음"  "$(run table "$TMP/t.json") $([ -e "$TMP/t.json" ] && echo 있음 || echo 없음)" "0 없음"

owner 'del(.terms[1].typo)'
# 두 행이 같은 표기를 서로 다른 용어로 바꾸면 치환이 안정되지 않으므로 추가할 수 없다.
cp "$W/data/term-log.json" "$TMP/l.json"; cp "$W/data/terms.json" "$TMP/keep.json"
jq '. + {"hooks usage": ["훅 사용", "훅"], "status line": ["상태줄", "상태 표시줄"]}' "$TMP/l.json" > "$W/data/term-log.json"; : > "$TMP/gh.log"
chk "추가할 수 없는 용어를 제외하고 제안한 뒤 실패로 통지" "$(run open) $(calls)$(grep -c '추가하지 못한 용어 hooks usage' "$TMP/out") $(theirs | jq -r '.terms[-1].name')" "1 comment1 list1 1 status line"
chk "  추가할 수 없는 용어는 모델에 묻지 않음" "$(: > "$TMP/gho"; GITHUB_OUTPUT="$TMP/gho" run ask "$TMP/q.json") $(cat "$TMP/gho")" "0 count=0"
cp "$TMP/l.json" "$W/data/term-log.json"

echo "── 닫은 PR ──"
echo '[]' > "$TMP/prs.json"; : > "$TMP/gh.log"
chk "남은 브랜치를 덮어쓰고 새로 생성" "$(run open) $(calls)$(theirs | jq -c '[.terms[].term]')" '0 comment1 create1 list1 ["hook","자동 메모리","사용량 한도"]'

echo "── 모델의 권장안 ──"
Q="$TMP/q.json"; A="$TMP/a.json"
fresh() { echo '[]' > "$TMP/prs.json"; : > "$TMP/gh.log"; : > "$TMP/gho"; }
ask() { GITHUB_OUTPUT="$TMP/gho" run ask "$Q"; }
fresh
chk "표기가 통일되지 않은 용어를 물음"        "$(ask) $(cat "$TMP/gho") $(jq -c '[.decided, [.terms[] | [.name, .candidates]]]' "$Q")" '0 count=2 [{"hook":"hook"},[["auto memory",{"자동 메모리":1,"auto memory":0}],["usage limit",{"사용량 한도":2,"사용 한도":1,"usage limit":0}]]]'
# claude 를 모의 명령으로 대체하여 judge_call 을 거치는 실제 호출 경로를 실행한다. 출력 경로는 지시문에서 읽는다.
cat > "$BIN/claude" <<EOF
#!/usr/bin/env bash
echo "\$2" > "$TMP/asked"
[ ! -e "$TMP/model-fails" ] || exit 1
out="\${2##*출력은 }"; cp "$TMP/said.json" "\${out%% 이다.*}"
EOF
chmod +x "$BIN/claude"
say() { jq -nc "{terms: [$1]}" > "$TMP/said.json"; }
advise() { : > "$TMP/gh.log"; env -u ANTHROPIC_FEDERATION_RULE_ID -u GITHUB_ACTIONS -u JUDGE_LOG_DIR "$W/scripts/advise-terms.sh" "$Q" "$A" > "$TMP/out" 2>&1; echo $?; }
row() { theirs | jq -c ".terms[] | select(.name == \"$1\") | [.term, .batchim, .undecided]"; }
cells() { grep "^| \`$1\`" "$TMP/comment.md" | awk -F' [|] ' '{print $3 " / " $4}'; }
GOOD='{name: "auto memory", term: "auto memory", sure: true, basis: "official", batchim: false, reason: "공식 기능의 이름"}'
say "$GOOD, {name: \"usage limit\", term: \"사용 한도\", sure: false, basis: \"count\", batchim: null, reason: \"널리 쓰는 표기가 둘\"}"
chk "모델에 기준과 입력을 전달"      "$(advise) $(grep -c "prompts/terms.md 를 읽고.*입력은 $Q" "$TMP/asked")" "0 1"
chk "PR 생성"                      "$(run open "$A") $(calls)" "0 comment1 create1 list1 "
# shellcheck disable=SC2016  # 백틱은 코멘트의 문자다
chk "확신한 용어는 권장 표기와 받침" "$(row 'auto memory') $(cells 'auto memory')" '["auto memory",false,true] `auto memory` / 공식 기능의 이름 |'
chk "확신하지 못한 용어는 결정 필요" "$(row 'usage limit') $(cells 'usage limit')" '["사용량 한도",null,true] 결정 필요 / 널리 쓰는 표기가 둘 |'
chk "나온 표기는 모두 ko 에 기재"    "$(theirs | jq -c '.terms[] | select(.name == "auto memory").ko')" '["auto memory","자동 메모리"]'
: > "$TMP/gho"
chk "새로 확인된 용어가 없으면 묻지 않음" "$(ask) $(cat "$TMP/gho") $([ -e "$Q" ] && echo 있음 || echo 없음)" "0 count=0 없음"
fresh; ask > /dev/null; : > "$TMP/model-fails"; echo '이전 답' > "$A"
chk "모델이 실패하면 이전 답도 삭제"  "$(advise) $([ -e "$A" ] && echo 있음 || echo 없음)" "1 없음"
chk "  PR 은 생성"                 "$(run open "$A") $(calls)$(grep -c '권장안 없음 | - |$' "$TMP/comment.md")" "0 comment1 create1 list1 2"
rm "$TMP/model-fails"
# shellcheck disable=SC2016  # 백틱은 모델이 낸 문자다
BAD=('.reason = "`이름`"' '.term = "a`b"')
answer() { # answer <auto memory 의 답을 바꾸는 jq 식> — 그 답의 권장 칸과 용어표의 표기
  fresh; jq -nc "{terms: [$GOOD | $1]}" > "$A"
  echo "$(run open "$A") $(row 'auto memory' | jq -r '.[0]') $(cells 'auto memory')"
}
NONE='0 자동 메모리 권장안 없음 / - |'
for bad in '.reason = "@owner 확인"' '.reason = "[근거](x)"' '.reason = "https://example.com"' '.reason = "www.example.com"' '.reason = "<b>이름</b>"' \
  '.reason = "a | b"' '.reason = "첫 줄\n둘째 줄"' '.reason = "#12 참고"' '.reason = "GH-12 참고"' '.reason = "&#64;owner"' '.reason = ""' 'del(.reason)' \
  '.term = " auto memory"' '.term = ""' '.term = "auto\u202ememory"' '.sure = "true"' '.batchim = 1' '.name = "auto-memory"' '., .' '[.]' "${BAD[@]}"; do
  chk "검사를 통과하지 못한 답: $bad" "$(answer "$bad")" "$NONE"
done
chk "잘못된 답이 섞여도 나머지는 사용" "$(answer '"x", {name: ["y"]}, .' | cut -d' ' -f1-3)" "0 auto memory"
fresh; jq -c '. + {"hooks usage": ["후크 사용", "후크 활용"]}' "$W/data/term-log.json" > "$TMP/more.json"; cp "$W/data/term-log.json" "$TMP/l.json"; cp "$TMP/more.json" "$W/data/term-log.json"
echo '{"terms": [{"name": "hooks usage", "term": "훅 사용", "sure": true, "batchim": null, "reason": "이유"}]}' > "$A"
chk "치환이 안정되지 않는 권장 표기는 제외하고 추가" "$(run open "$A") $(row 'hooks usage') $(cells 'hooks usage')" '0 ["후크 사용",null,true] 권장안 없음 / - |'
cp "$TMP/l.json" "$W/data/term-log.json"
fresh; echo '{"terms": [' > "$A"
chk "답이 중단된 파일이어도 PR 생성"   "$(run open "$A") $(calls)" "0 comment1 create1 list1 "
fresh; : > "$TMP/comment-fails"
chk "코멘트 작성에 실패하면 실패로 통지" "$(run open) $(grep -c '^| `' "$TMP/out") $(theirs | jq '.terms | length')" "1 2 3"
rm "$TMP/comment-fails"

echo "── 미정 상태로 merge ──"
cp "$W/data/terms.json" "$TMP/keep.json"; cp "$W/data/term-log.json" "$TMP/l.json"; cp "$TMP/pending.json" "$W/data/pending.json"; jq '{schema: 1, generated: "2026-12-25T00:00:00Z", releases: [.releases[] | . + {date: "2026-12-25", url: "https://github.com/anthropics/claude-code/releases/tag/v9.0.1"}]}' "$W/data/summaries.json" > "$TMP/s.json"; cp "$TMP/s.json" "$W/data/summaries.json"
merge() { theirs > "$W/data/terms.json"; save; }
norm() { python3 "$W/scripts/build.py" terms > "$TMP/out" 2>&1; echo "$? $(jq -c '[.releases[0].items[].ko]' "$W/data/summaries.json")"; }
merge
chk "적용하지 않고 경고만 남김"      "$(norm) $(grep -c '^::warning::미정 상태로 .*2개: auto memory, usage limit' "$TMP/out")" "0 $(jq -c '[.releases[0].items[].ko]' "$TMP/s.json") 1"
fresh
chk "다시 제안하지 않음"             "$(run open) $(calls)" "0 list1 "
jq '.releases[0].items[2].ko = "이용 한도 수정"' "$TMP/s.json" > "$W/data/summaries.json"
judged '[{"en":"usage limit","ko":"이용 한도"}]'
chk "미정인 동안 나온 표기도 기록"   "$(record) $(log | jq -c '."usage limit"')" '0 ["사용량 한도","사용 한도","이용 한도"]'
jq '(.terms[] | select(.name == "usage limit")) |= (.term = "사용 제한" | del(.undecided))' "$W/data/terms.json" > "$TMP/e.json"; cp "$TMP/e.json" "$W/data/terms.json"
chk "표시를 삭제하면 그때까지 나온 표기를 모두 치환" "$(norm)" '0 ["사용 제한 수정","사용 제한 개선","사용 제한 수정","자동 메모리 수정"]'
judged '[]'
chk "행에 없는 표기의 기록은 유지"   "$(record) $(log | jq -c 'keys')" '0 ["auto memory","usage limit"]'
chk "모든 행을 확정한 뒤에는 제거"   "$(jq '(.terms[] | select(.name == "usage limit").ko) += [{text: "이용 한도", to: "이용 한도"}]' "$TMP/e.json" > "$W/data/terms.json"; record) $(log | jq -c 'keys')" '0 ["auto memory"]'
chk "자신으로 바꾸는 표기는 유지"    "$(PYTHONPATH="$W/scripts" python3 -c 'import terms; print(terms.normalize("이용 한도를 사용 한도로", "usage limit"))')" "이용 한도를 사용 제한으로"
cp "$TMP/e.json" "$W/data/terms.json"; jq '.terms |= map(if .name == "usage limit" then .undecided = true else . end)' "$W/data/terms.json" > "$TMP/m.json"; cp "$TMP/m.json" "$W/data/terms.json"; save
git -C "$W" push -q -f origin main:bot/new-terms; echo '[{"number":8,"isCrossRepository":false}]' > "$TMP/prs.json"
owner '(.terms[] | select(.name == "usage limit")) |= del(.undecided)'
chk "main 에서 미정인 용어도 PR 의 확정을 임시로 적용" "$(run table "$TMP/t.json") $(gloss "$TMP/t.json")" '0 {"usage limit":"사용 제한"}'
cp "$TMP/keep.json" "$W/data/terms.json"; cp "$TMP/l.json" "$W/data/term-log.json"; cp "$TMP/s.json" "$W/data/summaries.json"

echo "── 확정한 뒤의 치환 ──"
# 행 하나로 요약 문장 하나를 치환한다. 기록의 표기를 더하는 과정도 포함한다.
fix() { # fix <행 JSON> <기록의 표기 JSON> <원문> <요약>
  PYTHONPATH="$HERE" python3 -c 'import json, sys, terms
row, said, en, ko = json.loads(sys.argv[1]), json.loads(sys.argv[2]), *sys.argv[3:]
table, skipped = terms.with_log({"terms": [row]}, {terms.name_of(row): said})
print(terms.normalize(ko, en, terms.compile_terms(table)), len(skipped))' "$@"
}
KEEP='{"term":"사용 제한","name":"usage limit","en":"usage limits?","ko":[{"text":"이용 한도","to":"이용 한도"},"사용 한도","한도"]}'
chk "유지하기로 한 표기는 그 안의 짧은 표기도 유지" "$(fix "$KEEP" '[]' 'usage limit' '이용 한도를 수정, 사용 한도를 수정')" "이용 한도를 수정, 사용 제한을 수정 0"
LATE='{"term":"사용량 한도","name":"usage limit","en":"usage limits?","ko":["usage limit","사용량 한도","사용 한도"]}'
chk "행의 표기에 포함되는 기록의 표기는 적용하지 않고 알림" "$(fix "$LATE" '["한도","이용 한도"]' 'usage limit and context limit' '사용량 한도와 컨텍스트 한도, 이용 한도 표시')" "사용량 한도와 컨텍스트 한도, 사용량 한도 표시 1"
chk "후보에 없던 권장 표기도 다시 바꿀 수 있음" "$(py 'r = n.row_of("web search", ["웹검색"], [], {"term": "웹 검색", "sure": True, "batchim": None}); print(r["term"], terms.normalize("웹 검색 수정", "web search", terms.compile_terms({"terms": [dict(r, term="web search")]})))')" "웹 검색 web search 수정"

echo "── 표 검사 ──"
bad() { jq -n "$1" > "$TMP/bad.json"; python3 "$HERE/new_terms.py" check "$TMP/bad.json" 2>&1 | head -1 | sed 's/^ *//'; }
chk "알 수 없는 필드"                  "$(bad '{terms: [{term: "a", en: "a", ko: ["가"], kr: 1}]}')" "a: 알 수 없는 필드 kr"
chk "정규식 오류"                  "$(bad '{terms: [{term: "a", en: "(", ko: ["가"]}]}' | cut -d' ' -f1-3)" "a: 정규식 오류"
chk "중복된 이름"                    "$(bad '{terms: [{term: "a", en: "a", ko: ["가"]}, {term: "나", name: "A", en: "a", ko: ["다"]}]}')" "나: name 이 비었거나 중복됨 'A'"
chk "다시 치환하면 달라지는 표기"  "$(bad '{terms: [{term: "가", name: "a", en: "a", ko: ["나"]}, {term: "다", name: "b", en: "a", ko: ["가"]}]}')" "가: 다시 치환하면 '다' 로 바뀜"
chk "잘못된 받침"                  "$(bad '{terms: [{term: "a", en: "a", ko: ["가"], batchim: "있음"}]}' | cut -d' ' -f1-2)" "a: batchim"
chk "미정 표시의 값"                 "$(bad '{terms: [{term: "a", en: "a", ko: ["가"], undecided: false}]}' | cut -d' ' -f1-4)" "a: undecided 는 true"
echo '{' > "$TMP/bad.json"
chk "JSON 오류"                    "$(python3 "$HERE/new_terms.py" check "$TMP/bad.json" >/dev/null 2>&1; echo $?)" "1"

echo
echo "통과 $PASS · 실패 $FAIL"
[ "$FAIL" -eq 0 ]
