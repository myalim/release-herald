#!/usr/bin/env python3
"""용어표에 없는 새 용어를 수집하고 표기가 갈린 용어만 용어표에 추가한다. 확인 PR(propose-terms.sh)이 그 변경을 제시한다.

판정기는 요약과 함께 새 용어와 사용한 표기(`new_terms`)를 제출한다. 릴리스 8개에서 새 용어는 모두 112개였고 표기가 둘 이상으로
갈린 용어는 13개였다(2026-12-24 실측). 따라서 제출된 표기를 data/term-log.json 에 기록하고 표기가 갈린 용어만 제안한다.

  record   판정 결과의 새 용어를 기록에 추가한다 (요약 데이터는 바꾸지 않는다)
  propose  기록에서 표기가 갈린 용어를 용어표에 추가하고 PR 본문을 작성한다
  overlay  main 의 용어표와 PR 의 용어를 합친 임시 기준을 쓴다
  check    용어표의 형식과 다시 치환해도 결과가 같은지를 검사한다

판정기의 제출은 참고 자료다. 형식이 잘못된 제출은 제외하고 로그에 남기며 릴리스는 거부하지 않는다.
"""

import argparse
import json
import re
import sys
from pathlib import Path

import terms
from build import ROOT, _write_json_atomic

FIELDS = {"term", "name", "verb", "en", "ko", "find", "batchim"}
KO_FIELDS = {"text", "to", "not_after", "not_before", "not_en", "search"}
MAX_LEN = 40
DATA = ROOT / "data"
SUMMARIES, LOG = DATA / "summaries.json", DATA / "term-log.json"
PENDING, JUDGED_DIR = DATA / "pending.json", DATA / "judged"
# 공개 PR 의 표에는 용어를 백틱으로 감싸 표시한다. 이 문자가 포함되면 코드 표기가 중단되어 멘션이나 링크로 해석될 수 있다.
UNSAFE = re.compile(r"[`|<>\\\x00-\x1f\x7f]")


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


def _decided(*tables: dict):
    """등록했거나 등록하지 않기로 한 용어인지 판별하는 함수를 반환한다."""
    ignored = {key_of(n) for t in tables for n in t.get("ignored", [])}
    names = {key_of(terms.name_of(r)) for t in tables for r in t["terms"]}
    patterns = [re.compile(r["en"], re.I) for t in tables for r in t["terms"]]
    return lambda name: key_of(name) in ignored | names or any(p.fullmatch(name) for p in patterns)


# ── 수집 ──────────────────────────────────────────────────────────────────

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
    """병합한 릴리스의 새 용어를 기록에 추가한다. 용어표에서 이미 결정한 용어는 기록에서 제거한다."""
    decided = _decided(_load(terms.TERMS_FILE))
    log = _load(LOG) if LOG.exists() else {}
    new = {key_of(en): (en, list(ko)) for en, ko in log.items() if not decided(en)}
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

def usage(name: str, spellings: list, items: list) -> dict:
    """{표기: 기존 요약에서 쓴 항목 수}. 항목 수가 많은 순서로 정렬한다. 대소문자만 다른 표기도 구분하여 집계한다."""
    where = terms.source_pattern(pattern_of(name))
    kos = [i["ko"] for i in items if where.search(i["en"])]
    # 다른 표기에 포함된 문자열은 집계하지 않는다. `@-멘션` 은 `멘션` 이 아니다.
    longest = re.compile("|".join(re.escape(s) for s in sorted(spellings, key=len, reverse=True)))
    count = dict.fromkeys(spellings, 0)
    for ko in kos:
        for s in set(longest.findall(ko)):
            count[s] += 1
    return dict(sorted(count.items(), key=lambda x: -x[1]))


