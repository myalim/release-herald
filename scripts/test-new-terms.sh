#!/usr/bin/env bash
# 새 용어 회귀 테스트 — 유효한 제출만 기록하는지, 표기가 갈린 용어만 제안하는지, 오너가 수정한 행을 보존하는지 검사한다.
#
#   사용법: ./scripts/test-new-terms.sh
#   전제:   python3 · jq · git (gh 는 모의 명령으로 대체 · 네트워크·사용량 0)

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

echo "── 저장소의 용어표와 기록 ──"
chk "제출되지 않은 원문 표기도 제안 후보에 포함" "$(py 'r = n.row_of("fast mode", ["fast 모드", "Fast mode"], [{"en": "fast mode", "ko": k} for k in ("fast mode 추가", "fast mode 수정", "fast 모드 수정")]); print(r["term"], "fast mode" in r["ko"])')" "fast mode True"
chk "용어표에 오류 없음"           "$(python3 "$HERE/new_terms.py" check "$HERE/../data/terms.json" >/dev/null 2>&1; echo $?)" "0"
# 정한 용어는 다음 릴리스를 기록할 때 빠지므로 그때까지 기록에 남아 있는 것은 정상이다.
chk "기록에 남은 정한 용어를 다시 제안하지 않음" "$(cp "$HERE/../data/terms.json" "$TMP/real.json"; py 'from pathlib import Path as P; t = P("'"$TMP"'/real.json"); n.propose(t, P("'"$TMP"'/real.md")); main = n._load(n.terms.TERMS_FILE); f = n._decided(main); print([r["term"] for r in n._load(t)["terms"][len(main["terms"]):] if f(n.terms.name_of(r))])')" "[]"

