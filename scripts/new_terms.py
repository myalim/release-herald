#!/usr/bin/env python3
"""용어표에 없는 새 용어를 수집하고 표기가 통일되지 않은 용어만 용어표에 추가한다. 확인 PR(propose-terms.sh)이 그 변경을 제시한다.

판정기는 요약과 함께 새 용어와 사용한 표기(`new_terms`)를 제출한다. 릴리스 8개에서 새 용어는 모두 112개였고 표기가
통일되지 않은 용어는 13개였다(2026-12-24 실측). 따라서 제출된 표기를 data/term-log.json 에 기록하고 표기가 통일되지 않은 용어만 제안한다.

  record   판정 결과의 새 용어를 기록에 추가한다 (요약 데이터는 바꾸지 않는다)
  ask      표기가 통일되지 않은 용어와 확정한 선례를 모델의 입력으로 쓴다 (advise-terms.sh 가 모델을 호출한다)
  propose  기록에서 표기가 통일되지 않은 용어를 용어표에 미정으로 추가하고 PR 본문과 권장안 코멘트를 작성한다
  overlay  main 의 용어표와 PR 의 용어를 합친 임시 기준을 쓴다
  check    용어표의 형식과 다시 치환해도 결과가 같은지를 검사한다

판정기의 제출은 참고 자료다. 형식이 잘못된 제출은 제외하고 로그에 남기며 릴리스는 거부하지 않는다.
모델의 권장안도 참고 자료다. 표기는 오너가 미정 표시(`undecided`)를 제거하고 merge 해야 확정된다. 확신한다고 표시한 답도 선례를 준
시험에서 23개 가운데 19개만 맞았다(2026-12-26 · claude-opus-5).
"""

import argparse
import json
import os
import re
import sys
from pathlib import Path

import terms
from build import ROOT, _write_json_atomic

FIELDS = {"term", "name", "verb", "en", "ko", "find", "batchim", "undecided"}
KO_FIELDS = {"text", "to", "not_after", "not_before", "not_en", "search"}
MAX_LEN = 40
DATA = ROOT / "data"
SUMMARIES, LOG = DATA / "summaries.json", terms.LOG_FILE
PENDING, JUDGED_DIR = DATA / "pending.json", DATA / "judged"
# 공개 PR 의 표에는 용어를 백틱으로 감싸 표시한다. 이 문자가 포함되면 코드 표기가 중단되어 멘션이나 링크로 해석될 수 있다.
UNSAFE = re.compile(r"[`|<>\\\x00-\x1f\x7f]")
# 이유는 백틱 없이 공개 코멘트에 싣는다. 금지할 문자를 나열하면 누락될 수 있으므로 허용할 문자만 정한다. 멘션 · 이슈 번호 · HTML ·
# 마크다운에 필요한 문자(`@` `#` `<` `&` `[` `*` `_` 등)는 모두 제외된다.
REASON = re.compile(r"[가-힣A-Za-z0-9 .,·()/'\"’‘“”:;%+=?!–—→-]{1,120}")
# 허용한 문자만으로도 GitHub 가 링크로 바꾸는 글 — 주소, 이슈 번호(GH-1), 커밋 해시.
AUTOLINK = re.compile(r"://|www\.|\bGH-\d|\b[0-9a-f]{7,40}\b", re.I)


