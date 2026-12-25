#!/usr/bin/env python3
"""용어표에 없는 새 용어를 수집하고 표기가 갈린 용어만 용어표에 추가한다. 확인 PR(propose-terms.sh)이 그 변경을 제시한다.

판정기는 요약과 함께 새 용어와 사용한 표기(`new_terms`)를 제출한다. 릴리스 8개에서 새 용어는 모두 112개였고 표기가 둘 이상으로
갈린 용어는 13개였다(2026-12-24 실측). 따라서 제출된 표기를 data/term-log.json 에 기록하고 표기가 갈린 용어만 제안한다.

  record   판정 결과의 새 용어를 기록에 추가한다 (요약 데이터는 바꾸지 않는다)
  propose  기록에서 표기가 갈린 용어를 용어표에 추가하고 PR 본문을 작성한다
  overlay  main 의 용어표와 PR 의 용어를 합친 임시 기준을 쓴다
  check    용어표의 형식을 검사한다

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


def _finder(pattern: str) -> re.Pattern:
    return re.compile(rf"(?<![A-Za-z])(?:{pattern})(?![A-Za-z])", re.I)


def _decided(*tables: dict):
    """등록했거나 등록하지 않기로 한 용어인지 판별하는 함수를 반환한다."""
    ignored = {key_of(n) for t in tables for n in t.get("ignored", [])}
    names = {key_of(r.get("name", r["term"])) for t in tables for r in t["terms"]}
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
        where = _finder(pattern_of(en))
        used = [ko[i["n"]] for i in asked["items"] if where.search(i["en"])]
        if any(to.lower() in k.lower() for k in used):
            good.append((en, to))
        else:
            bad.append(f"{en}→{to}: " + ("요약에 없는 표기" if used else "원문에 없는 용어"))
    return good, bad


def record(pending: Path, judged_dir: Path, summaries: Path, table: Path, log_file: Path) -> int:
    """병합한 릴리스의 새 용어를 기록에 추가한다. 용어표에서 이미 결정한 용어는 기록에서 제거한다."""
    decided = _decided(_load(table))
    log = _load(log_file) if log_file.exists() else {}
    new = {key_of(en): (en, list(ko)) for en, ko in log.items() if not decided(en)}
    merged = {r["version"] for r in _load(summaries)["releases"]}
    for asked in _load(pending)["releases"]:
        # 거부된 릴리스는 다음 실행에서 다시 판정하므로 그때 기록한다.
        if asked["version"] not in merged:
            continue
        good, bad = read_submitted(asked, _load(judged_dir / f"{asked['version']}.json"))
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
        _write_json_atomic(log_file, after)
    return len(new)


# ── 제안 ──────────────────────────────────────────────────────────────────

def usage(name: str, spellings: list, items: list) -> dict:
    """{표기: 기존 요약에서 쓴 항목 수}. 항목 수가 많은 순서로 정렬한다. 대소문자만 다른 표기도 구분하여 집계한다."""
    where = _finder(pattern_of(name))
    kos = [i["ko"] for i in items if where.search(i["en"])]
    # 다른 표기에 포함된 문자열은 집계하지 않는다. `@-멘션` 은 `멘션` 이 아니다.
    longest = re.compile("|".join(re.escape(s) for s in sorted(spellings, key=len, reverse=True)))
    count = dict.fromkeys(spellings, 0)
    for ko in kos:
        for s in set(longest.findall(ko)):
            count[s] += 1
    return dict(sorted(count.items(), key=lambda x: -x[1]))


def row_of(name: str, spellings: list, items: list) -> dict:
    """용어표에 추가할 행. 제출된 표기를 모두 `ko` 에 기재하므로 `term` 만 수정해도 나머지 표기가 새 `term` 으로 통일된다."""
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


def unstable(path: Path) -> list:
    """치환 결과에 치환을 다시 적용하면 값이 달라지는 용어. 예를 들어 `한도` 를 `사용 한도` 로 바꾸는 행은 실행할 때마다 `사용` 을 추가한다."""
    # 같은 경로의 용어표가 수정된 뒤 다시 검사될 수 있으므로 캐시를 비운다.
    terms._terms.cache_clear()
    bad = []
    for r in _load(path)["terms"]:
        name = r.get("name", r["term"])
        got = terms.normalize(r["term"], name, path)
        if got != r["term"]:
            bad.append(f"{r['term']}: 다시 맞추면 {got!r} 로 바뀜")
    return bad


def check_file(path: Path) -> list:
    try:
        table = _load(path)
    except (OSError, ValueError) as e:
        return [f"읽지 못함 ({e})"]
    return check(table) or unstable(path)


def _add_rows(path: Path, new: list) -> None:
    """용어마다 한 줄인 용어표의 형식을 유지하며 행을 추가한다. PR 에는 추가한 행만 변경으로 표시된다."""
    text = path.read_text(encoding="utf-8")
    body = text.index('\n  ],', text.index('"terms"'))
    rows = "".join(f",\n    {{ {json.dumps(r, ensure_ascii=False)[1:-1]} }}" for r in new)
    path.write_text(text[:body] + rows + text[body:], encoding="utf-8")


def propose(log_file: Path, main_table: Path, table: Path, summaries: Path, body: Path) -> list:
    """표기가 갈린 용어를 `table`(PR 의 용어표)에 추가하고 추가한 용어의 이름을 반환한다.

    열린 PR 에 이미 있는 용어는 변경하지 않는다. 오너가 수정한 행을 보존하기 위해서다.
    """
    main, ours = _load(main_table), _load(table)
    decided = _decided(main, ours)
    items = [i for r in _load(summaries)["releases"] for i in r["items"]]
    rows = [row_of(en, ko, items) for en, ko in _load(log_file).items() if is_split(ko) and not decided(en)]
    if not rows:
        return []
    before = table.read_text(encoding="utf-8")
    _add_rows(table, rows)
    # 안전하게 치환할 수 없는 용어가 있어도 나머지 용어는 제안한다. 추가하지 못한 용어는 propose-terms.sh 가 실패로 통지한다.
    broken = check_file(table)
    if broken:
        table.write_text(before, encoding="utf-8")
        kept = []
        for r in rows:
            last = table.read_text(encoding="utf-8")
            _add_rows(table, [r])
            why = check_file(table)
            if why:
                table.write_text(last, encoding="utf-8")
                print(f"::warning::용어표에 추가하지 못한 용어 {r['name']} — {why[0]}")
            else:
                kept.append(r)
        rows = kept
    if rows:
        in_main = _decided(main)
        added = [r for r in _load(table)["terms"] if not in_main(r.get("name", r["term"]))]
        body.write_text(body_of(added, items), encoding="utf-8")
    return [r["name"] for r in rows]


def overlay(main_table: Path, table: Path, out: Path) -> None:
    """main 의 용어표에 PR 이 추가한 행을 더한 임시 기준을 쓴다. PR 의 용어표만 사용하면 이후 main 에 등록한 용어가 누락된다."""
    main = _load(main_table)
    decided = _decided(main)
    extra = [r for r in _load(table)["terms"] if not decided(r.get("name", r["term"]))]
    _write_json_atomic(out, dict(main, terms=main["terms"] + extra))


def body_of(rows: list, items: list) -> str:
    lines = []
    for r in rows:
        name = r.get("name", r["term"])
        spellings = [k["text"] if isinstance(k, dict) else k for k in r["ko"]]
        # 사용된 적이 없는 원문 표기도 표시한다. 공식 기능 이름은 번역하지 않는 것이 원칙이므로 항상 선택할 수 있어야 한다.
        if name.lower() not in {s.lower() for s in spellings}:
            spellings.append(name)
        count = usage(name, list(dict.fromkeys([r["term"], *spellings])), items)
        lines.append(f"| `{name}` | `{r['term']}` | {' · '.join(f'`{s}` {n}' for s, n in count.items())} |")
    return "\n".join([
        "요약마다 표기가 갈린 용어를 용어표에 추가하는 PR", "",
        "## 정할 용어", "",
        "| 원문 | 제안 | 기존 요약의 표기와 항목 수 |", "| --- | --- | --- |", *lines, "",
        "제안은 기존 요약에서 가장 많이 사용한 표기다. 공식 기능 이름이면 원문 표기가 맞는지 확인이 필요하다.", "",
        "## 처리 방법", "",
        "- 제안을 승인하려면 그대로 merge 한다. 다음 요약 갱신에서 기존 요약에도 그 표기가 적용된다",
        "- 다른 표기를 사용하려면 `data/terms.json` 에서 해당 행의 `term` 만 수정한다",
        "- 영어 표기를 사용하려면 `batchim` 을 지정한다. 읽는 소리에 받침이 있으면 `true`, 없으면 `false`, ㄹ 받침이면 `\"ㄹ\"` 이다. `null` 이면 `을` · `를` 처럼 받침에 따라 달라지는 조사 앞의 표기는 바뀌지 않는다",
        "- `ko` 에 없는 표기로 정했다가 다시 바꾸면 이전 표기를 `ko` 에 추가한다. 그 사이에 작성된 요약도 바꾸기 위해서다",
        "- 등록하지 않으려면 해당 행을 삭제하고 원문 이름을 `ignored` 에 추가한다. 이후에는 제안되지 않는다",
        "- merge 하지 않고 닫으면 다음 실행에서 PR 이 다시 생성된다", "",
        "merge 하기 전에도 새 요약에는 이 PR 의 표기가 임시로 적용된다.", "",
    ])


def main() -> int:
    for stream in (sys.stdout, sys.stderr):
        stream.reconfigure(encoding="utf-8")
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    data = ROOT / "data"

    rc = sub.add_parser("record")
    rc.add_argument("--pending", type=Path, default=data / "pending.json")
    rc.add_argument("--judged-dir", type=Path, default=data / "judged")
    pr = sub.add_parser("propose")
    pr.add_argument("--table", type=Path, required=True, help="PR 브랜치의 용어표")
    pr.add_argument("--body", type=Path, required=True)
    ov = sub.add_parser("overlay")
    ov.add_argument("--table", type=Path, required=True, help="PR 브랜치의 용어표")
    ov.add_argument("--out", type=Path, required=True)
    for p in (rc, pr, ov):
        p.add_argument("--main-table", type=Path, default=terms.TERMS_FILE)
    for p in (rc, pr):
        p.add_argument("--summaries", type=Path, default=data / "summaries.json")
        p.add_argument("--log", type=Path, default=data / "term-log.json")
    sub.add_parser("check").add_argument("file", type=Path)
    a = ap.parse_args()

    if a.cmd == "record":
        n = record(a.pending, a.judged_dir, a.summaries, a.main_table, a.log)
        print(f"✓ {a.log.name} — 기록한 용어 {n}")
        return 0
    if a.cmd == "propose":
        # 표준 출력에는 추가한 용어와 경고만 출력한다. propose-terms.sh 가 이 출력으로 추가 여부를 판단한다.
        for name in propose(a.log, a.main_table, a.table, a.summaries, a.body):
            print(name)
        return 0
    if a.cmd == "overlay":
        overlay(a.main_table, a.table, a.out)
        return 0
    errs = check_file(a.file)
    for m in errs:
        print(f"  {m}", file=sys.stderr)
    print(f"{'✗' if errs else '✓'} {a.file.name} — 오류 {len(errs)}")
    return 1 if errs else 0


if __name__ == "__main__":
    sys.exit(main())
