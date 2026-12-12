#!/usr/bin/env python3
"""판정 시험 — 판정 기준이나 모델을 바꿨을 때 나아졌는지를 요약 데이터를 바꾸지 않고 잰다.

고른 버전을 다시 판정해 정답 목록(data/answers.json)과 맞춰 보고, 지금 데이터의 판정과 달라진 항목을 낸다.
판정 자체는 실제 파이프라인과 같은 루프(classify-all.sh)가 한다.

  check    정답 목록이 요약 데이터의 항목과 하나씩 맞나
  prepare  고른 버전의 판정 입력을 쓴다
  report   판정 결과를 정답·기존 판정과 대조해 Markdown 으로 낸다

정답 항목의 값:
  weight     기대하는 중요도 — 지금 대조하는 값이다. 판정이 internal 이면 화면에 뜨지 않으므로 중요도가 같아도 오답이다
  lane       화면 갈래(headline·harness·major·none) — 판정이 아직 내지 않아 대조하지 않는다
  set        tune(기준을 고치면서 보는 묶음) · holdout(다 고친 뒤에만 시험하는 묶음) — 한 버전은 한 묶음에만 든다
  tentative  정답이 애매한 항목 — 맞은 비율에 세지 않고 따로 보여 준다
"""

import argparse
import json
import os
import sys
from pathlib import Path

import build
import terms

ROOT = build.ROOT
LANES = ("headline", "harness", "major", "none")
SETS = ("tune", "holdout")
# GitHub 이 matrix 하나에 허용하는 job 수.
MAX_JOBS = 256
# 실행 요약은 1MiB 를 넘으면 통째로 올라가지 않는다 — 원문 전체는 artifact 의 판정 파일에 있다.
EN_WIDTH = 160


