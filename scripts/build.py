#!/usr/bin/env python3
"""releases.atom 에서 요약할 항목을 추출하고 완성된 summaries.json 을 계약과 대조한다.

이 스크립트는 판정의 **앞뒤 처리**를 담당한다. 판정(한국어 요약 · impact · weight · 영역)은 LLM 이 번호별 값으로
답하고 원문은 LLM 을 거치지 않고 이 스크립트가 번호로 연결한다.

의존성은 표준 라이브러리뿐이다.

  extract   atom → 중간 JSON (version·date·url·items[kind,en])
  pending   아직 판정되지 않은 릴리스만 선별한다 · --split-dir 에 LLM 입력을 나누어 쓴다
  merge     판정 결과를 summaries.json 에 병합한다 (LLM 출력 검사 포함)
  area-pending  영역이 없는 릴리스의 영역 판정 입력을 쓴다
  attach-area   영역 판정 결과를 summaries.json 에 추가한다
  scope     터미널 밖에서만 발생하는 변경을 화면에서 숨긴다 (모든 릴리스 · 모델을 호출하지 않는다)
  terms     요약의 용어를 용어표의 표기로 바꾼다 (모든 릴리스 · 모델을 호출하지 않는다)
  validate  summaries.json 이 계약을 충족하는지 검사한다
"""

import argparse
import functools
import html
import json
import os
import re
import sys
import urllib.request
import xml.etree.ElementTree as ET
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path

import terms

ATOM_URL = "https://github.com/anthropics/claude-code/releases.atom"
NS = {"a": "http://www.w3.org/2005/Atom"}
ROOT = Path(__file__).resolve().parent.parent

# 원문 접두어 → kind. 실측(2026-09-01, 277항목)에서 Fixed 176 · Changed 28 · Improved 23 ·
# Added 21 이었고 나머지([VSCode]·Bug·/goal: 등)는 종류가 다양하여 other 로 분류한다.
KIND_BY_PREFIX = {
    "added": "added",
    "changed": "changed",
    "improved": "improved",
    "fixed": "fixed",
}


def strip_html(fragment: str) -> str:
    """<li> 안의 HTML 을 읽을 수 있는 평문으로 만든다.

    <code> 만 백틱으로 남기고 나머지 태그는 제거한다. 그 안의 옵션명·플래그·이벤트명은 Claude 가 화면에서 생략된
    항목을 설명할 때 정확히 제시해야 할 식별자다.
    """
    s = re.sub(r"<code>(.*?)</code>", r"`\1`", fragment, flags=re.S)
    s = re.sub(r"<[^>]+>", "", s)
    # 원문이 이중으로 인코딩된 곳이 있다(`claude attach &lt;id&gt;` 등). ElementTree 가 한 번 해석하므로
    # 나머지를 여기서 해석한다.
    s = html.unescape(s)
    return " ".join(s.split())


# 플랫폼·영역 접두어. `[VSCode] Fixed …`·`Windows: Fixed …` 처럼 동사 앞에 붙으므로 제거하지 않으면 other 로
# 분류된다(실측 11개 중 4개).
PREFIX_RE = re.compile(r"^(\[[^\]]+\]|[A-Za-z][A-Za-z/ ]{0,20}:)\s*")
CODE_RE = re.compile(r"`([^`]+)`")
EDGE_RE = re.compile(r"^\W+|\W+$")
# 버전이 판정 입출력의 **파일명**이 되므로 경로 구분자나 상대 경로가 포함되지 않았는지 검사한다.
VERSION_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}")

# 367항목 릴리스(v2.1.326)를 한 번에 판정하면 판정기가 응답마다 약 50항목씩 나누어 쓰다 턴 상한에
# 도달했다(실측). 응답 하나에서 Write 한 번으로 끝낼 수 있는 크기로 나눈다.
# `@` 는 VERSION_RE 가 허용하지 않아 버전과 구분된다. classify-all.sh 도 이 구분자를 사용한다.
CHUNK_SIZE = 40
CHUNK_SEP = "@"

# 판정기에 지시하는 `ko` 의 길이(prompts/classify.md). 계약의 상한은 스키마의 `maxLength` 이고 이 값보다 크다.
# 용어를 바꿀 때는 이 값을 상한으로 사용하여 화면의 줄이 길어지지 않게 한다.
KO_TARGET = 80


def kind_of(text: str) -> str:
    """원문 접두어에서 kind 를 읽는다.

    원문을 먼저 확인하고 일치하지 않을 때만 접두어를 제거하여 다시 확인한다. 순서를 바꾸면
    `Added a new command: /foo` 처럼 문장 중간의 콜론까지 접두어로 처리한다.
    kind 는 원문에서 유래한 **사실**이므로 `Removed`·`Updated` 같은 드문 동사를 해석하여 분류하지 않고 other 로 둔다.
    """
    for candidate in (text, PREFIX_RE.sub("", text)):
        words = candidate.split()
        first = words[0].rstrip(":").lower() if words else ""
        if first in KIND_BY_PREFIX:
            return KIND_BY_PREFIX[first]
    return "other"