def row_of(name: str, spellings: list, items: list) -> dict:
    """용어표에 추가할 행. 제출된 표기와 원문 이름을 모두 `ko` 에 기재하므로 `term` 만 수정해도 나머지 표기가 새 `term` 으로 통일된다."""
    # 판정기는 원문을 그대로 쓴 표기를 제출하지 않을 수 있다. 원문 이름을 제외하면 가장 많이 사용한 표기를 잘못 고른다.
    spellings = list(dict.fromkeys([*spellings, name]))
    count = usage(name, spellings, items)
    return {"term": next(iter(count)), "name": name, "en": pattern_of(name),
            "ko": sorted(spellings, key=len, reverse=True), "batchim": None}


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
            errs.append(f"{at}: 모르는 필드 {', '.join(sorted(set(r) - FIELDS))}")
        if r.get("batchim") not in (None, True, False, "ㄹ"):
            errs.append(f"{at}: batchim 은 true · false · \"ㄹ\" · null 가운데 하나여야 함")
        ko = r.get("ko")
        if not isinstance(ko, list) or not ko or not all(isinstance(k, str) and k or isinstance(k, dict) and k.get("text") for k in ko):
            errs.append(f"{at}: ko 는 표기를 하나 이상 가진 배열이어야 함")
            continue
        for k in ko:
            if isinstance(k, dict) and set(k) - KO_FIELDS:
                errs.append(f"{at}: ko 의 모르는 필드 {', '.join(sorted(set(k) - KO_FIELDS))}")
        for pattern in [r["en"], *(k["not_en"] for k in ko if isinstance(k, dict) and "not_en" in k)]:
            try:
                re.compile(pattern)
            except (re.error, TypeError) as e:
                errs.append(f"{at}: 정규식 오류 {pattern!r} ({e})")
        name = r.get("name", at)
        key = key_of(name) if isinstance(name, str) else ""
        if not key or key in seen:
            errs.append(f"{at}: name 이 비었거나 겹침 {name!r}")
        seen.add(key)
    return errs


def unstable(table: dict) -> list:
    """치환 결과에 치환을 다시 적용하면 값이 달라지는 용어. 이런 용어가 있으면 요약이 실행할 때마다 바뀐다."""
    compiled = terms.compile_terms(table)
    again = ((r["term"], terms.normalize(r["term"], terms.name_of(r), compiled)) for r in table["terms"])
    return [f"{term}: 다시 맞추면 {got!r} 로 바뀜" for term, got in again if got != term]


def check_all(table: dict) -> list:
    return check(table) or unstable(table)


def check_file(path: Path) -> list:
    try:
        return check_all(_load(path))
    except (OSError, ValueError) as e:
        return [f"읽지 못함 ({e})"]


def _add_rows(path: Path, new: list) -> None:
    """용어마다 한 줄인 용어표의 형식을 유지하며 행을 추가한다. PR 에는 추가한 행만 변경으로 표시된다."""
    text = path.read_text(encoding="utf-8")
    body = text.index('\n  ],', text.index('"terms"'))
    rows = "".join(f",\n    {{ {json.dumps(r, ensure_ascii=False)[1:-1]} }}" for r in new)
    path.write_text(text[:body] + rows + text[body:], encoding="utf-8")


def _added(main: dict, ours: dict) -> list:
    """PR 의 용어표에만 있는 행."""
    decided = _decided(main)
    return [r for r in ours["terms"] if not decided(terms.name_of(r))]


def propose(table: Path, body: Path) -> None:
    """표기가 갈린 용어를 `table`(PR 의 용어표)에 추가하고 PR 본문을 작성한다. 추가할 용어가 없으면 파일을 변경하지 않는다.

    열린 PR 에 이미 있는 용어는 변경하지 않는다. 오너가 수정한 행을 보존하기 위해서다.
    """
    main, ours = _load(terms.TERMS_FILE), _load(table)
    decided = _decided(main, ours)
    items = [i for r in _load(SUMMARIES)["releases"] for i in r["items"]]
    kept = []
    for en, ko in _load(LOG).items():
        if not is_split(ko) or decided(en):
            continue
        row = row_of(en, ko, items)
        errs = check_all(dict(ours, terms=[*ours["terms"], row]))
        if errs:
            # 안전하게 치환할 수 없는 용어가 있어도 나머지 용어는 제안한다. propose-terms.sh 가 이 경고를 실패로 통지한다.
            print(f"::warning::용어표에 추가하지 못한 용어 {en} — {errs[0]}")
            continue
        ours["terms"].append(row)
        kept.append(row)
    if kept:
        _add_rows(table, kept)
        body.write_text(body_of(_added(main, ours), items), encoding="utf-8")


