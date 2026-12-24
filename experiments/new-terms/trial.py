#!/usr/bin/env python3
"""새 용어 제출 시험 — 판정기에게 표에 없는 용어도 내게 하면 판정이 흔들리는지, 용어를 얼마나 놓치는지 잰다.

이미 등록된 용어를 표에서 숨겨 새 용어로 삼으므로 무엇을 찾아야 하는지를 미리 안다.
두 묶음은 숨긴 표가 같고 지시만 다르다 — a 는 지금 지시, b 는 submit.patch 를 더한 지시다.

  hide    용어표에서 HIDDEN 을 지운다 (판정 입력을 만들기 전)
  report  두 묶음의 판정을 대조해 Markdown 으로 낸다

판단 기준은 결과를 보기 전에 정했다:
  흔들림  impact 나 weight 가 다른 항목의 비율을 회차 둘씩 잰다. 여섯 회차를 셋씩 나누는 10가지 가운데 실제 a/b 로
          나눈 것의 묶음 사이 차이가 가장 크면(같은 값도 포함) 영향이 있다고 본다
  누락    릴리스마다 원문의 백틱 밖에 나온 숨긴 용어를 센다. 합격선은 없고 세 번 모두 놓친 것을 따로 보인다
"""

import argparse
import itertools
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import build  # noqa: E402
import terms  # noqa: E402
import trial  # noqa: E402

HIDDEN = (
    "sandbox", "compaction", "rewind", "fork", "self-hosted", "runner",
    "fullscreen", "screen reader", "dialog", "symlink", "teammate", "marketplace",
)
ARMS = ("a", "b")