def extract(url: str) -> dict:
    with urllib.request.urlopen(url, timeout=30) as r:
        raw = r.read()
    root = ET.fromstring(raw)

    releases = []
    for e in root.findall("a:entry", NS):
        updated = (e.findtext("a:updated", "", NS) or "")[:10]
        link = e.find("a:link", NS)
        href = link.get("href") if link is not None else ""
        # version 은 통지 기록과 문자열로 비교하는 키이므로 태그와 같아야 한다. title 은 사람이 붙이는 릴리스 이름이라
        # 태그와 달라질 수 있으므로 href 의 /tag/ 뒤에서 태그를 읽는다.
        version = (
            href.rsplit("/tag/", 1)[-1]
            if "/tag/" in href
            else (e.findtext("a:title", "", NS) or "").strip()
        )
        content = e.findtext("a:content", "", NS) or ""

        items = []
        for li in re.findall(r"<li>(.*?)</li>", content, flags=re.S):
            text = strip_html(li)
            if text:
                items.append({"kind": kind_of(text), "en": text})

        releases.append(
            {"version": version, "date": updated, "url": href, "items": items}
        )

    # 훅이 배열 안 위치로 통지 대상을 판정하므로 피드의 순서에 의존하지 않고 최신순으로 정렬한다.
    # 안정 정렬이므로 날짜가 같으면 피드의 순서가 유지된다.
    releases.sort(key=lambda r: r["date"], reverse=True)
    return {"source": url, "releases": releases}


# ── 판정 전후 ─────────────────────────────────────────────────────────────
# 판정 전에는 LLM 에 **물을 항목**을 선별하고 판정 후에는 **답을 검사**한다. 이미 판정한 버전은 결과를 유지하고
# 사용량을 줄이기 위해 다시 묻지 않는다.


def judge_input(release: dict) -> dict:
    """판정할 릴리스. 판정 시험(trial.py)도 실제 판정과 같은 입력을 사용하도록 이 함수를 호출한다.

    `n` 은 릴리스 안의 순번(1부터)이다. 판정기는 원문 없이 이 번호로만 답하므로 나누거나 대조할 때 번호를 다시
    부여하지 않는다.
    """
    return {
        "version": release["version"],
        "date": release["date"],
        "url": release["url"],
        "items": [{"n": n, "kind": i["kind"], "en": i["en"]} for n, i in enumerate(release["items"], 1)],
    }


