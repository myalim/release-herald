#!/usr/bin/env python3
"""새 용어가 릴리스마다 얼마나 쌓이는지, 표기가 어디서 갈리는지 잰다 — 이어지는 릴리스를 한 번씩 판정한 결과를 읽는다.

두 규칙을 같은 결과에 오래된 릴리스부터 적용한다. 한 번 올린 용어는 등록이나 제외로 처리돼 다시 올라오지 않는다고 본다.
  모두     처음 나온 용어를 바로 올린다
  갈린 것  그때까지 나온 표기가 둘 이상이 된 용어만 올린다

합격선은 없고 목록을 보고 정한다. 표기는 대소문자만 다르면 같은 것으로, 띄어쓰기가 다르면 다른 것으로 센다.
"""

import argparse
import itertools
import json
import re
import sys
from collections import defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from trial import build, submitted, terms  # noqa: E402


def read(pending: Path, judged: Path) -> tuple:
    """({버전: [{용어: (원문 이름, 표기)}, … 조각마다]}, 표기 확인 결과, 못 받은 판정, 표에 있는데 낸 용어)"""
    chunks, checks, failed, known = {}, [], [], []
    table = [p for _, _, p, _ in terms._terms()]
    order = sorted((d for d in pending.iterdir() if d.is_dir()), key=lambda d: [int(n) for n in d.name[1:].split(".")])
    for d in order:
        chunks[d.name] = []
        files = sorted(d.glob("*.json"))
        parts = [json.loads(f.read_text(encoding="utf-8")) for f in files]
        _, reason = build.read_judged(dict(parts[0], items=[i for p in parts for i in p["items"]]), judged / f"{d.name}.json")
        if reason:
            failed.append(f"- {d.name}: {reason}")
            continue
        for f, asked in zip(files, parts):
            answer = judged / "parts" / f.name if "@" in f.stem else judged / f.name
            new = submitted(answer)
            if new is None:
                failed.append(f"- {f.stem}: 새 용어의 형식이 틀림")
                continue
            ko = {i["n"]: i["ko"] for i in json.loads(answer.read_text(encoding="utf-8"))["items"]}
            said = {}
            for t in new:
                name, to = t["en"].strip(), str(t.get("ko", "")).strip()
                if any(p.fullmatch(name) for p in table):
                    known.append(f"{f.stem} {name}")
                    continue
                said[re.sub(r"[\s-]+", " ", name.lower())] = (name, to)
                where = re.compile(rf"(?<![A-Za-z]){re.escape(name)}(?:s|es)?(?![A-Za-z])", re.I)
                used = [ko[i["n"]] for i in asked["items"] if where.search(i["en"])]
                checks.append((f.stem, name, to, used))
            chunks[d.name].append(said)
    return chunks, checks, failed, known


def spelled(kos) -> set:
    return {k.lower() for k in kos}


def report(pending: Path, judged: Path) -> tuple:
    chunks, checks, failed, known = read(pending, judged)
    if failed:
        return "\n".join(["## 받지 못한 판정 — 다시 받기 전에는 세지 않는다", "", *failed, ""]), 1

    seen, first, raised = defaultdict(list), {}, {}
    rows, lists = [], []
    for v, parts in chunks.items():
        fresh, split = [], []
        for said in parts:
            for key, (name, to) in said.items():
                if key not in first:
                    first[key] = v
                    fresh.append(f"{name}→{to}")
                seen[key].append((v, to))
        for key in dict.fromkeys(k for said in parts for k in said):
            if key not in raised and len(spelled(t for _, t in seen[key])) > 1:
                raised[key] = v
                split.append(f"{key} ({' / '.join(dict.fromkeys(t for _, t in seen[key]))})")
        rows.append(f"| {v} | {sum(map(len, parts))} | {len(fresh)} | {len(split)} |")
        lists += [f"### {v}", "", f"- 모두: {', '.join(fresh) or '없음'}", f"- 갈린 것: {', '.join(split) or '없음'}", ""]
    never = {k: s for k, s in seen.items() if k not in raised}
    again = {k: s for k, s in never.items() if len(s) > 1}

    # 같은 용어를 낸 조각 둘씩 견준다 — 릴리스 안과 밖의 비율이 비슷하면 조각을 나눈 탓이 아니라 부를 때마다 갈리는 것이다.
    pairs = {True: [0, 0], False: [0, 0]}
    for uses in seen.values():
        for (v, x), (w, y) in itertools.combinations(uses, 2):
            pairs[v == w][0] += x.lower() != y.lower()
            pairs[v == w][1] += 1
    inner = []
    for v, parts in chunks.items():
        both = defaultdict(list)
        for said in parts:
            for key, (_, to) in said.items():
                both[key].append(to)
        both = {k: t for k, t in both.items() if len(t) > 1}
        bad = [f"{k} ({' / '.join(t)})" for k, t in both.items() if len(spelled(t)) > 1]
        inner.append(f"| {v} | {len(parts)} | {len(both)} | {len(bad)} | {', '.join(bad)} |")

    found = [c for c in checks if c[3]]
    absent = [c for c in found if not any(c[2].lower() in k.lower() for k in c[3])]
    out = [
        f"# 새 용어가 쌓이는 양 — {len(chunks)}개 버전", "",
        "| 버전 | 제출 | 모두 | 갈린 것 |", "| --- | --- | --- | --- |", *rows,
        f"| 합계 | | {len(first)} | {len(raised)} |", "", *lists,
        "## 갈리지 않아 빠진 용어", "",
        f"- 두 번 이상 같은 표기로 나옴 {len(again)}: {', '.join(f'{k}→{s[0][1]} ({len(s)})' for k, s in sorted(again.items()))}",
        f"- 한 번만 나옴 {len(never) - len(again)}: {', '.join(f'{k}→{s[0][1]}' for k, s in sorted(never.items()) if k not in again)}", "",
        "## 조각끼리 표기", "",
        f"- 같은 릴리스의 조각끼리 다름: {pairs[True][0]}/{pairs[True][1]}",
        f"- 다른 릴리스의 조각끼리 다름: {pairs[False][0]}/{pairs[False][1]}", "",
        "| 버전 | 조각 | 두 조각 이상이 낸 용어 | 표기가 다름 | 목록 |", "| --- | --- | --- | --- | --- |", *inner, "",
        "## 제출한 표기와 실제 요약", "",
        f"그 용어가 나온 항목의 요약 어디에도 제출한 표기가 없는 것 {len(absent)}/{len(found)} (요약에서 용어가 생략된 것도 든다)", "",
        *(f"- {c} {n}→{t}: {' | '.join(u[:3])}" for c, n, t, u in absent), "",
        f"용어표에 있는데 낸 것 {len(known)}: {', '.join(known) or '없음'}", "",
    ]
    return "\n".join(out), 0


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--pending-dir", type=Path, required=True)
    ap.add_argument("--judged-dir", type=Path, required=True, help="버전별 판정과 parts/ 가 있는 디렉터리")
    a = ap.parse_args()
    text, rc = report(a.pending_dir, a.judged_dir)
    print(text)
    sys.exit(rc)
