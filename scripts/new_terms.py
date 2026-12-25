#!/usr/bin/env python3
"""표에 없는 새 용어를 모으고, 표기가 갈린 것만 용어표에 더한다 — 확인 PR(propose-terms.sh)이 그 변경을 오너에게 보인다.

판정기는 요약과 함께 새 용어와 그때 쓴 표기(`new_terms`)를 낸다. 모두 등록하면 릴리스 8개에 112개가 쌓이고 표기가 둘 이상으로
갈린 것은 13개였다(2026-12-24 실측). 그래서 나온 표기를 기록(data/term-log.json)해 두고 갈린 것만 올린다.

  record   판정 결과의 새 용어를 기록에 더한다 (요약 데이터는 바꾸지 않는다)
  propose  기록에서 표기가 갈린 용어를 용어표에 더하고 PR 본문을 쓴다
  check    용어표가 읽을 수 있는 형태인가

판정기의 제출은 참고 자료다 — 형식이 틀린 제출은 버리고 알릴 뿐 릴리스를 거부하지 않는다.
"""

import argparse
import json
import re
import sys
from pathlib import Path

import terms
from build import ROOT, _write_json_atomic

FIELDS = {"term", "name", "verb", "en", "ko", "find"}
KO_FIELDS = {"text", "to", "not_after", "not_before", "not_en", "search"}
MAX_LEN = 40
# 공개 PR 의 표에 백틱으로 감싸 싣는다. 이 글자가 있으면 감싼 것이 풀려 멘션이나 링크가 될 수 있다.
UNSAFE = re.compile(r"[`|<>\\\x00-\x1f\x7f]")