echo "── 수집 ──"
W="$TMP/w"; mkdir -p "$W/scripts" "$W/data/judged" "$W/schema"
cp "$HERE"/*.py "$HERE/propose-terms.sh" "$W/scripts/"; cp "$HERE/../schema/"* "$W/schema/"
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
  create) echo '[{"number":7,"isCrossRepository":false}]' > "$TMP/prs.json" ;;
esac
while [ \$# -gt 0 ]; do [ "\$1" = --body-file ] && cp "\$2" "$TMP/body.md"; shift; done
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
chk "포크의 PR 은 열린 PR 로 보지 않음" "$(run open) $(calls)" "0 create1 list1 "
chk "갈린 용어만 추가"             "$(theirs | jq -c '[.terms[].term]')" '["hook","사용량 한도"]'
chk "추가한 행만 변경"               "$(git -C "$TMP/origin.git" diff --numstat main bot/new-terms | cut -f1-3 | tr '\t' ' ')" "2 1 data/terms.json"
# shellcheck disable=SC2016  # 백틱은 본문의 문자다
chk "본문에 표기와 항목 수"        "$(grep -c '^| `usage limit` | `사용량 한도` | `사용량 한도` 2 · `사용 한도` 1 · `usage limit` 0 |$' "$TMP/body.md")" "1"
chk "작업 트리를 남기지 않음"      "$(git -C "$W" worktree list | wc -l | tr -d ' ')" "1"
chk "추가할 용어가 없으면 종료" "$(run open) $(calls)" "0 list1 "

echo "── 임시 기준 ──"
# 판정 입력까지 전달되는지 검사한다.
echo '{"releases":[{"version":"v9.9.9","date":"2026-12-25","url":"u","items":[{"kind":"fixed","en":"a usage limit"}]}]}' > "$W/data/extracted.json"
gloss() { python3 "$W/scripts/build.py" pending --out "$TMP/p.json" --split-dir "$TMP/split" --glossary "$1" >/dev/null && jq -c .terms "$TMP/split/v9.9.9.json"; }
chk "열린 PR 의 용어표를 저장"         "$(run table "$TMP/t.json") $(gloss "$TMP/t.json")" '0 {"usage limit":"사용량 한도"}'
jq '.terms += [{term: "대화상자", name: "dialog", en: "dialogs?", ko: ["다이얼로그"]}]' "$W/data/terms.json" > "$TMP/m.json"
cp "$W/data/terms.json" "$TMP/keep.json"; cp "$TMP/m.json" "$W/data/terms.json"
chk "  이후 main 에 등록한 용어도 포함" "$(run table "$TMP/t.json") $(jq -c '[.terms[].term]' "$TMP/t.json")" '0 ["hook","대화상자","사용량 한도"]'
cp "$TMP/keep.json" "$W/data/terms.json"
chk "  파일이 없으면 main 의 용어표"     "$(gloss "$TMP/none.json")" "{}"

echo "── 오너가 고친 PR ──"
owner() { # owner <jq 식> — PR 브랜치의 용어표를 수정하여 push 한다
  rm -rf "$TMP/owner"; git clone -q -b bot/new-terms "$TMP/origin.git" "$TMP/owner"
  jq "$1" "$TMP/owner/data/terms.json" > "$TMP/edit.json"; cp "$TMP/edit.json" "$TMP/owner/data/terms.json"
  git -C "$TMP/owner" commit -qam edit; git -C "$TMP/owner" push -q
}
owner '.terms[1].term = "사용 한도"'
theirs > "$TMP/chosen.json"
chk "term 만 수정하면 이전 표기를 치환" "$(PYTHONPATH="$W/scripts" python3 -c 'import sys, json, terms; print(terms.normalize("사용량 한도를, 사용 한도를", "usage limit", terms.compile_terms(json.load(open(sys.argv[1])))))' "$TMP/chosen.json")" "사용 한도를, 사용 한도를"
jq '."auto memory" += ["auto memory"]' "$W/data/term-log.json" > "$TMP/l.json"; cp "$TMP/l.json" "$W/data/term-log.json"; save
: > "$TMP/gh.log"
chk "열린 PR 에 추가"              "$(run open) $(calls)" "0 edit1 list1 "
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
chk "추가할 수 없는 용어를 제외하고 제안한 뒤 실패로 통지" "$(run open) $(calls)$(grep -c '추가하지 못한 용어 hooks usage' "$TMP/out") $(theirs | jq -r '.terms[-1].name')" "1 edit1 list1 1 status line"
cp "$TMP/l.json" "$W/data/term-log.json"

echo "── 닫은 PR ──"
echo '[]' > "$TMP/prs.json"; : > "$TMP/gh.log"
chk "남은 브랜치를 덮어쓰고 새로 생성" "$(run open) $(calls)$(theirs | jq -c '[.terms[].term]')" '0 create1 list1 ["hook","자동 메모리","사용량 한도"]'

echo "── 표 검사 ──"
bad() { jq -n "$1" > "$TMP/bad.json"; python3 "$HERE/new_terms.py" check "$TMP/bad.json" 2>&1 | head -1 | sed 's/^ *//'; }
chk "모르는 필드"                  "$(bad '{terms: [{term: "a", en: "a", ko: ["가"], kr: 1}]}')" "a: 모르는 필드 kr"
chk "정규식 오류"                  "$(bad '{terms: [{term: "a", en: "(", ko: ["가"]}]}' | cut -d' ' -f1-3)" "a: 정규식 오류"
chk "겹친 이름"                    "$(bad '{terms: [{term: "a", en: "a", ko: ["가"]}, {term: "나", name: "A", en: "a", ko: ["다"]}]}')" "나: name 이 비었거나 겹침 'A'"
chk "다시 치환하면 달라지는 표기"  "$(bad '{terms: [{term: "가", name: "a", en: "a", ko: ["나"]}, {term: "다", name: "b", en: "a", ko: ["가"]}]}')" "가: 다시 맞추면 '다' 로 바뀜"
chk "잘못된 받침"                  "$(bad '{terms: [{term: "a", en: "a", ko: ["가"], batchim: "있음"}]}' | cut -d' ' -f1-2)" "a: batchim"
echo '{' > "$TMP/bad.json"
chk "JSON 오류"                    "$(python3 "$HERE/new_terms.py" check "$TMP/bad.json" >/dev/null 2>&1; echo $?)" "1"

echo
echo "통과 $PASS · 실패 $FAIL"
[ "$FAIL" -eq 0 ]