def _load(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def key_of(name: str) -> str:
    """같은 용어인지 판별하는 키. 대소문자 · 하이픈 · 끝 낱말의 복수형을 구별하지 않는다."""
    key = re.sub(r"[\s-]+", " ", name.strip().lower())
    # 단수형을 복원하지 않고 단수형과 복수형이 같은 값이 될 때까지 끝의 e · s 를 제거한다(cache · caches, patch · patches).
    # 결과는 비교에만 사용한다.
    while re.search(r"\w{2}([^s]s|e)$", key):
        key = key[:-1]
    return re.sub(r"y$", "i", key)


def pattern_of(name: str) -> str:
    """원문에서 그 용어를 식별하는 정규식. 띄어쓰기와 하이픈, 단수형과 복수형을 모두 인식한다."""
    words = [re.escape(w) for w in re.split(r"[\s-]+", name.strip())]
    last = words[-1]
    if re.search(r"[^aeiou](y|ies)$", last):
        last = re.sub(r"(y|ies)$", "(y|ie|ies)", last)
    elif re.search(r"(s|x|ch|sh)es$", last):
        last = last[:-2] + "(e|es)?"
    elif re.search(r"(s|x|ch|sh)$", last):
        # 복수형으로 제출된 용어(`usage limits`)는 단수형 원문과도 일치해야 한다.
        last += "?(es)?" if re.search(r"[^s]s$", last) else "(es)?"
    else:
        last += "s?"
    return "[- ]".join([*words[:-1], last])


def _listed(*tables: dict):
    """용어표에 있거나 등록하지 않기로 한 용어인지 판별하는 함수를 반환한다. 미정 용어도 포함한다."""
    ignored = {key_of(n) for t in tables for n in t.get("ignored", [])}
    names = {key_of(terms.name_of(r)) for t in tables for r in t["terms"]}
    patterns = [re.compile(r["en"], re.I) for t in tables for r in t["terms"]]
    return lambda name: key_of(name) in ignored | names or any(p.fullmatch(name) for p in patterns)


# ── 수집 ──────────────────────────────────────────────────────────────────

def _applied(table: dict) -> dict:
    """미정 용어를 제외한 용어표."""
    return dict(table, terms=terms.decided_rows(table))


def read_submitted(asked: dict, answer: dict) -> tuple:
    """([(원문 이름, 표기)], [제외한 제출과 이유]). 실제 요약에 사용한 표기만 인정한다."""
    said = answer.get("new_terms", [])
    if not isinstance(said, list):
        return [], ["배열이 아님"]
    ko = {i["n"]: i["ko"] for i in answer["items"]}
    good, bad = [], []
    for t in said:
        pair = (t.get("en"), t.get("ko")) if isinstance(t, dict) else (None, None)
        if not all(isinstance(x, str) and 0 < len(x.strip()) <= MAX_LEN and not UNSAFE.search(x) for x in pair):
            bad.append(f"형식이 잘못됨: {t!r:.80}")
            continue
        en, to = (x.strip() for x in pair)
        where = terms.source_pattern(pattern_of(en))
        used = [ko[i["n"]] for i in asked["items"] if where.search(i["en"])]
        if any(to.lower() in k.lower() for k in used):
            good.append((en, to))
        else:
            bad.append(f"{en}→{to}: " + ("요약에 없는 표기" if used else "원문에 없는 용어"))
    return good, bad


def record() -> int:
    """병합한 릴리스의 새 용어를 기록에 추가한다. 용어표에서 이미 결정한 용어는 기록에서 제거한다.

    미정 용어는 확정할 때까지 계속 기록한다. 확정한 뒤에도 행에 없는 표기가 있으면 남긴다. 치환(`terms.with_log`)이 그 기록을 사용한다."""
    table = _applied(_load(terms.TERMS_FILE))
    decided, ignored = _listed(table), _listed(dict(table, terms=[]))
    log = _load(LOG) if LOG.exists() else {}

    def needed(en: str, ko: list) -> bool:
        row = terms.row_for(table["terms"], en)
        return not decided(en) or not ignored(en) and row is not None and bool(terms.unlisted(row, ko))

    new = {key_of(en): (en, list(ko)) for en, ko in log.items() if needed(en, ko)}
    merged = {r["version"] for r in _load(SUMMARIES)["releases"]}
    for asked in _load(PENDING)["releases"]:
        # 거부된 릴리스는 다음 실행에서 다시 판정하므로 그때 기록한다.
        if asked["version"] not in merged:
            continue
        good, bad = read_submitted(asked, _load(JUDGED_DIR / f"{asked['version']}.json"))
        for reason in bad:
            print(f"  제외한 새 용어 {asked['version']}: {reason}", file=sys.stderr)
        for en, to in good:
            if decided(en):
                continue
            spellings = new.setdefault(key_of(en), (en, []))[1]
            if to not in spellings:
                spellings.append(to)
    after = dict(sorted(new.values(), key=lambda x: x[0].lower()))
    if after != log:
        _write_json_atomic(LOG, after)
    return len(new)


# ── 제안 ──────────────────────────────────────────────────────────────────

def uses(name: str, spellings: list, items: list) -> list:
    """[(항목, {그 요약에 쓴 표기})]. 원문에 용어가 있는 항목만 반환한다. 대소문자만 다른 표기도 구분한다."""
    where = terms.source_pattern(pattern_of(name))
    # 다른 표기에 포함된 문자열은 제외한다. `@-멘션` 은 `멘션` 이 아니다.
    longest = re.compile("|".join(re.escape(s) for s in sorted(spellings, key=len, reverse=True)))
    return [(i, set(longest.findall(i["ko"]))) for i in items if where.search(i["en"])]


def candidates(name: str, spellings: list, items: list) -> dict:
    """{표기: 기존 요약에서 쓴 항목 수}. 항목 수가 많은 순서로 정렬한다.

    판정기는 원문을 그대로 쓴 표기를 제출하지 않을 수 있어 원문 이름을 항상 포함한다."""
    count = dict.fromkeys([*spellings, name], 0)
    for _, used in uses(name, list(count), items):
        for s in used:
            count[s] += 1
    return dict(sorted(count.items(), key=lambda x: -x[1]))


def row_of(name: str, spellings: list, items: list, advice: dict = None) -> dict:
    """용어표에 추가할 행. 미정 표시는 파일에 쓸 때 `_add_rows` 가 붙인다.

    제출된 표기와 원문 이름, 권장 표기를 모두 `ko` 에 기재하므로 `term` 만 수정해도 나머지 표기가 새 `term` 으로 통일된다. 모델이 확신한 권장안이 없으면 `term` 은 가장 많이 사용한 표기를 기재한 임시값이다."""
    count = candidates(name, spellings, items)
    sure = advice is not None and advice["sure"]
    term = advice["term"] if sure else next(iter(count))
    return {"term": term, "name": name, "en": pattern_of(name), "ko": sorted({**count, term: 0}, key=len, reverse=True),
            "batchim": advice["batchim"] if sure and not terms.is_korean(term) else None}


def is_split(spellings: list) -> bool:
    return len({k.lower() for k in spellings}) > 1


def check(table: dict) -> list:
    """용어표의 오류 목록. 확인 PR 에서는 테스트가 실행되지 않으므로 PR 생성과 임시 기준 적용 전에 검사한다."""
    errs, seen = [], set()
    if not isinstance(table, dict) or not isinstance(table.get("terms"), list):
        return ["terms 배열이 없음"]
    ignored = table.get("ignored", [])
    if not isinstance(ignored, list) or not all(isinstance(n, str) and n for n in ignored):
        return ["ignored 가 문자열 배열이 아님"]
    for n, r in enumerate(table["terms"], 1):
        if not isinstance(r, dict) or not all(isinstance(r.get(f), str) and r[f] for f in ("term", "en")):
            errs.append(f"{n}번째: term 과 en 은 비어 있지 않은 문자열이어야 함")
            continue
        at = r["term"]
        if set(r) - FIELDS:
            errs.append(f"{at}: 알 수 없는 필드 {', '.join(sorted(set(r) - FIELDS))}")
        if r.get("batchim") not in (None, True, False, "ㄹ"):
            errs.append(f"{at}: batchim 은 true · false · \"ㄹ\" · null 가운데 하나여야 함")
        if "undecided" in r and r["undecided"] is not True:
            errs.append(f"{at}: undecided 는 true 만 쓸 수 있음. 표기를 확정하면 필드를 삭제해야 함")
        ko = r.get("ko")
        if not isinstance(ko, list) or not ko or not all(isinstance(k, str) and k or isinstance(k, dict) and k.get("text") for k in ko):
            errs.append(f"{at}: ko 는 표기를 하나 이상 가진 배열이어야 함")
            continue
        for k in ko:
            if isinstance(k, dict) and set(k) - KO_FIELDS:
                errs.append(f"{at}: ko 의 알 수 없는 필드 {', '.join(sorted(set(k) - KO_FIELDS))}")
        for pattern in [r["en"], *(k["not_en"] for k in ko if isinstance(k, dict) and "not_en" in k)]:
            try:
                re.compile(pattern)
            except (re.error, TypeError) as e:
                errs.append(f"{at}: 정규식 오류 {pattern!r} ({e})")
        name = r.get("name", at)
        key = key_of(name) if isinstance(name, str) else ""
        if not key or key in seen:
            errs.append(f"{at}: name 이 비었거나 중복됨 {name!r}")
        seen.add(key)
    return errs


def check_all(table: dict) -> list:
    return check(table) or terms.unstable(table)


def check_file(path: Path) -> list:
    try:
        return check_all(_load(path))
    except (OSError, ValueError) as e:
        return [f"읽지 못함 ({e})"]


def _add_rows(path: Path, new: list) -> None:
    """용어마다 한 줄인 용어표의 형식을 유지하며 행을 미정으로 추가한다. PR 에는 추가한 행만 변경으로 표시된다."""
    text = path.read_text(encoding="utf-8")
    body = text.index('\n  ],', text.index('"terms"'))
    rows = "".join(f",\n    {{ {json.dumps(dict(r, undecided=True), ensure_ascii=False)[1:-1]} }}" for r in new)
    path.write_text(text[:body] + rows + text[body:], encoding="utf-8")


def _overlay(main: dict, ours: dict) -> dict:
    """main 에서 확정한 행에 PR 의 나머지 행을 더한 용어표. PR 의 용어표만 사용하면 이후 main 에 등록한 용어가 누락된다."""
    fixed = _applied(main)
    listed = _listed(fixed)
    return dict(main, terms=fixed["terms"] + [r for r in ours["terms"] if not listed(terms.name_of(r))])


def overlay(table: Path, out: Path) -> None:
    """`_overlay` 의 결과를 임시 기준으로 쓴다."""
    _write_json_atomic(out, _overlay(_load(terms.TERMS_FILE), _load(table)))


def _split(main: dict, ours: dict) -> list:
    """[(원문 이름, 표기)]. 표기가 통일되지 않았고 main 과 PR 의 용어표에 모두 없는 용어."""
    listed = _listed(main, ours)
    return [(en, ko) for en, ko in _load(LOG).items() if is_split(ko) and not listed(en)] if LOG.exists() else []


def _items() -> list:
    return [i for r in _load(SUMMARIES)["releases"] for i in r["items"]]


def ask(table: Path, out: Path) -> int:
    """모델에 물을 용어를 `out` 에 쓰고 그 수를 반환한다. 물을 용어가 없으면 파일을 쓰지 않는다."""
    main, ours = _load(terms.TERMS_FILE), _load(table)
    items, asked, errors = _items(), [], _checker(ours)[1]
    for en, ko in _split(main, ours):
        # 용어표에 추가할 수 없는 용어는 실행할 때마다 다시 수집된다. 3시간마다 모델을 호출하지 않도록 묻지 않는다.
        # 제안 단계가 오너에게 통지한다.
        if errors(row_of(en, ko, items)):
            continue
        count = {s: n for s, n in candidates(en, ko, items).items() if n or s == en}
        hit = uses(en, list(count), items)
        # 표기마다 예를 둘까지, 용어마다 여섯까지 싣는다. 시험에서 사용한 입력과 같은 분량이다.
        examples = [{"en": i["en"][:300], "ko": i["ko"]} for s in count for i in [i for i, used in hit if s in used][:2]]
        asked.append({"name": en, "candidates": count, "examples": examples[:6]})
    if asked:
        decided = {terms.name_of(r): r["term"] for r in terms.decided_rows(_overlay(main, ours))}
        _write_json_atomic(out, {"decided": decided, "terms": asked})
    return len(asked)


def _advice_error(t: dict) -> str:
    """답 하나의 오류. 없으면 빈 문자열이다. 공개 코멘트와 용어표에 싣는 값이므로 형식을 엄격하게 검사한다."""
    term, reason, batchim = t.get("term"), t.get("reason"), t.get("batchim")
    if not isinstance(term, str) or not 0 < len(term) <= MAX_LEN or term != term.strip() or UNSAFE.search(term) or not term.isprintable():
        return "표기의 형식이 잘못됨"
    if not isinstance(t.get("sure"), bool):
        return "sure 가 true · false 가 아님"
    if not (batchim is None or isinstance(batchim, bool) or batchim == "ㄹ"):
        return "batchim 의 값이 잘못됨"
    if not isinstance(reason, str) or not reason.strip() or not REASON.fullmatch(reason) or AUTOLINK.search(reason):
        return "이유가 없거나 실을 수 없는 문자가 있음"
    return ""


def read_advice(path: Path, asked: set) -> dict:
    """{원문 이름: 모델의 답}. 검사를 통과한 답만 반환한다. 파일이 없거나 형식이 잘못되어도 실패하지 않는다."""
    if path is None or not path.exists():
        return {}
    try:
        said = _load(path)["terms"]
    except (OSError, ValueError, KeyError, TypeError, RecursionError) as e:
        print(f"  권장안을 읽지 못함: {type(e).__name__}", file=sys.stderr)
        return {}
    answers = [t for t in said if isinstance(t, dict)] if isinstance(said, list) else []
    names = [t.get("name") for t in answers]
    good = {}
    for t in answers:
        name = t.get("name")
        if not isinstance(name, str) or name not in asked:
            why = "묻지 않은 용어"
        elif names.count(name) > 1:
            # 어느 답이 맞는지 알 수 없으므로 모두 제외한다.
            why = "같은 용어의 답이 둘 이상"
        else:
            why = _advice_error(t)
        if why:
            print(f"  제외한 권장안 {name!r:.60}: {why}", file=sys.stderr)
        else:
            good[name] = t
    return good


def _checker(ours: dict) -> tuple:
    """(미정 표시를 모두 제거한 행, 그 뒤에 행을 추가할 때의 오류를 반환하는 함수). 확정한 뒤에도 안전한지 검사하기 위한 것이다."""
    lifted = [{k: v for k, v in r.items() if k != "undecided"} for r in ours["terms"]]
    # 이미 있는 행의 오류는 새 용어의 오류로 보지 않는다.
    known = set(terms.unstable({"terms": lifted}))

    def errors(row: dict) -> list:
        after = {"terms": [*lifted, row]}
        return check(after) or [e for e in terms.unstable(after) if e not in known]

    return lifted, errors


def propose(table: Path, body: Path, comment: Path, advice: Path = None) -> None:
    """표기가 통일되지 않은 용어를 `table`(PR 의 용어표)에 미정으로 추가하고 PR 본문과 코멘트를 작성한다. 추가할 용어가 없으면 파일을 변경하지 않는다.

    열린 PR 에 이미 있는 용어는 변경하지 않는다. 오너가 수정한 행을 보존하기 위해서다.
    """
    main, ours = _load(terms.TERMS_FILE), _load(table)
    split, items = _split(main, ours), _items()
    said = read_advice(advice, {en for en, _ in split})
    lifted, errors = _checker(ours)
    kept, lines = [], []

    for en, ko in split:
        said_en = said.get(en)
        row = row_of(en, ko, items, said_en)
        errs = errors(row)
        if errs and said_en and said_en["sure"]:
            print(f"  제외한 권장안 {en!r}: {errs[0]}", file=sys.stderr)
            said_en = None
            row = row_of(en, ko, items)
            errs = errors(row)
        if errs:
            # 안전하게 치환할 수 없는 용어가 있어도 나머지 용어는 제안한다. propose-terms.sh 가 이 경고를 실패로 통지한다.
            print(f"::warning::용어표에 추가하지 못한 용어 {en} — {errs[0]}")
            continue
        lifted.append(row)
        kept.append(row)
        lines.append(_comment_line(en, candidates(en, ko, items), said_en))
    if kept:
        _add_rows(table, kept)
        body.write_text(BODY, encoding="utf-8")
        comment.write_text(comment_of(lines), encoding="utf-8")


def _comment_line(name: str, count: dict, advice: dict) -> str:
    term = "권장안 없음" if advice is None else f"`{advice['term']}`" if advice["sure"] else "결정 필요"
    reason = advice["reason"].strip() if advice else "-"
    return f"| `{name}` | {' · '.join(f'`{s}` {n}' for s, n in count.items())} | {term} | {reason} |"


# PR 본문과 코멘트는 명사형으로 종결한다. 자동으로 작성하는 글에도 저장소의 PR 작성 기준을 적용한다.
def comment_of(lines: list) -> str:
    return "\n".join([
        f"## 새로 추가한 용어 {len(lines)}개", "",
        "| 원문 | 기존 요약의 표기와 항목 수 | 권장 표기 | 이유 |", "| --- | --- | --- | --- |", *lines, "",
        "- 권장 표기와 이유는 모델의 의견이며 확정 전 확인 필요",
        "- `결정 필요`: 모델이 확신하지 못한 용어",
        "- `권장안 없음`: 모델이 답하지 못했거나 답이 검사를 통과하지 못한 용어",
        "- `결정 필요` 와 `권장안 없음` 용어의 `term` 은 가장 많이 사용한 표기를 기재한 임시값", "",
    ])


# 용어별 내용은 추가할 때마다 코멘트로 남긴다. 본문에 두면 오너가 용어표를 수정한 뒤에도 이전 제안이 남는다.
BODY = """요약마다 표기가 다른 용어의 용어표 등록

추가한 용어는 모두 미정이며 `"undecided": true` 를 삭제한 용어만 적용. 용어별 후보와 권장 표기는 코멘트 참고

## 처리 방법

| 결정 | `data/terms.json` 의 변경 내용 |
| --- | --- |
| 권장 표기 사용 | 해당 행의 `, "undecided": true` 삭제 |
| 다른 표기 사용 | 해당 행의 `term` 수정과 `, "undecided": true` 삭제 |
| 영어 표기 사용 | 위 변경과 함께 `batchim` 확인 또는 지정 |
| 일부 표기 유지 | `ko` 의 해당 표기를 `{ "text": "표기", "to": "표기" }` 로 변경 |
| 등록 제외 | 해당 행 삭제와 `ignored` 에 원문 이름 추가 |
| 결정 보류 | 변경 없음 |

- 공식 기능 이름은 원문 표기 사용 여부 확인 필요
- 행을 추가한 뒤에 나온 표기와 `ko` 에서 삭제한 표기도 `data/term-log.json` 에 있으면 `term` 의 표기로 변경
- 위 표기가 행의 다른 표기에 포함되면 변경에서 제외하고 요약 갱신의 로그에 경고

### `batchim`(받침)의 값

영어 표기 뒤에 올 조사(`을` · `를`)의 선택 기준

| 값 | 읽는 소리의 끝 | 예시 |
| --- | --- | --- |
| `true` | ㄹ 이외의 받침 | `@-mention` (멘션) |
| `false` | 받침 없음 | `fast mode` (패스트 모드) |
| `"ㄹ"` | ㄹ 받침 | `PR` (피알) |
| `null` | 미정 | 받침에 따라 달라지는 조사 앞에서는 표기 변경 보류 |

## 적용 시점

- merge 전에는 미정 표시를 삭제한 용어만 새 요약에 임시로 적용
- merge 후에는 다음 요약 갱신에서 기존 요약까지 변경
- 미정인 채 merge 한 용어는 적용과 재제안에서 모두 제외. 이후 `main` 의 `data/terms.json` 에서 미정 표시를 삭제하면 적용
- merge 없이 닫으면 다음 실행에서 PR 재생성
"""


def main() -> int:
    for stream in (sys.stdout, sys.stderr):
        stream.reconfigure(encoding="utf-8")
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    sub.add_parser("record")
    pr = sub.add_parser("propose")
    pr.add_argument("--body", type=Path, required=True)
    pr.add_argument("--comment", type=Path, required=True)
    pr.add_argument("--advice", type=Path, help="모델의 답. 없으면 모든 용어를 권장안 없음으로 표시한다")
    q = sub.add_parser("ask")
    q.add_argument("--out", type=Path, required=True)
    ov = sub.add_parser("overlay")
    ov.add_argument("--out", type=Path, required=True)
    for p in (pr, q, ov):
        p.add_argument("--table", type=Path, required=True, help="PR 브랜치의 용어표")
    sub.add_parser("check").add_argument("file", type=Path)
    a = ap.parse_args()

    if a.cmd == "record":
        print(f"✓ {LOG.name} — 기록한 용어 {record()}")
        return 0
    if a.cmd == "propose":
        propose(a.table, a.body, a.comment, a.advice)
        return 0
    if a.cmd == "ask":
        count = ask(a.table, a.out)
        print(f"표기를 정할 용어 {count}")
        gh = os.environ.get("GITHUB_OUTPUT")
        if gh:
            with open(gh, "a", encoding="utf-8") as f:
                f.write(f"count={count}\n")
        return 0
    if a.cmd == "overlay":
        overlay(a.table, a.out)
        return 0
    errs = check_file(a.file)
    for m in errs:
        print(f"  {m}", file=sys.stderr)
    print(f"{'✗' if errs else '✓'} {a.file.name} — 오류 {len(errs)}")
    return 1 if errs else 0


if __name__ == "__main__":
    sys.exit(main())