def overlay(table: Path, out: Path) -> None:
    """main 의 용어표에 PR 이 추가한 행을 더한 임시 기준을 쓴다. PR 의 용어표만 사용하면 이후 main 에 등록한 용어가 누락된다."""
    main = _load(terms.TERMS_FILE)
    _write_json_atomic(out, dict(main, terms=main["terms"] + _added(main, _load(table))))


def body_of(rows: list, items: list) -> str:
    lines = []
    for r in rows:
        name = terms.name_of(r)
        spellings = [k["text"] if isinstance(k, dict) else k for k in r["ko"]]
        # 사용된 적이 없는 원문 표기도 표시한다. 공식 기능 이름은 번역하지 않는 것이 원칙이므로 항상 선택할 수 있어야 한다.
        count = usage(name, list(dict.fromkeys([r["term"], *spellings, name])), items)
        lines.append(f"| `{name}` | `{r['term']}` | {' · '.join(f'`{s}` {n}' for s, n in count.items())} |")
    # PR 본문은 명사형으로 종결한다. 자동으로 작성하는 본문에도 저장소의 PR 작성 기준을 적용한다.
    return "\n".join([
        "요약마다 표기가 다른 용어의 용어표 등록", "",
        "## 정할 용어", "",
        "| 원문 | 제안 | 기존 요약의 표기와 항목 수 |", "| --- | --- | --- |", *lines, "",
        "- 기존 요약에서 가장 많이 사용한 표기를 제안",
        "- 공식 기능 이름은 원문 표기 사용 여부 확인 필요", "",
        "## 처리 방법", "",
        "| 결정 | `data/terms.json` 의 변경 내용 |", "| --- | --- |",
        "| 제안 승인 | 변경 없이 merge |",
        "| 다른 한국어 표기 사용 | 해당 행의 `term` 수정 |",
        "| 영어 표기 사용 | 해당 행의 `term` 확인 또는 수정과 `batchim` 지정 |",
        "| 등록 제외 | 해당 행 삭제와 `ignored` 에 원문 이름 추가 |", "",
        "### `batchim`(받침)의 값", "",
        "영어 표기 뒤에 올 조사(`을` · `를`)의 선택 기준", "",
        "| 값 | 읽는 소리의 끝 | 예시 |", "| --- | --- | --- |",
        "| `true` | ㄹ 이외의 받침 | `@-mention` (멘션) |",
        "| `false` | 받침 없음 | `fast mode` (패스트 모드) |",
        "| `\"ㄹ\"` | ㄹ 받침 | `PR` (피알) |",
        "| `null` | 미정 | 받침에 따라 달라지는 조사 앞에서는 표기 변경 보류 |", "",
        "## 적용 시점", "",
        "- merge 전에는 새 요약에만 이 PR 의 표기를 임시로 적용",
        "- merge 후에는 다음 요약 갱신에서 기존 요약까지 변경",
        "- merge 없이 닫으면 다음 실행에서 PR 재생성", "",
    ])


def main() -> int:
    for stream in (sys.stdout, sys.stderr):
        stream.reconfigure(encoding="utf-8")
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    sub.add_parser("record")
    pr = sub.add_parser("propose")
    pr.add_argument("--body", type=Path, required=True)
    ov = sub.add_parser("overlay")
    ov.add_argument("--out", type=Path, required=True)
    for p in (pr, ov):
        p.add_argument("--table", type=Path, required=True, help="PR 브랜치의 용어표")
    sub.add_parser("check").add_argument("file", type=Path)
    a = ap.parse_args()

    if a.cmd == "record":
        print(f"✓ {LOG.name} — 기록한 용어 {record()}")
        return 0
    if a.cmd == "propose":
        propose(a.table, a.body)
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