def hide(path: Path) -> None:
    table = json.loads(path.read_text(encoding="utf-8"))
    names = {t.get("name", t["term"]) for t in table["terms"]}
    if missing := set(HIDDEN) - names:
        raise SystemExit(f"용어표에 없는 이름: {sorted(missing)}")
    table["terms"] = [t for t in table["terms"] if t.get("name", t["term"]) not in HIDDEN]
    path.write_text(json.dumps(table, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"✓ 용어 {len(HIDDEN)}개를 숨김 · 남은 용어 {len(table['terms'])}개")


def differ(x: list, y: list) -> list:
    return [n for n, (i, j) in enumerate(zip(x, y)) if (i["impact"], i["weight"]) != (j["impact"], j["weight"])]


def split_gap(runs: list, left: tuple) -> float:
    """`left` 의 회차와 나머지 회차 사이에서 달라진 항목의 평균 비율."""
    right = [r for r in range(len(runs)) if r not in left]
    pairs = [(x, y) for x in left for y in right]
    return sum(len(differ(runs[x], runs[y])) for x, y in pairs) / len(pairs) / len(runs[0])


def submitted(part: Path) -> list:
    """조각 판정이 낸 새 용어. 형식이 틀린 것도 결과이므로 None 으로 알린다."""
    got = json.loads(part.read_text(encoding="utf-8")).get("new_terms")
    if not isinstance(got, list) or not all(isinstance(t, dict) and isinstance(t.get("en"), str) for t in got):
        return None
    return got


def report(pending: Path, judged: Path, runs: int) -> tuple:
    patterns = {name: pattern for _, name, pattern, _ in terms._terms() if name in HIDDEN}
    if len(patterns) != len(HIDDEN):
        raise SystemExit("대조에는 숨기지 않은 용어표가 필요하다")
    asked = {d.name: trial._asked(d) for d in sorted(pending.iterdir()) if d.is_dir()}
    each = range(1, runs + 1)
    out, failed = [f"# 새 용어 제출 시험 — {', '.join(asked)} · {runs}회씩", ""], []

    got = []
    for arm in ARMS:
        for n in each:
            items = []
            for v, a in asked.items():
                release, reason = build.read_judged(a, judged / arm / f"run-{n}" / f"{v}.json")
                if reason:
                    failed.append(f"- {arm} {n}회 {v}: {reason}")
                else:
                    items += release["items"]
            got.append(items)
    if failed:
        return "\n".join([*out, "## 받지 못한 판정 — 다시 받기 전에는 대조하지 않는다", "", *failed, ""]), 1

    total = len(got[0])
    pct = lambda x: f"{100 * x:.1f}%"  # noqa: E731
    within = {arm: [len(differ(got[x], got[y])) for x, y in itertools.combinations(range(k * runs, (k + 1) * runs), 2)]
              for k, arm in enumerate(ARMS)}
    # 0회차를 늘 왼쪽에 두면 좌우만 바뀐 같은 나눔을 두 번 세지 않는다.
    splits = {s: split_gap(got, s) for s in itertools.combinations(range(2 * runs), runs) if 0 in s}
    actual = splits[tuple(range(runs))]
    rank = sum(g > actual + 1e-12 for g in splits.values()) + 1
    out += [
        "## 판정 흔들림", "",
        f"- 기준선 — a 끼리 달라진 항목: {within['a']} / {total}",
        f"- b 끼리 달라진 항목: {within['b']} / {total}",
        f"- a 와 b 사이 평균: {pct(actual)} — 나누는 방법 {len(splits)}가지 중 {rank}번째로 큼",
        f"- 판단: **{'영향이 있다고 본다 → 호출을 나눈다' if rank == 1 else '영향을 확인하지 못했다 → 한 호출로 합친다'}**", "",
        "| 나눔(왼쪽 묶음) | 차이 |", "| --- | --- |",
        *(f"| {' '.join(f'{ARMS[r // runs]}{r % runs + 1}' for r in s)} | {pct(g)} |" for s, g in sorted(splits.items(), key=lambda x: -x[1])), "",
        "화면에 표시되는 항목(user · 1) 수: " + " · ".join(
            f"{ARMS[k // runs]}{k % runs + 1} {sum(i['impact'] == 'user' and i['weight'] == 1 for i in r)}" for k, r in enumerate(got)), "",
    ]
    # 묶음마다 답이 하나로 모였는데 서로 다르면 흔들림이 아니라 지시가 바꾼 것이다.
    turned = []
    for n in range(total):
        said = [{(r[n]["impact"], r[n]["weight"]) for r in got[k * runs:(k + 1) * runs]} for k in range(2)]
        if all(len(s) == 1 for s in said) and said[0] != said[1]:
            turned.append(f"- {said[0].pop()} → {said[1].pop()} · {trial._cell(got[0][n]['en'])}")
    out += [f"a 는 매번 같고 b 도 매번 같은데 서로 다른 항목 {len(turned)}", "", *turned, ""]

    rows, extra, broken, hits, chances = [], [], [], 0, 0
    for v, a in asked.items():
        said = {}
        for n in each:
            said[n] = []
            for f in sorted((pending / v).glob("*.json")):
                base = judged / "b" / f"run-{n}"
                part = base / "parts" / f.name if "@" in f.stem else base / f.name
                new = submitted(part)
                if new is None:
                    broken.append(f"- {n}회 {f.stem}")
                said[n] += new or []
        for name, pattern in patterns.items():
            inside = [i["en"] for i in a["items"] if pattern.search(i["en"])]
            plain = [en for en in inside if pattern.search(re.sub(r"`[^`]*`", " ", en))]
            if not inside:
                continue
            marks = [any(pattern.search(t["en"]) for t in said[n]) for n in each]
            if plain:
                hits, chances = hits + sum(marks), chances + runs
            kind = "식별자로만 나옴(세지 않음)" if not plain else "세 번 모두 놓침" if not any(marks) else "일부 놓침" if not all(marks) else ""
            kos = sorted({str(t.get("ko")) for n in each for t in said[n] if pattern.search(t["en"])})
            rows.append(f"| {v} | {name} | {len(plain)} | {' '.join('○' if m else '×' for m in marks)} | {kind} | {', '.join(kos)} |")
        for n in each:
            others = {t["en"]: str(t.get("ko")) for t in said[n] if not any(p.search(t["en"]) for p in patterns.values())}
            extra.append(f"- {v} {n}회 {len(others)}개: " + ", ".join(f"{en}→{ko}" for en, ko in sorted(others.items())))
    out += [
        "## 새 용어 누락", "", f"참고 — 찾은 비율 {hits}/{chances}", "",
        "| 버전 | 숨긴 용어 | 나온 항목 | 회차 | 유형 | 제출한 표기 |", "| --- | --- | --- | --- | --- | --- |", *rows, "",
        "## 숨긴 용어 밖의 제출", "", *extra, "",
    ]
    if broken:
        out += ["## 새 용어를 형식대로 내지 않은 조각", "", *broken, ""]
    return "\n".join(out), 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    h = sub.add_parser("hide")
    h.add_argument("--terms", type=Path, default=terms.TERMS_FILE)
    r = sub.add_parser("report")
    r.add_argument("--pending-dir", type=Path, required=True)
    r.add_argument("--judged-dir", type=Path, required=True, help="a/run-1/ · b/run-1/ … 아래에 버전별 판정이 있는 디렉터리")
    r.add_argument("--runs", type=int, required=True)
    args = ap.parse_args()
    if args.cmd == "hide":
        hide(args.terms)
        return 0
    text, rc = report(args.pending_dir, args.judged_dir, args.runs)
    print(text)
    return rc


if __name__ == "__main__":
    sys.exit(main())