def _load(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def _by_version(path: Path) -> dict:
    return {r["version"]: r for r in _load(path)["releases"]} if path.exists() else {}


def check(answers: list, summaries: dict) -> list:
    errs, seen, set_of = [], set(), {}
    for a in answers:
        v, en = a.get("version"), a.get("en") or ""
        here = f"{v} {en[:40]!r}"
        if (v, en) in seen:
            errs.append(f"{here}: 정답이 두 번 나옴")
        seen.add((v, en))
        if a.get("weight") not in (1, 2, 3):
            errs.append(f"{here}: weight 가 1·2·3 이 아님")
        if a.get("lane") not in LANES:
            errs.append(f"{here}: 모르는 lane {a.get('lane')!r}")
        if a.get("set") not in SETS:
            errs.append(f"{here}: 모르는 set {a.get('set')!r}")
        # 한 조각을 함께 판정하므로, 섞이면 기준을 고치면서 확인용 결과까지 보게 된다.
        elif set_of.setdefault(v, a["set"]) != a["set"]:
            errs.append(f"{here}: 한 버전에 tune 과 holdout 이 섞임")
        if not isinstance(a.get("tentative", False), bool):
            errs.append(f"{here}: tentative 가 참·거짓이 아님")
        found = sum(i["en"] == en for i in summaries.get(v, {}).get("items", []))
        if found != 1:
            errs.append(f"{here}: 요약 데이터에 같은 원문이 {found}개")
    return errs


def pick_versions(text: str, answers: list) -> list:
    """`answers` 는 정답이 있는 버전 전부다. 그 밖에는 쉼표나 공백으로 나눈 버전 목록이다."""
    names = text.replace(",", " ").split()
    if names == ["answers"]:
        names = [a["version"] for a in answers]
    names = [n if n.startswith("v") else f"v{n}" for n in names]
    return list(dict.fromkeys(names))


def prepare(versions: list, scope: str, answers: list, sources: list, out_dir: Path) -> dict:
    """버전마다 `{out_dir}/{버전}/` 에 판정 입력을 쓰고 {버전: 호출 수} 를 돌려준다.

    **조각은 실제 판정과 같은 자리에서 나눈다** — 정답 항목만 모아 물으면 함께 놓이는 항목이 달라져
    실제 판정을 재지 못한다. scope 가 answers 면 그렇게 나눈 조각 가운데 정답이 든 것만 남긴다.
    """
    # 버전이 경로가 되므로 파일을 쓰기 전에 전부 확인한다.
    for v in versions:
        if not build.VERSION_RE.fullmatch(v):
            raise ValueError(f"버전 형식이 아님: {v!r}")
        if not any(v in s for s in sources):
            raise ValueError(f"{v}: 요약 데이터에도 릴리스 피드에도 없는 버전")
    if out_dir.exists() and any(out_dir.iterdir()):
        raise ValueError(f"출력 디렉터리가 비어 있지 않음: {out_dir}")

    calls = {}
    for v in versions:
        chunks = build._chunks(build.judge_input(next(s[v] for s in sources if v in s)))
        wanted = {a["en"] for a in answers if a["version"] == v}
        # 정답이 없는 버전은 고를 조각이 없다 — 기존 판정과의 차이를 보려고 고른 것이므로 전부 묻는다.
        if scope == "answers" and wanted:
            chunks = [c for c in chunks if any(i["en"] in wanted for i in c[1]["items"])]
        (out_dir / v).mkdir(parents=True)
        for name, part in chunks:
            build._write_json_atomic(out_dir / v / f"{name}.json", {"releases": [part]})
        calls[v] = len(chunks)
    return calls


def _asked(version_dir: Path) -> dict:
    """나눠 쓴 조각을 판정 루프가 잇는 순서(파일 이름)대로 다시 이어 무엇을 물었는지 되살린다."""
    parts = [_load(f)["releases"][0] for f in sorted(version_dir.glob("*.json"))]
    return dict(parts[0], items=[i for p in parts for i in p["items"]])


def _read_run(asked: dict, judged_file: Path) -> tuple:
    """판정 하나를 읽는다. ({원문: 항목}, 못 쓰는 사유). 실제 병합이 거부할 판정은 여기서도 받지 않는다."""
    releases, errs = build._judged_releases(judged_file)
    if releases is None:
        return {}, errs[0]
    if len(releases) != 1 or releases[0].get("version") != asked["version"]:
        return {}, "릴리스 하나가 아니거나 버전이 다름"
    reason = build.refusal(asked, releases[0])
    return ({}, reason) if reason else ({i["en"]: i for i in releases[0]["items"]}, "")


def _cell(text: str) -> str:
    text = text if len(text) <= EN_WIDTH else text[:EN_WIDTH] + "…"
    return text.replace("|", "\\|")


def _table(head: list, rows: list) -> list:
    return [f"| {' | '.join(head)} |", f"|{' --- |' * len(head)}", *(f"| {' | '.join(r)} |" for r in rows), ""]


def _judged(item: dict) -> str:
    # internal 은 중요도와 무관하게 화면에 뜨지 않아 중요도만 보이면 맞은 것처럼 읽힌다.
    if item is None:
        return "판정 없음"
    return str(item["weight"]) if item["impact"] == "user" else f"{item['weight']} (internal)"


def report(pending_dir: Path, judged_dir: Path, runs: int, answers: list, summaries: dict) -> tuple:
    """(Markdown, 받지 못한 판정 수). 오답은 시험의 결과이지 실패가 아니라 수에 넣지 않는다."""
    failures, got, asked = [], {}, {}
    for d in sorted(p for p in pending_dir.iterdir() if p.is_dir()):
        asked[d.name] = _asked(d)
        for n in range(1, runs + 1):
            got[d.name, n], reason = _read_run(asked[d.name], judged_dir / f"run-{n}" / f"{d.name}.json")
            if reason:
                failures.append([d.name, str(n), _cell(reason)])
    each = range(1, runs + 1)
    run_heads = [f"{n}회" for n in each]

    detail = []
    if failures:
        detail += ["## 받지 못한 판정", "", *_table(["버전", "회차", "사유"], failures)]

    targets = [a for a in answers if a["version"] in asked and any(i["en"] == a["en"] for i in asked[a["version"]]["items"])]

    def right(a, n):
        return _judged(got[a["version"], n].get(a["en"])) == str(a["weight"])

    def section(title, group):
        score = " · ".join(
            f"{n}회 {(ok := sum(right(a, n) for a in group))}/{len(group)} ({100 * ok / len(group):.1f}%)" for n in each
        )
        wrong = [
            [a["version"], str(a["weight"]), *(_judged(got[a["version"], n].get(a["en"])) for n in each), _cell(a["en"])]
            for a in group if not all(right(a, n) for n in each)
        ]
        table = _table(["버전", "정답", *run_heads, "원문"], wrong) if wrong else ["틀린 항목 없음", ""]
        return [f"### {title}", "", score, "", *table]

    detail += ["## 정답 대조 — 중요도", ""]
    if not targets:
        detail += ["고른 버전에 정답이 없다.", ""]
    for name, label in (("tune", "조정용"), ("holdout", "확인용"), ("tentative", "잠정 — 위 비율에 세지 않는다")):
        group = [a for a in targets if name == ("tentative" if a.get("tentative") else a["set"])]
        if group:
            detail += section(label, group)

    # 요약 갱신은 판정 뒤에 용어를 맞추므로 여기 남은 것은 화면에 나오지 않는다 — 번역 기준이 듣는지를 본다.
    korean, termed = [], 0
    for (v, n), items in got.items():
        for en, i in items.items():
            termed += terms.mentions(en)
            fixed = terms.normalize(i["ko"], en)
            if fixed != i["ko"]:
                korean.append([v, str(n), _cell(i["ko"]), _cell(fixed)])
    if korean:
        detail += ["## 원문 표기와 다른 공식 용어", "", *_table(["버전", "회차", "판정기가 쓴 요약", "맞춘 표기"], korean)]

    changed, compared, wavering, new = [], 0, 0, []
    for v, rel in asked.items():
        if v not in summaries:
            new.append(v)
            continue
        old = {i["en"]: i for i in summaries[v]["items"]}
        for en in dict.fromkeys(i["en"] for i in rel["items"]):
            compared += 1
            now = [got[v, n].get(en) for n in each]
            if any(i is not None and _judged(i) != _judged(old[en]) for i in now):
                said = [_judged(i) for i in now]
                # 회차마다 답이 다르면 판정기의 흔들림이고, 매번 똑같이 다르면 기준이 바꾼 것일 수 있다.
                wavering += len(set(said)) > 1
                changed.append([v, _judged(old[en]), *said, _cell(en)])
    folded = [f"견준 {compared}항목 가운데 중요도나 표시 여부가 달라진 것 {len(changed)}", ""]
    if changed:
        folded += _table(["버전", "기존", *run_heads, "원문"], changed)
    if new:
        folded += [f"기존 판정이 없는 버전: {', '.join(new)}", ""]
    split = f" (매번 똑같이 다름 {len(changed) - wavering} · 회차마다 다름 {wavering})" if changed and runs > 1 else ""
    detail += ["<details>", f"<summary>참고: 기존 판정과 다른 항목 {len(changed)}{split}</summary>", "", *folded, "</details>", ""]

    # 첫 줄들만 읽어도 결과를 알 수 있게 한다 — 나머지는 이유를 찾을 때 본다.
    lines = [f"# 판정 시험 — {len(asked)}개 버전 · {runs}회", ""]
    if failures:
        lines.append(f"- ⚠️ 받지 못한 판정 {len(failures)}건 — 아래 수는 그만큼 낮게 나온다")
    firm = [a for a in targets if not a.get("tentative")]
    if firm:
        hits = [sum(right(a, n) for n in each) for a in firm]
        always, never = hits.count(runs), hits.count(0)
        mixed = len(firm) - always - never
        every = "매번 " if runs > 1 else ""
        parts = [f"- 정답 {len(firm)}개 중 **{always}개**를 {every}맞음"]
        if mixed:
            parts.append(f"{mixed}개는 회차마다 답이 다름")
        if never:
            parts.append(f"{never}개는 {every}틀림")
        lines.append(" · ".join(parts))
    if termed:
        lines.append(f"- 공식 용어가 나오는 요약 {termed}개 중 **{len(korean)}개**를 원문 표기와 다르게 적음")
    lines += ["", *detail]
    return "\n".join(lines), len(failures)


def main() -> int:
    for stream in (sys.stdout, sys.stderr):
        stream.reconfigure(encoding="utf-8")
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--answers", type=Path, default=ROOT / "data/answers.json")
    ap.add_argument("--summaries", type=Path, default=ROOT / "data/summaries.json")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("check", help="정답 목록을 요약 데이터와 대조한다")
    p = sub.add_parser("prepare", help="고른 버전의 판정 입력을 쓴다")
    p.add_argument("--versions", required=True, help="버전 목록(쉼표·공백) 또는 answers(정답이 있는 버전 전부)")
    p.add_argument("--scope", choices=("answers", "all"), default="answers", help="정답이 든 조각만 / 버전 전체")
    p.add_argument("--runs", type=int, default=1)
    p.add_argument("--extracted", type=Path, default=ROOT / "data/extracted.json", help="아직 판정되지 않은 버전을 찾을 릴리스 피드")
    p.add_argument("--out-dir", type=Path, required=True)
    r = sub.add_parser("report", help="판정 결과를 대조해 Markdown 을 표준 출력으로 낸다")
    r.add_argument("--pending-dir", type=Path, required=True)
    r.add_argument("--judged-dir", type=Path, required=True, help="run-1/ · run-2/ … 아래에 버전별 판정이 있는 디렉터리")
    r.add_argument("--runs", type=int, required=True)
    args = ap.parse_args()

    answers = _load(args.answers)["answers"]
    summaries = _by_version(args.summaries)

    if args.cmd == "check":
        errs = check(answers, summaries)
        for m in errs:
            print(f"  {m}", file=sys.stderr)
        print(f"✗ 정답 목록 — 어긋남 {len(errs)}" if errs else f"✓ 정답 목록 — {len(answers)}항목")
        return 1 if errs else 0

    if args.runs < 1:
        ap.error("--runs 는 1 이상이어야 한다")

    if args.cmd == "prepare":
        versions = pick_versions(args.versions, answers)
        if not versions:
            ap.error("--versions 가 비어 있다")
        if len(versions) * args.runs > MAX_JOBS:
            ap.error(f"버전 {len(versions)} × 반복 {args.runs} 이 job 상한 {MAX_JOBS} 을 넘는다")
        try:
            calls = prepare(versions, args.scope, answers, [summaries, _by_version(args.extracted)], args.out_dir)
        except ValueError as e:
            ap.error(str(e))
        print(f"✓ 버전 {len(calls)} · 판정 호출 {sum(calls.values())} × {args.runs}회 = {sum(calls.values()) * args.runs}")
        gh = os.environ.get("GITHUB_OUTPUT")
        if gh:
            with open(gh, "a", encoding="utf-8") as f:
                # 호출이 많은 버전부터 준다 — 끝에 남으면 그 하나를 기다리는 동안 나머지 자리가 빈다.
                f.write(f"versions={json.dumps(sorted(calls, key=calls.get, reverse=True))}\n")
                f.write(f"runs={json.dumps(list(range(1, args.runs + 1)))}\n")
        return 0

    text, failed = report(args.pending_dir, args.judged_dir, args.runs, answers, summaries)
    print(text)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