def pending(extracted: Path, summaries: Path, out: Path, split_dir: Path = None, glossary: Path = None) -> int:
    """summaries.json 에 없는 릴리스를 `out` 에 쓰고 그 수를 반환한다.

    `out` 은 merge 와 새 용어 기록(new_terms.py)이 원문을 읽는 파일이며 판정기는 읽지 않는다.
    `glossary` 는 확인 PR 의 표기까지 포함한 임시 용어표다. 열린 PR 이 없으면 파일이 없으므로 저장소의 용어표를 사용한다.
    """
    ext = json.loads(extracted.read_text(encoding="utf-8"))
    known = set()
    if summaries.exists():
        known = {r.get("version") for r in json.loads(summaries.read_text(encoding="utf-8")).get("releases", [])}

    fresh = [judge_input(r) for r in ext["releases"] if r["version"] not in known]
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps({"releases": fresh}, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    # 판정기가 읽는 입력 파일. 나누는 단위는 `_chunks` 가 정한다.
    if split_dir is not None:
        # 이전 실행의 파일이 남아 있으면 이미 판정한 릴리스를 다시 묻게 된다.
        if split_dir.exists():
            for stale in split_dir.glob("*.json"):
                stale.unlink()
        split_dir.mkdir(parents=True, exist_ok=True)
        compiled = None
        if glossary is not None and glossary.exists():
            compiled = terms.compile_terms(json.loads(glossary.read_text(encoding="utf-8")))
        for r in fresh:
            if not VERSION_RE.fullmatch(r["version"]):
                raise ValueError(f"파일명으로 쓸 수 없는 버전: {r['version']!r}")
            for name, part in _chunks(r, compiled):
                _write_json_atomic(split_dir / f"{name}.json", part)
    return len(fresh)


def _chunks(release: dict, compiled: list = None) -> list:
    # classify-all.sh 가 파일 이름의 정렬 순서로 마지막 조각을 찾으므로 조각 번호의 자릿수를 0 으로 맞춘다. 조각의 판정을
    # 릴리스 하나로 합치는 것도 classify-all.sh 이며 merge 는 릴리스마다 판정 파일 하나를 받는다.
    def ask(items: list) -> dict:
        # 표기는 그 조각의 원문에 나온 용어만 전달한다. 용어표 전체를 전달하면 판정과 무관한 내용이 늘어난다.
        return dict(release, terms=terms.glossary([i["en"] for i in items], compiled), items=items)

    items = release["items"]
    if len(items) <= CHUNK_SIZE:
        return [(release["version"], ask(items))]
    return [
        (f"{release['version']}{CHUNK_SEP}{n:03d}", ask(items[start:start + CHUNK_SIZE]))
        for n, start in enumerate(range(0, len(items), CHUNK_SIZE), 1)
    ]


def _unique_keys(pairs: list) -> dict:
    """같은 키가 중복되면 거부한다. json 은 오류 없이 앞의 값을 제외하므로 다른 항목의 답이 남을 수 있다.

    새 용어(`new_terms` 의 en · ko)는 판정이 아닌 참고 자료이므로 예외다. 중복 때문에 릴리스를 거부하지 않는다."""
    obj = dict(pairs)
    if set(obj) == {"en", "ko"}:
        return obj
    if len(obj) != len(pairs):
        raise ValueError("같은 키가 중복됨")
    return obj


def _read_answer(answer_file: Path, version: str) -> tuple:
    """판정기가 쓴 파일을 읽어 (내용, 거부 사유)를 반환한다. 요약 판정과 영역 판정에 모두 사용한다.

    판정기가 정상 종료하고도 파일을 쓰지 않을 수 있으므로 예외 대신 사유를 반환한다.
    """
    try:
        got = json.loads(answer_file.read_text(encoding="utf-8"), object_pairs_hook=_unique_keys)
    except FileNotFoundError:
        return None, f"판정이 없음 ({answer_file.name})"
    except (OSError, ValueError) as e:
        return None, f"판정을 읽지 못함 ({e})"
    if not isinstance(got, dict) or got.get("version") != version:
        return None, f"버전이 다름 ({version} → {got.get('version') if isinstance(got, dict) else '형태 다름'})"
    return got, ""


def _number_gap(asked: list, answered: list) -> str:
    """요청한 번호와 답한 번호가 일치하지 않는 사유. 일치하면 빈 문자열이다. 일치하지 않으면 다른 항목의 답이 섞였을 수 있다."""
    count = Counter(answered)
    gaps = {
        "누락": [n for n in asked if n not in count],
        "요청하지 않음": [n for n in count if n not in asked],
        "중복": [n for n, c in count.items() if c > 1],
    }
    if not any(gaps.values()):
        return ""
    said = [f"{k} {', '.join(map(str, ns)) or '없음'}" for k, ns in gaps.items()]
    return f"번호 불일치 ({' · '.join(said)})"


# 원문의 머리말 → (그 변경이 발생하는 환경, 터미널에서도 발생하는 항목의 표현). 별도의 환경 설정 없이 터미널에서 Claude Code 를
# 쓰는 사용자와 무관하므로 `impact` 를 internal 로 정한다. 판정기에 맡기면 같은 머리말의 표시 여부가 호출마다 달라졌다
# (`[VSCode]` 157항목에서 숨긴 수가 시험마다 97 · 128 · 17). 뒤의 표현이 원문에 있으면 판정기의 답을 그대로 사용한다.
# 터미널에서 시작하는 `[Cloud sessions]` · `[Remote Control]` 은 포함하지 않는다.
OUTSIDE_TERMINAL = {
    "[VSCode]": ("VS Code 확장", r"integrated terminal|terminal (?:Claude Code )?session|`claude [a-z]"),
    "[Claude Code on the web]": ("웹", r"Remote Control|in a terminal"),
    "[Claude Tag]": ("Slack", None),
    "[Code Review]": ("GitHub", r"/ultrareview"),
    "Self-hosted runner:": ("자체 호스팅 러너", None),
    "Gateway:": ("게이트웨이", None),
}


def _outside_terminal(en: str) -> bool:
    return any(
        en.startswith(prefix) and not (inside and re.search(inside, en)) for prefix, (_, inside) in OUTSIDE_TERMINAL.items()
    )


def _hide_outside_terminal(items: list) -> int:
    """터미널 밖의 항목을 internal 로 바꾸고 바꾼 수를 반환한다. `impact` 가 없는 항목은 계약 검증이 거부하도록 그대로 둔다."""
    hit = [i for i in items if i.get("impact") == "user" and _outside_terminal(i["en"])]
    for i in hit:
        i["impact"] = "internal"
    return len(hit)


def read_judged(asked: dict, judged_file: Path) -> tuple:
    """판정 파일을 읽어 원문과 결합한다. (완성된 릴리스, 거부 사유) 가운데 하나만 값이 있다.

    **판정기에서는 번호별 `impact`·`weight`·`ko` 만 받고 나머지는 `asked`(`judge_input`)에서 가져온다.** 판정기가
    원문을 옮겨 적으면 문구가 누락될 수 있다(v2.1.347). 병합과 판정 시험이 같은 기준을 적용하도록 모두 이 함수를 호출한다.
    """
    got, reason = _read_answer(judged_file, asked["version"])
    if reason:
        return None, reason
    items = got.get("items")
    if not isinstance(items, list) or not all(isinstance(i, dict) and type(i.get("n")) is int for i in items):
        return None, "판정이 번호가 있는 객체의 배열이 아님"
    gap = _number_gap([i["n"] for i in asked["items"]], [i["n"] for i in items])
    if gap:
        return None, gap

    judged = {i["n"]: i for i in items}
    # 누락된 값은 채우지 않는다. 아래의 계약 검증이 필수 키 누락으로 거부한다.
    # 입력에는 판정기에만 전달하는 안내(`terms`)도 있으므로 릴리스의 필드만 옮긴다.
    release = dict({k: asked[k] for k in ("version", "date", "url")}, items=[
        {"kind": a["kind"], **{k: judged[a["n"]][k] for k in ("impact", "weight", "ko") if k in judged[a["n"]]}, "en": a["en"]}
        for a in asked["items"]
    ])
    _hide_outside_terminal(release["items"])
    # 계약 위반도 릴리스 단위로 거부한다. 합친 전체를 검증하면 한 릴리스의 위반 때문에 나머지 릴리스까지 병합하지 못한다.
    # 아래의 `_from_another` 는 ko 의 형식을 검증한 뒤에만 사용할 수 있다.
    broken = _release_errors(release)
    if broken:
        return None, f"계약 위반 — {_summarize(broken)}"
    moved = [str(a["n"]) for a, i in zip(asked["items"], release["items"]) if _from_another(i, release["items"])]
    if moved:
        return None, f"다른 항목의 요약으로 보임 ({', '.join(moved)}번)"
    return release, ""


def _mentions(en: str, code: str) -> bool:
    """식별자를 이루는 낱말이 하나라도 원문에 있는지 확인한다. 있으면 그 원문을 풀어 적은 것으로 판단한다.

    전체를 비교하면 원문의 `-p` 를 `claude -p` 로, compaction 을 `/compact` 로 적은 정상 요약 때문에 릴리스가
    거부된다(v2.1.348 판정 시험). 그래서 낱말마다 앞뒤 기호를 제거하고 찾는다. 제거하면 두 글자 이하인 `-p`·`?` 는 어느
    문장에나 있을 수 있으므로 기호를 포함하여 찾거나 독립된 낱말(`/cd` 의 cd)일 때만 인정한다.
    """
    en = en.lower()
    words = [(EDGE_RE.sub("", w), w) for w in code.lower().split()]
    return any(core in en if len(core) > 2 else w in en or core in en.split() for core, w in words)


def _from_another(item: dict, items: list) -> bool:
    """`ko` 의 백틱 식별자가 자기 원문에는 없고 다른 항목의 원문에 같은 백틱 식별자로 있는지 확인한다.

    번호는 맞지만 다른 항목의 내용을 적은 판정은 번호 대조로 알 수 없다. 판정기가 `/fast on|off` 처럼 줄여 적거나
    대소문자를 바꾼 경우와 다른 원문의 문장에 같은 글자가 우연히 포함된 경우는 제외한다.
    LIMIT: 서로 바뀐 요약을 모두 찾지는 못한다. 식별자가 없거나 그 낱말이 자기 원문에 (다른 낱말의 일부로라도) 있으면
    찾지 못한다
    이유 = 한국어 요약과 영어 원문의 뜻을 비교하려면 모델을 한 번 더 호출해야 한다
    해제 = 찾지 못한 사례가 실제 데이터에서 발견될 때
    """
    strange = {x for x in CODE_RE.findall(item["ko"]) if not _mentions(item["en"], x)}
    return any(strange & set(CODE_RE.findall(other["en"])) for other in items if other is not item)


def merge(pending_file: Path, judged_dir: Path, summaries: Path) -> tuple:
    """판정 결과를 병합하고 (거부 사유 목록, 병합한 버전 목록)을 반환한다.

    **통과한 릴리스만 병합한다.** 한 릴리스의 거부로 전체를 중단하면 나머지 릴리스도 병합하지 못하고 원본 피드(최근
    10개)에서 빠진 릴리스는 다시 받을 수 없다. 거부가 있으면 워크플로가 실행을 실패로 끝내 오너에게 알린다.

    훅은 이 파일을 신뢰하고 읽으므로 **검증을 통과한 뒤 원자적으로** 쓴다.
    영역은 병합한 뒤 `attach_areas` 가 추가한다.
    """
    errs, accepted = [], []
    for asked in json.loads(pending_file.read_text(encoding="utf-8"))["releases"]:
        release, reason = read_judged(asked, judged_dir / f"{asked['version']}.json")
        if reason:
            errs.append(f"{asked['version']}: {reason}")
        else:
            accepted.append(release)

    if not accepted:
        return errs, []

    data = json.loads(summaries.read_text(encoding="utf-8"))
    data["releases"] = sorted(accepted + data["releases"], key=_order_key, reverse=True)
    data["generated"] = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    broken = validate_data(data)
    if broken:
        # 릴리스별 검증을 통과했으나 합친 결과가 계약을 위반한 경우다(버전 중복 · 기존 데이터의 위반). 파일을 쓰지 않고 사유를 반환한다.
        return errs + [f"병합 결과가 계약 위반: {m}" for m in broken], []

    _write_json_atomic(summaries, data)
    return errs, sorted(r["version"] for r in accepted)


# 원문의 대괄호 접두어 → 영역. 접두어로 영역을 알 수 있는 항목은 판정기에 묻지 않는다. 같은 접두어가 수십 개 이어지는
# 릴리스에서 판정기가 답의 수를 틀렸다(v2.1.336, `[VSCode]` 83개 → 80개). 목록에 없는 접두어는 판정기가 정한다.
AREA_BY_PREFIX = {
    "[VSCode]": "ide-desktop",
    "[Claude Tag]": "claude-tag",
    "[Claude Code on the web]": "cloud-sessions",
    "[Cloud sessions]": "cloud-sessions",
    "[Code Review]": "code-review",
    "[Remote Control]": "remote-control",
}


def _area_by_prefix(item: dict):
    """원문 접두어로 정해지는 영역. 정해지지 않으면 None."""
    m = PREFIX_RE.match(item["en"])
    return AREA_BY_PREFIX.get(m.group(1)) if m else None


def _to_ask(release: dict) -> dict:
    """판정기에 물을 항목 — {번호: 항목}. 번호는 릴리스 안의 순번(1부터)이다."""
    return {str(n): it for n, it in enumerate(release["items"], 1) if _area_by_prefix(it) is None}


def _untagged(release: dict) -> bool:
    """영역이 없는 항목이 하나라도 있는 릴리스인지 확인한다. 항목이 0개면 해당하지 않는다."""
    return any("area" not in it for it in release.get("items", []))


def area_pending(summaries: Path, out_dir: Path, limit: int = None) -> int:
    """영역이 없는 릴리스의 영역 판정 입력을 최신순으로 `limit` 개까지 쓴다.

    **대상은 새로 판정한 릴리스가 아니라 영역이 없는 모든 릴리스다.** 새로 판정할 때만 물으면 그 호출이 실패한
    릴리스에는 영역이 계속 없는 상태로 남는다.

    영역 판정이 `impact`·`weight`·`ko` 의 영향을 받지 않도록 입력에는 번호(`n`)와 원문(`en`)만 넣는다.
    접두어로 영역이 정해지는 항목은 제외한다.
    """
    data = json.loads(summaries.read_text(encoding="utf-8"))
    picked = [r for r in data["releases"] if _untagged(r)][:limit]
    if out_dir.exists():
        for stale in out_dir.glob("*.json"):
            stale.unlink()
    out_dir.mkdir(parents=True, exist_ok=True)
    for r in picked:
        if not VERSION_RE.fullmatch(r["version"]):
            raise ValueError(f"파일명으로 쓸 수 없는 버전: {r['version']!r}")
        body = {"version": r["version"], "items": [{"n": int(n), "en": it["en"]} for n, it in _to_ask(r).items()]}
        (out_dir / f"{r['version']}.json").write_text(json.dumps(body, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return len(picked)


def attach_areas(pending_dir: Path, areas_dir: Path, summaries: Path) -> tuple:
    """영역 판정 결과를 summaries.json 에 추가하고 (추가한 버전 목록, 추가하지 못한 사유 목록)을 반환한다.

    추가하지 못한 릴리스는 영역이 없는 상태로 남아 다음 실행에서 다시 대상이 된다. merge 와 마찬가지로 전체 계약을
    통과한 뒤 원자적으로 쓴다.
    """
    data = json.loads(summaries.read_text(encoding="utf-8"))
    by_version = {r.get("version"): r for r in data["releases"]}
    tagged, missing = [], []
    for f in sorted(pending_dir.glob("*.json")):
        v = f.stem
        rel = by_version.get(v)
        if rel is None:
            missing.append(f"{v}: 요약 파일에 없는 버전")
            continue
        reason = _attach_area(rel, areas_dir / f"{v}.json")
        if reason:
            missing.append(f"{v}: {reason}")
        else:
            tagged.append(v)
    if not tagged:
        return [], missing
    broken = validate_data(data)
    if broken:
        # 릴리스별 검증으로 찾지 못한 위반이다. 파일을 쓰지 않고 사유를 반환한다.
        return [], missing + [f"영역을 추가한 결과가 계약 위반: {m}" for m in broken]
    _write_json_atomic(summaries, data)
    return tagged, missing


def _attach_area(release: dict, area_file: Path) -> str:
    """영역 판정 결과(`prompts/area.md` 의 출력)를 릴리스에 추가한다. 추가하지 못하면 사유를, 추가하면 빈 문자열을 반환한다.

    요청한 번호와 답한 번호가 다르면 다른 항목의 영역이 섞였을 수 있으므로 전체를 거부한다. 접두어로 정해지는 항목은
    여기서 채운다. 사본이 계약을 통과할 때만 실제 릴리스를 변경한다.
    """
    got, reason = _read_answer(area_file, release["version"])
    if reason:
        return reason
    areas = got.get("areas")
    if not isinstance(areas, dict):
        return "영역이 번호를 키로 하는 객체가 아님"
    gap = _number_gap(list(_to_ask(release)), list(areas))
    if gap:
        return gap
    candidate = dict(release, items=[
        dict(it, area=areas.get(str(n), [_area_by_prefix(it)]))
        for n, it in enumerate(release["items"], 1)
    ])
    broken = _release_errors(candidate)
    if broken:
        return f"영역이 계약 위반 — {_summarize(broken)}"
    release["items"] = candidate["items"]
    return ""


def hide_outside_terminal(summaries: Path) -> int:
    """모든 릴리스에 `OUTSIDE_TERMINAL` 을 적용하고 바꾼 항목 수를 반환한다. 바꾼 항목이 없으면 파일을 쓰지 않는다.

    새 판정에는 `read_judged` 가 이미 적용한다. 표에 추가한 머리말을 기존 요약에도 적용하기 위해 매번 전체를 확인한다.
    """
    data = json.loads(summaries.read_text(encoding="utf-8"))
    hidden = sum(_hide_outside_terminal(r["items"]) for r in data["releases"])
    if hidden:
        _write_json_atomic(summaries, data)
    return hidden


def normalize_terms(summaries: Path) -> tuple:
    """모든 릴리스의 `ko` 를 용어표의 표기로 바꾸고 (바꾼 항목 수, 전부 바꾸면 `KO_TARGET` 을 초과하는 항목)을 반환한다.

    초과하는 항목은 백틱과 따옴표를 제외하고 용어만 바꾸며, 그래도 초과하면 유지한다.

    용어표에 추가한 용어를 기존 요약에도 적용하기 위해 매번 전체를 확인한다. 바꾼 항목이 없으면 파일을 쓰지 않는다.
    """
    data = json.loads(summaries.read_text(encoding="utf-8"))
    changed, too_long = 0, []
    for r in data["releases"]:
        for it in r["items"]:
            # 판정할 때 이미 목표를 초과한 요약은 더 길어지지 않는 범위에서만 바꾼다.
            limit = max(KO_TARGET, len(it["ko"]))
            ko = terms.normalize(it["ko"], it["en"])
            if len(ko) > limit:
                too_long.append(f"{r['version']}: {it['ko']}")
                # 백틱 · 따옴표를 추가하여 상한을 초과한 경우에는 용어만 바꾼다.
                ko = terms.normalize_terms(it["ko"], it["en"])
            if ko == it["ko"] or len(ko) > limit:
                continue
            it["ko"] = ko
            changed += 1
    if changed:
        broken = validate_data(data)
        if broken:
            raise ValueError(f"용어를 바꾼 결과가 계약 위반 — {_summarize(broken)}")
        _write_json_atomic(summaries, data)
    return changed, too_long


# ── 검증 ──────────────────────────────────────────────────────────────────
# 의존성을 표준 라이브러리로 제한하므로 jsonschema 를 사용하지 않고 이 계약에 필요한 키워드만 직접 검사한다.
# 스키마에 다른 키워드를 추가하면 여기에도 구현해야 적용된다.


def _check(obj, spec, defs, path, errs):
    if not isinstance(obj, dict):
        errs.append(f"{path}: 객체가 아님")
        return
    props = spec.get("properties", {})
    for k in spec.get("required", []):
        if k not in obj:
            errs.append(f"{path}: 필수 키 '{k}' 없음")
    if spec.get("additionalProperties") is False:
        for k in obj:
            if k not in props:
                errs.append(f"{path}: 계약에 없는 키 '{k}'")
    for k, v in obj.items():
        p = props.get(k)
        if not p:
            continue
        here = f"{path}.{k}"
        if "const" in p and v != p["const"]:
            errs.append(f"{here}: {p['const']} 이어야 함 → {v!r}")
        if "enum" in p and v not in p["enum"]:
            errs.append(f"{here}: {p['enum']} 중 하나여야 함 → {v!r}")
        # match 를 사용하면 `$` 가 끝의 개행 앞에서도 일치하여 "v2.1.251\n" 이 통과한다. 훅은 버전을 통지 기록과 문자열로
        # 비교하므로 그런 값은 일치하지 않아 세션마다 다시 통지된다.
        if "pattern" in p and not re.fullmatch(p["pattern"], str(v)):
            errs.append(f"{here}: 형식 불일치 → {v!r}")
        if p.get("type") == "integer":
            if not isinstance(v, int) or isinstance(v, bool):
                errs.append(f"{here}: 정수여야 함 → {v!r}")
            elif not p.get("minimum", -1 << 62) <= v <= p.get("maximum", 1 << 62):
                errs.append(f"{here}: 범위 밖 → {v}")
        if p.get("type") == "string":
            if not isinstance(v, str):
                errs.append(f"{here}: 문자열이어야 함 → {v!r}")
            elif len(v) < p.get("minLength", 0):
                errs.append(f"{here}: 비어 있음")
            elif "maxLength" in p and len(v) > p["maxLength"]:
                errs.append(f"{here}: {p['maxLength']}자 상한 초과 ({len(v)}자)")
        if p.get("type") == "array":
            if not isinstance(v, list):
                errs.append(f"{here}: 배열이어야 함")
                continue
            if not p.get("minItems", 0) <= len(v) <= p.get("maxItems", 1 << 62):
                errs.append(f"{here}: 원소 수가 범위 밖 → {len(v)}")
            allowed = p.get("items", {}).get("enum")
            if allowed is not None:
                for i, el in enumerate(v):
                    if el not in allowed:
                        errs.append(f"{here}[{i}]: 목록에 없는 값 → {el!r}")
            ref = p.get("items", {}).get("$ref", "")
            name = ref.rsplit("/", 1)[-1] if ref else None
            if name:
                for i, el in enumerate(v):
                    _check(el, defs[name], defs, f"{here}[{i}]", errs)


def _order_key(release: dict) -> tuple:
    """병합할 때의 정렬과 정렬 검증에 사용하는 키. 훅은 버전의 대소를 비교하지 않고 이 순서에 의존한다.

    문자열로 비교하면 v2.1.9 > v2.1.10 이 되므로 버전을 정수 튜플로 비교한다.
    """
    return (release.get("date", ""), tuple(int(n) for n in re.findall(r"\d+", str(release.get("version", "")))))


@functools.lru_cache(maxsize=None)
def _schema() -> dict:
    """계약 스키마."""
    return json.loads((ROOT / "schema/summaries.schema.json").read_text(encoding="utf-8"))


def _summarize(errs: list) -> str:
    """오류 목록을 거부 사유 한 줄로 줄인다. 첫 오류와 나머지 건수를 표시한다."""
    return errs[0] + (f" 외 {len(errs) - 1}건" if len(errs) > 1 else "")


def _write_json_atomic(path: Path, data: dict) -> None:
    """임시 파일에 쓰고 rename 한다. 다른 프로세스가 일부만 기록된 파일을 읽지 않게 한다."""
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def _release_errors(release: dict) -> list:
    """릴리스 하나를 계약의 `release` 정의로 검증한다."""
    schema = _schema()
    errs = []
    _check(release, schema["$defs"]["release"], schema["$defs"], str(release.get("version")), errs)
    return errs


def validate_data(data: dict, label: str = "summaries") -> list:
    """파일이 아니라 **데이터**를 검증한다. 파일에 쓰기 전에도 같은 검사를 하기 위해서다."""
    schema = _schema()
    errs = []
    _check(data, schema, schema["$defs"], label, errs)

    releases = data.get("releases")
    # 형식 오류는 위에서 이미 추가했다. 계속 순회하면 예외가 발생하여 오류 목록을 반환하지 못한다.
    if not isinstance(releases, list) or not all(isinstance(r, dict) for r in releases):
        return errs

    # 정렬은 JSON Schema 로 표현할 수 없어 여기서 검증한다. 훅이 배열 안 위치로 판정하므로 순서가 틀리면 통지가 누락된다.
    # 원본 피드에는 날짜가 같은 릴리스가 있으므로 날짜뿐 아니라 버전도 비교한다.
    keys = [_order_key(r) for r in releases]
    if keys != sorted(keys, reverse=True):
        errs.append("releases: 최신 우선 정렬이 아님 (훅이 배열 위치로 통지를 판정한다)")

    # 훅은 통지 기록과 일치하는 **첫** 원소를 찾으므로 버전이 중복되면 통지할 릴리스가 누락된다.
    seen = set()
    for r in releases:
        v = r.get("version")
        if v in seen:
            errs.append(f"releases: version 중복 → {v!r}")
        seen.add(v)
    return errs


def validate(path: Path) -> list:
    return validate_data(json.loads(path.read_text(encoding="utf-8")), path.name)


def main() -> int:
    # 기본 인코딩이 UTF-8 이 아닌 환경에서 한국어를 출력하면 UnicodeEncodeError 가 발생한다.
    for stream in (sys.stdout, sys.stderr):
        stream.reconfigure(encoding="utf-8")

    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)

    e = sub.add_parser("extract", help="atom 에서 요약할 항목을 추출한다")
    e.add_argument("--url", default=ATOM_URL)
    e.add_argument("--out", type=Path, default=ROOT / "data/extracted.json")

    pd = sub.add_parser("pending", help="아직 판정되지 않은 릴리스만 선별한다")
    pd.add_argument("--extracted", type=Path, default=ROOT / "data/extracted.json")
    pd.add_argument("--summaries", type=Path, default=ROOT / "data/summaries.json")
    pd.add_argument("--out", type=Path, default=ROOT / "data/pending.json")
    pd.add_argument("--split-dir", type=Path, default=None, help="판정 입력을 쓸 디렉터리 (큰 릴리스는 여러 파일로 나눈다)")
    pd.add_argument("--glossary", type=Path, default=None, help="판정기에 전달할 임시 용어표 (파일이 없으면 저장소의 용어표)")

    mg = sub.add_parser("merge", help="판정 결과를 summaries.json 에 병합한다")
    mg.add_argument("--pending", type=Path, default=ROOT / "data/pending.json")
    mg.add_argument("--judged-dir", type=Path, default=ROOT / "data/judged", help="릴리스별 판정 파일이 있는 디렉터리")
    mg.add_argument("--summaries", type=Path, default=ROOT / "data/summaries.json")

    ap_ = sub.add_parser("area-pending", help="영역이 없는 릴리스의 영역 판정 입력을 쓴다")
    ap_.add_argument("--summaries", type=Path, default=ROOT / "data/summaries.json")
    ap_.add_argument("--out-dir", type=Path, default=ROOT / "data/area-pending")
    ap_.add_argument("--limit", type=int, default=None, help="한 실행에 물을 릴리스 상한 (최신부터)")

    at = sub.add_parser("attach-area", help="영역 판정 결과를 summaries.json 에 추가한다")
    at.add_argument("--pending-dir", type=Path, default=ROOT / "data/area-pending")
    at.add_argument("--areas-dir", type=Path, default=ROOT / "data/areas")
    at.add_argument("--summaries", type=Path, default=ROOT / "data/summaries.json")

    sc = sub.add_parser("scope", help="터미널 밖에서만 발생하는 변경을 화면에서 숨긴다")
    sc.add_argument("--summaries", type=Path, default=ROOT / "data/summaries.json")

    tm = sub.add_parser("terms", help="요약의 용어를 용어표의 표기로 바꾼다")
    tm.add_argument("--summaries", type=Path, default=ROOT / "data/summaries.json")

    v = sub.add_parser("validate", help="summaries.json 을 계약과 대조한다")
    v.add_argument("file", type=Path)

    args = ap.parse_args()

    if args.cmd == "extract":
        data = extract(args.url)
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        total = sum(len(r["items"]) for r in data["releases"])
        shown = args.out.relative_to(ROOT) if args.out.is_relative_to(ROOT) else args.out
        print(f"✓ {shown} — 릴리스 {len(data['releases'])} · 항목 {total}")
        empty = [r["version"] for r in data["releases"] if not r["items"]]
        if empty:
            print(f"  항목 없는 릴리스: {', '.join(empty)}")
        return 0

    if args.cmd == "pending":
        n = pending(args.extracted, args.summaries, args.out, args.split_dir, args.glossary)
        # 판정할 릴리스가 없어도 영역이 없는 릴리스가 있으면 판정기를 설치해야 하므로 그 수도 출력한다.
        untagged = 0
        if args.summaries.exists():
            untagged = sum(map(_untagged, json.loads(args.summaries.read_text(encoding="utf-8"))["releases"]))
        print(f"✓ 판정 대기 릴리스 {n} · 영역 없는 릴리스 {untagged}")
        # 워크플로는 두 값이 모두 0이면 이후의 판정 단계를 건너뛴다.
        gh = os.environ.get("GITHUB_OUTPUT")
        if gh:
            with open(gh, "a", encoding="utf-8") as f:
                f.write(f"count={n}\n")
                f.write(f"untagged={untagged}\n")
        return 0

    if args.cmd == "merge":
        errs, merged = merge(args.pending, args.judged_dir, args.summaries)
        print(f"✓ {args.summaries.name} — 병합한 릴리스 {len(merged)}: {', '.join(merged) or '없음'}")
        for m in errs:
            print(f"  거부: {m}", file=sys.stderr)
        # 거부가 있어도 0 으로 끝낸다. 워크플로가 통과한 릴리스를 커밋한 뒤 거부 수를 확인하여 실패로 끝낸다.
        gh = os.environ.get("GITHUB_OUTPUT")
        if gh:
            with open(gh, "a", encoding="utf-8") as f:
                f.write(f"rejected={len(errs)}\n")
                f.write(f"merged={', '.join(merged)}\n")
        return 0

    if args.cmd == "scope":
        hidden = hide_outside_terminal(args.summaries)
        print(f"✓ {args.summaries.name} — 숨김으로 바꾼 항목 {hidden}")
        gh = os.environ.get("GITHUB_OUTPUT")
        if gh:
            with open(gh, "a", encoding="utf-8") as f:
                f.write(f"hidden={hidden}\n")
        return 0

    if args.cmd == "area-pending":
        n = area_pending(args.summaries, args.out_dir, args.limit)
        print(f"✓ 영역 판정 대기 릴리스 {n}")
        gh = os.environ.get("GITHUB_OUTPUT")
        if gh:
            with open(gh, "a", encoding="utf-8") as f:
                f.write(f"count={n}\n")
        return 0

    if args.cmd == "attach-area":
        tagged, missing = attach_areas(args.pending_dir, args.areas_dir, args.summaries)
        print(f"✓ {args.summaries.name} — 영역을 추가한 릴리스 {len(tagged)}: {', '.join(tagged) or '없음'}")
        for m in missing:
            print(f"  영역 누락: {m}", file=sys.stderr)
        # 추가하지 못한 릴리스는 다음 실행에서 다시 대상이 되므로 0 으로 끝낸다. 그 수는 워크플로가 확인하여 알린다.
        gh = os.environ.get("GITHUB_OUTPUT")
        if gh:
            with open(gh, "a", encoding="utf-8") as f:
                f.write(f"missing={len(missing)}\n")
                f.write(f"tagged={', '.join(tagged)}\n")
        return 0

    if args.cmd == "terms":
        changed, too_long = normalize_terms(args.summaries)
        print(f"✓ {args.summaries.name} — 용어를 바꾼 항목 {changed}")
        for m in too_long:
            print(f"  {KO_TARGET}자를 초과하여 전부 바꾸지 못함: {m}", file=sys.stderr)
        table, skipped = terms.load()
        waiting = [terms.name_of(r) for r in table["terms"] if r.get("undecided")]
        if waiting:
            print(f"::warning::미정 상태로 merge 되어 적용하지 않은 용어 {len(waiting)}개: {', '.join(waiting)}")
        for m in skipped:
            print(f"::warning::기록의 표기를 적용하지 못함: {m}")
        gh = os.environ.get("GITHUB_OUTPUT")
        if gh:
            with open(gh, "a", encoding="utf-8") as f:
                f.write(f"changed={changed}\n")
        return 0

    errs = validate(args.file)
    if errs:
        print(f"✗ {args.file} — 계약 위반 {len(errs)}", file=sys.stderr)
        for m in errs:
            print(f"  {m}", file=sys.stderr)
        return 1
    print(f"✓ {args.file} — 계약 통과")
    return 0


if __name__ == "__main__":
    sys.exit(main())