def _load(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def key_of(name: str) -> str:
    """같은 용어인지 가르는 이름 — 대소문자 · 하이픈 · 끝 낱말의 복수형을 구별하지 않는다."""
    key = re.sub(r"[\s-]+", " ", name.strip().lower())
    return key[:-1] if re.search(r"[^s]s$", key) else key


def pattern_of(name: str) -> str:
    """원문에서 그 용어를 알아보는 정규식 — 띄어쓰기와 하이픈, 단수와 복수를 함께 본다."""
    words = [re.escape(w) for w in re.split(r"[\s-]+", name.strip())]
    last = words[-1]
    if re.search(r"[^aeiou]y$", last):
        last = last[:-1] + "(y|ies)"
    elif re.search(r"(s|x|ch|sh)$", last):
        # 복수형으로 낸 용어(`usage limits`)는 단수형 원문도 찾는다.
        last += "?" if re.search(r"[^s]s$", last) else "(es)?"
    else:
        last += "s?"
    return "[- ]".join([*words[:-1], last])


def _finder(pattern: str) -> re.Pattern:
    return re.compile(rf"(?<![A-Za-z])(?:{pattern})(?![A-Za-z])", re.I)


def _decided(*tables: dict):
    """등록했거나 등록하지 않기로 한 용어인가를 답하는 함수."""
    ignored = {key_of(n) for t in tables for n in t.get("ignored", [])}
    names = {key_of(r.get("name", r["term"])) for t in tables for r in t["terms"]}
    patterns = [re.compile(r["en"], re.I) for t in tables for r in t["terms"]]
    return lambda name: key_of(name) in ignored | names or any(p.fullmatch(name) for p in patterns)


# ── 모으기 ────────────────────────────────────────────────────────────────

def read_submitted(asked: dict, answer: dict) -> tuple:
    """([(원문 이름, 표기)], [버린 제출과 이유]). 실제 요약에 쓴 표기만 받는다."""
    said = answer.get("new_terms", [])
    if not isinstance(said, list):
        return [], ["배열이 아님"]
    ko = {i["n"]: i["ko"] for i in answer["items"]}
    good, bad = [], []
    for t in said:
        pair = (t.get("en"), t.get("ko")) if isinstance(t, dict) else (None, None)
        if not all(isinstance(x, str) and 0 < len(x.strip()) <= MAX_LEN and not UNSAFE.search(x) for x in pair):
            bad.append(f"형식이 틀림: {t!r:.80}")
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
    """병합한 릴리스의 새 용어를 기록에 더한다. 표가 이미 정한 용어는 기록에서도 뺀다."""
    decided = _decided(_load(table))
    log = _load(log_file) if log_file.exists() else {}
    merged = {r["version"] for r in _load(summaries)["releases"]}
    # 표기 목록은 복사한다 — 그대로 쓰면 더한 표기가 log 에도 생겨, 아래 비교가 바뀐 것이 없다고 본다.
    new = {k: dict(v, ko=list(v["ko"])) for k, v in log.items() if not decided(v["en"])}
    for asked in _load(pending)["releases"]:
        # 거부된 릴리스는 다음 실행이 다시 판정하므로 그때 기록한다.
        if asked["version"] not in merged:
            continue
        good, bad = read_submitted(asked, _load(judged_dir / f"{asked['version']}.json"))
        for reason in bad:
            print(f"  받지 않은 새 용어 {asked['version']}: {reason}", file=sys.stderr)
        for en, to in good:
            if decided(en):
                continue
            spellings = new.setdefault(key_of(en), {"en": en, "ko": []})["ko"]
            if to not in spellings:
                spellings.append(to)
    new = dict(sorted(new.items()))
    if new != log:
        _write_json_atomic(log_file, new)
    return len(new)


# ── 올리기 ────────────────────────────────────────────────────────────────

def usage(name: str, spellings: list, items: list) -> dict:
    """{표기: 기존 요약에서 쓴 항목 수}. 많이 쓴 것부터. 대소문자만 다른 표기는 각각 센다."""
    where = _finder(pattern_of(name))
    kos = [i["ko"] for i in items if where.search(i["en"])]
    # 다른 표기의 일부로 든 것은 세지 않는다 — `@-멘션` 은 `멘션` 이 아니다.
    longest = re.compile("|".join(re.escape(s) for s in sorted(spellings, key=len, reverse=True)))
    count = dict.fromkeys(spellings, 0)
    for ko in kos:
        for s in set(longest.findall(ko)):
            count[s] += 1
    return dict(sorted(count.items(), key=lambda x: -x[1]))


def row_of(entry: dict, items: list) -> dict:
    """용어표에 더할 줄. 나온 표기를 모두 `ko` 에 적어, 오너가 `term` 만 고쳐도 나머지가 그 표기로 바뀐다."""
    name = entry["en"]
    count = usage(name, entry["ko"], items)
    return {"term": next(iter(count)), "name": name, "en": pattern_of(name),
            "ko": sorted(entry["ko"], key=len, reverse=True)}


def is_split(entry: dict) -> bool:
    return len({k.lower() for k in entry["ko"]}) > 1


def check(table: dict) -> list:
    """용어표의 오류. 확인 PR 은 테스트가 실행되지 않으므로 열거나 임시 기준으로 쓰기 전에 본다."""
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
    """맞춘 표기를 다시 맞추면 또 바뀌는 용어 — `한도` 를 `사용 한도` 로 바꾸는 줄은 실행할 때마다 `사용` 을 덧붙인다."""
    # 같은 자리의 표를 고쳐 가며 다시 볼 수 있어 앞서 읽은 것을 버린다.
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
    """용어표의 모양(용어마다 한 줄)을 지킨다 — PR 에서 더한 줄만 보이게 한다."""
    text = path.read_text(encoding="utf-8")
    body = text.index('\n  ],', text.index('"terms"'))
    rows = "".join(f",\n    {{ {json.dumps(r, ensure_ascii=False)[1:-1]} }}" for r in new)
    path.write_text(text[:body] + rows + text[body:], encoding="utf-8")


def propose(log_file: Path, main_table: Path, table: Path, summaries: Path, body: Path) -> list:
    """표기가 갈린 용어를 `table`(PR 의 용어표)에 더한다. 더한 용어의 이름을 돌려준다.

    이미 열린 PR 에 있는 용어는 건드리지 않는다 — 오너가 고친 줄을 되돌리지 않기 위해서다.
    """
    main, ours = _load(main_table), _load(table)
    decided = _decided(main, ours)
    items = [i for r in _load(summaries)["releases"] for i in r["items"]]
    rows = [row_of(e, items) for e in _load(log_file).values() if is_split(e) and not decided(e["en"])]
    if not rows:
        return []
    before = table.read_text(encoding="utf-8")
    _add_rows(table, rows)
    # 스스로를 품은 표기처럼 안전하게 바꿀 수 없는 용어 하나가 나머지까지 막지 않게 한다.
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
                print(f"::warning::용어표에 더하지 못한 용어 {r['name']} — {why[0]}")
            else:
                kept.append(r)
        rows = kept
    if rows:
        in_main = _decided(main)
        added = [r for r in _load(table)["terms"] if not in_main(r.get("name", r["term"]))]
        body.write_text(body_of(added, items), encoding="utf-8")
    return [r["name"] for r in rows]


def body_of(rows: list, items: list) -> str:
    lines = []
    for r in rows:
        name = r.get("name", r["term"])
        spellings = [k["text"] if isinstance(k, dict) else k for k in r["ko"]]
        # 원문 표기는 쓰인 적이 없어도 보인다 — 공식 기능 이름은 번역하지 않는 것이 원칙이라 늘 고를 수 있어야 한다.
        if name.lower() not in {s.lower() for s in spellings}:
            spellings.append(name)
        count = usage(name, list(dict.fromkeys([r["term"], *spellings])), items)
        lines.append(f"| `{name}` | `{r['term']}` | {' · '.join(f'`{s}` {n}' for s, n in count.items())} |")
    return "\n".join([
        "요약마다 표기가 갈린 용어를 용어표에 더하는 PR", "",
        "## 정할 용어", "",
        "| 원문 | 제안 | 기존 요약의 표기와 항목 수 |", "| --- | --- | --- |", *lines, "",
        "제안은 기존 요약에서 가장 많이 쓴 표기다. 공식 기능 이름이면 원문 표기가 맞는지 확인이 필요하다.", "",
        "## 처리 방법", "",
        "- 제안대로 쓰려면 그대로 merge 한다. 다음 요약 갱신에서 예전 요약까지 그 표기로 바뀐다",
        "- 다른 표기를 쓰려면 `data/terms.json` 에서 그 줄의 `term` 만 고친다",
        "- 영어 표기를 고르면 `ko` 의 첫 한글 표기를 받침 유무가 같은 말로 둔다. 조사를 고르는 기준이다",
        "- 등록하지 않으려면 그 줄을 지우고 원문 이름을 `ignored` 에 적는다. 다시 올라오지 않는다",
        "- merge 하지 않고 닫기만 하면 다음 실행에서 다시 열린다", "",
        "merge 하기 전에도 새 요약은 이 PR 의 표기를 임시로 따른다.", "",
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
    for p in (rc, pr):
        p.add_argument("--summaries", type=Path, default=data / "summaries.json")
        p.add_argument("--main-table", type=Path, default=terms.TERMS_FILE)
        p.add_argument("--log", type=Path, default=data / "term-log.json")
    sub.add_parser("check").add_argument("file", type=Path)
    a = ap.parse_args()

    if a.cmd == "record":
        n = record(a.pending, a.judged_dir, a.summaries, a.main_table, a.log)
        print(f"✓ {a.log.name} — 기록한 용어 {n}")
        return 0
    if a.cmd == "propose":
        # 더한 용어만 표준 출력에 낸다 — propose-terms.sh 가 비었는지를 본다.
        for name in propose(a.log, a.main_table, a.table, a.summaries, a.body):
            print(name)
        return 0
    errs = check_file(a.file)
    for m in errs:
        print(f"  {m}", file=sys.stderr)
    print(f"{'✗' if errs else '✓'} {a.file.name} — 오류 {len(errs)}")
    return 1 if errs else 0


if __name__ == "__main__":
    sys.exit(main())
