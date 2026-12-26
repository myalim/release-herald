#!/usr/bin/env python3
"""releases.atom 에서 요약 재료를 뽑고, 완성된 summaries.json 을 계약과 대조한다.

이 스크립트는 파이프라인의 **양끝**만 맡는다 — 가운데(한국어 요약·impact·weight 판정)는
LLM 이 번호별 값으로 답한다. 원문은 LLM 을 거치지 않고 이 스크립트가 번호로 붙인다.

의존성은 표준 라이브러리뿐이다.

  extract   atom → 중간 JSON (version·date·url·items[kind,en])
  pending   아직 판정되지 않은 릴리스만 추린다 · --split-dir 에 LLM 입력을 나눠 쓴다
  merge     판정 결과를 summaries.json 에 병합한다 (LLM 출력 검사 포함)
  scope     터미널 밖에서만 겪는 변경을 화면에서 숨긴다 (모든 릴리스 · 모델을 부르지 않는다)
  terms     요약의 용어를 용어표의 표기로 맞춘다 (모든 릴리스 · 모델을 부르지 않는다)
  validate  summaries.json 이 스키마를 만족하나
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
# Added 21 이었고 나머지는 [VSCode]·Bug·/goal: 처럼 흩어져 other 로 접힌다.
# kind 는 원문에서 유래한 **사실**이라 impact 판정이 바뀌어도 다시 뽑을 필요가 없다.
KIND_BY_PREFIX = {
    "added": "added",
    "changed": "changed",
    "improved": "improved",
    "fixed": "fixed",
}


def strip_html(fragment: str) -> str:
    """<li> 안의 HTML 을 읽을 수 있는 평문으로 만든다.

    <code> 만 백틱으로 살린다 — 옵션명·플래그·이벤트명이 그 안에 들어 있고, 그것이
    Claude 가 나중에 정확히 짚어야 할 식별자다(화면에서 잘린 항목을 물으면 이것으로 답한다).
    나머지 태그는 버린다.
    """
    s = re.sub(r"<code>(.*?)</code>", r"`\1`", fragment, flags=re.S)
    s = re.sub(r"<[^>]+>", "", s)
    # 원문이 이중 인코딩된 자리가 있다(`claude attach &lt;id&gt;` 처럼) — ElementTree 가
    # 한 겹 풀어 주므로 남은 한 겹을 여기서 푼다.
    s = html.unescape(s)
    return " ".join(s.split())


# 플랫폼·영역 접두어. 실측에서 `[VSCode] Fixed …`·`Windows: Fixed …` 처럼 동사 앞에 붙어
# 그대로 읽으면 전부 other 로 빠졌다(11개 중 4개).
PREFIX_RE = re.compile(r"^(\[[^\]]+\]|[A-Za-z][A-Za-z/ ]{0,20}:)\s*")
CODE_RE = re.compile(r"`([^`]+)`")
EDGE_RE = re.compile(r"^\W+|\W+$")
# 버전이 판정 입출력의 **파일명**이 되므로, 경로 구분자·상대경로가 섞이지 않는지 본다.
VERSION_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}")

# 367항목 릴리스(v2.1.326)를 통째로 물었을 때 판정기가 응답마다 약 50항목씩 나눠 쓰다 턴 상한에
# 걸렸다(실측) — 응답 하나에 Write 한 번으로 끝날 크기로 묶는다.
# `@` 는 VERSION_RE 밖이라 버전과 섞이지 않는다. classify-all.sh 도 이 구분자를 그대로 쓴다.
CHUNK_SIZE = 40
CHUNK_SEP = "@"


def kind_of(text: str) -> str:
    """원문 접두어에서 kind 를 읽는다.

    원문 그대로 먼저 보고, 못 읽었을 때만 접두어를 벗겨 다시 본다 — 순서를 뒤집으면
    `Added a new command: /foo` 처럼 문장 중간의 콜론까지 접두어로 잘라 오탐이 난다.
    두 번 다 못 읽으면 other 다. `Removed`·`Updated` 처럼 드문 동사(각 1건)를 enum 에
    들이지 않는 이유는, kind 가 원문에서 유래한 **사실**이라 해석을 섞으면 그 성질을 잃기
    때문이다 — 실제 판정은 impact·weight 가 한다.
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
        # version 은 통지 기록과 문자열 일치로 대조하는 키라 태그 그 자체여야 한다. title 은
        # 사람이 붙이는 릴리스 **이름**이고 — 지금은 태그와 같지만 그것이 계약은 아니다 —
        # 이름이 붙는 날 pattern 에 걸려 생성이 멈춘다. href 의 /tag/ 뒤가 태그를 확정적으로 준다.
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

    # atom 이 최신 우선으로 주지만 그것에 기대지 않는다 — 정렬이 훅과의 계약이고(훅이 배열 안 위치로 통지를 판정한다),
    # 그 계약을 지키는 책임이 생성기에 있다. sort 가 안정 정렬이라 같은 날짜는 피드 순서를
    # 그대로 유지한다.
    releases.sort(key=lambda r: r["date"], reverse=True)
    return {"source": url, "releases": releases}


# ── 판정 전후 ─────────────────────────────────────────────────────────────
# 가운데(요약·분류)를 LLM 이 채우므로, 그 앞에서 **무엇을 물을지**를 좁히고 뒤에서 **답을 검사**한다.
# 이미 판정된 버전을 다시 묻지 않는 것이 재현성과 사용량 양쪽에 걸린다.


def judge_input(release: dict) -> dict:
    """판정할 릴리스 — 판정 시험(trial.py)도 같은 것을 넘겨야 실제 판정을 잰다.

    `n` 은 릴리스 안 자리(1부터)다. 판정기는 원문을 되돌려 쓰지 않고 이 번호로만 답하므로, 나누거나 대조하는 쪽에서
    다시 매기지 않는다.
    """
    return {
        "version": release["version"],
        "date": release["date"],
        "url": release["url"],
        "items": [{"n": n, "kind": i["kind"], "en": i["en"]} for n, i in enumerate(release["items"], 1)],
    }


def pending(extracted: Path, summaries: Path, out: Path, split_dir: Path = None, glossary: Path = None) -> int:
    """summaries.json 에 없는 릴리스만 추려 낸다.

    무엇을 넘기는지는 `judge_input` 이, 함께 주는 용어 표기는 `_chunks` 가 갖는다. `out` 은 merge 가 원문을 가져오는 자리이고 판정기는 읽지 않는다.
    `glossary` 는 확인 PR 의 표기까지 포함한 임시 용어표다. 열린 PR 이 없으면 파일이 없으므로 저장소의 용어표를 사용한다.
    """
    ext = json.loads(extracted.read_text(encoding="utf-8"))
    known = set()
    if summaries.exists():
        known = {r.get("version") for r in json.loads(summaries.read_text(encoding="utf-8")).get("releases", [])}

    fresh = [judge_input(r) for r in ext["releases"] if r["version"] not in known]
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps({"releases": fresh}, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    # split_dir 이 주어지면 **판정 입력 파일**을 더 쓴다(나누는 단위는 `_chunks`) — 판정을 나눠 부르기 위한 입력이다.
    if split_dir is not None:
        # 앞선 실행분이 남으면 이미 판정된 릴리스를 다시 묻게 된다.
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
    # 조각 번호를 0 으로 채운다 — 판정 루프가 파일 이름 정렬로 마지막 조각을 찾는다. 조각 판정을 릴리스 하나로
    # 잇는 것은 판정 루프(`classify-all.sh`)이고, merge 는 릴리스마다 판정 파일 하나를 받는다.
    def ask(items: list) -> dict:
        # 표기를 알려 주는 용어는 그 조각의 원문에 나온 것뿐이다 — 표 전체를 넘기면 판정과 무관한 글이 는다.
        return dict(release, terms=terms.glossary([i["en"] for i in items], compiled), items=items)

    items = release["items"]
    if len(items) <= CHUNK_SIZE:
        return [(release["version"], ask(items))]
    return [
        (f"{release['version']}{CHUNK_SEP}{n:03d}", ask(items[start:start + CHUNK_SIZE]))
        for n, start in enumerate(range(0, len(items), CHUNK_SIZE), 1)
    ]


def _unique_keys(pairs: list) -> dict:
    """같은 키가 두 번 나오면 거부한다 — json 은 앞의 값을 조용히 버려 다른 항목의 답이 남을 수 있다.

    새 용어(`new_terms` 의 en · ko)는 판정이 아닌 참고 자료이므로 예외다. 중복 때문에 릴리스를 거부하지 않는다."""
    obj = dict(pairs)
    if set(obj) == {"en", "ko"}:
        return obj
    if len(obj) != len(pairs):
        raise ValueError("같은 키가 두 번 나옴")
    return obj


def _read_answer(answer_file: Path, version: str) -> tuple:
    """판정기가 쓴 파일을 읽는다 — (내용, 못 쓰는 사유). 요약 판정과 영역 판정이 함께 쓴다.

    판정기가 성공으로 끝나고도 파일을 안 쓸 수 있다(턴 예산 소진 등) — traceback 대신 사유를 돌려준다.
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
    """물은 번호와 답한 번호가 하나씩 맞지 않는 사유. 맞으면 빈 문자열 — 어긋나면 다른 항목의 답이 섞였을 수 있다."""
    count = Counter(answered)
    gaps = {
        "빠짐": [n for n in asked if n not in count],
        "묻지 않음": [n for n in count if n not in asked],
        "두 번": [n for n, c in count.items() if c > 1],
    }
    if not any(gaps.values()):
        return ""
    said = [f"{k} {', '.join(map(str, ns)) or '없음'}" for k, ns in gaps.items()]
    return f"번호가 다름 ({' · '.join(said)})"


# 원문의 머리말 → (그 변경을 겪는 데 필요한 환경, 그래도 터미널에서 겪는 항목의 표현). 별도의 환경 설정 없이 터미널에서
# Claude Code 를 쓰는 사람은 겪지 않으므로 `impact` 를 internal 로 정한다. 판정기에 맡기면 같은 머리말을 호출마다 통째로
# 숨기거나 보였다(`[VSCode]` 157항목에서 숨긴 수가 시험마다 97 · 128 · 17). 뒤의 표현이 있으면 판정기의 답을 그대로 쓴다.
# 터미널에서 시작하는 `[Cloud sessions]` · `[Remote Control]` 은 넣지 않는다.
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
    """터미널 밖의 항목을 internal 로 바꾸고 바꾼 수를 낸다. `impact` 가 없는 항목은 계약 검증이 짚게 둔다."""
    hit = [i for i in items if i.get("impact") == "user" and _outside_terminal(i["en"])]
    for i in hit:
        i["impact"] = "internal"
    return len(hit)


def read_judged(asked: dict, judged_file: Path) -> tuple:
    """판정 파일을 읽어 물은 원문에 붙인다. (완성된 릴리스, 못 받는 사유) — 둘 중 하나만 있다.

    **판정기에서는 번호별 `impact`·`weight`·`ko` 만 받고 나머지는 `asked`(`judge_input`)에서 가져온다** — 판정기가 원문을 옮겨 적게 했더니 문구 하나를 빠뜨려 릴리스가 통째로 거부됐다(v2.1.347).
    병합과 판정 시험이 같은 기준으로 거르도록 둘 다 이 함수를 부른다.
    """
    got, reason = _read_answer(judged_file, asked["version"])
    if reason:
        return None, reason
    items = got.get("items")
    if not isinstance(items, list) or not all(isinstance(i, dict) and type(i.get("n")) is int for i in items):
        return None, "판정이 번호 붙은 객체 배열이 아님"
    gap = _number_gap([i["n"] for i in asked["items"]], [i["n"] for i in items])
    if gap:
        return None, gap

    judged = {i["n"]: i for i in items}
    # 빠진 값은 채우지 않는다 — 아래 계약 검증이 필수 필드 누락으로 짚는다.
    # 입력에는 판정기에게만 주는 안내(`terms`)도 있어 릴리스의 필드만 옮긴다.
    release = dict({k: asked[k] for k in ("version", "date", "url")}, items=[
        {"kind": a["kind"], **{k: judged[a["n"]][k] for k in ("impact", "weight", "ko") if k in judged[a["n"]]}, "en": a["en"]}
        for a in asked["items"]
    ])
    _hide_outside_terminal(release["items"])
    # 계약 위반도 릴리스 단위로 거른다 — 합친 전체를 한 번에 검증하면 한 릴리스의 80자를 넘은
    # ko 하나로 그 실행의 나머지 릴리스까지 함께 막힌다. 뒤바뀜 검사는 ko 의 형태를 믿고 읽으므로 이 뒤다.
    broken = _release_errors(release)
    if broken:
        return None, f"계약 위반 — {_summarize(broken)}"
    moved = [str(a["n"]) for a, i in zip(asked["items"], release["items"]) if _from_another(i, release["items"])]
    if moved:
        return None, f"다른 항목의 요약이 붙은 것으로 보임 ({', '.join(moved)}번)"
    return release, ""


def _mentions(en: str, code: str) -> bool:
    """식별자를 이루는 낱말이 하나라도 원문에 있나 — 하나라도 있으면 그 원문을 풀어 적은 것으로 본다.

    통째로 견주면 원문의 `-p` 를 `claude -p` 로, compaction 을 `/compact` 로 적은 정상 요약 하나로 릴리스가
    거부된다(v2.1.348 판정 시험). 그래서 낱말마다 앞뒤 기호를 떼고 찾되, 떼면 두 글자 이하인 `-p`·`?` 는 어느 문장에나
    있으므로 그대로 찾거나 홀로 선 낱말(`/cd` 의 cd)일 때만 센다.
    """
    en = en.lower()
    words = [(EDGE_RE.sub("", w), w) for w in code.lower().split()]
    return any(core in en if len(core) > 2 else w in en or core in en.split() for core, w in words)


def _from_another(item: dict, items: list) -> bool:
    """`ko` 의 백틱 식별자가 자기 원문에는 없고 다른 항목의 원문에 같은 백틱 식별자로 있나.

    번호만 받으면 번호는 맞고 내용이 옆 항목 것인 판정을 번호 대조로 알 수 없다. 판정기가 `/fast on|off` 처럼 줄여
    적거나 대소문자를 바꾼 것, 다른 원문의 문장 속에 우연히 든 글자는 세지 않는다. 자기 원문에 있나는 `_mentions` 가 본다.
    LIMIT: 요약이 밀리거나 바뀐 것을 다 잡지는 못한다 — 식별자가 없거나 그 낱말이 자기 원문에 (다른 낱말의
    일부로라도) 있는 요약은 걸리지 않는다
    이유 = 한국어 요약과 영어 원문의 뜻을 맞춰 보려면 모델을 한 번 더 불러야 한다
    해제 = 그런 뒤바뀜이 실제 데이터에서 발견될 때
    """
    strange = {x for x in CODE_RE.findall(item["ko"]) if not _mentions(item["en"], x)}
    return any(strange & set(CODE_RE.findall(other["en"])) for other in items if other is not item)


def merge(pending_file: Path, judged_dir: Path, summaries: Path) -> tuple:
    """판정 결과를 병합한다. **통과분만 넣고 어긋난 것은 사유와 함께 돌려준다.**

    전부 거부하지 않는 이유는 정체다 — 한 릴리스가 계속 어긋나면 나머지까지 함께 멈추고,
    원본 피드가 최근 10개만 담아 그 사이 릴리스가 피드에서 빠지면 생성기가 되찾지 못한다.
    대신 거부가 있으면 호출한 쪽이 빨간 run 으로 끝내 저자에게는 침묵하지 않는다.

    쓰기는 **검증을 통과한 뒤 원자적으로** 한다. 이 파일이 훅과의 유일한 접점이라 미검증
    상태나 부분 상태로 존재해서는 안 된다.

    돌려주는 것은 (거부 사유 목록, 병합한 버전 목록) — 커밋 메시지가 그 목록을 제목에 쓴다.
    영역은 여기서 다루지 않는다 — 병합 뒤 `attach_areas` 가 영역 없는 릴리스 전부를 대상으로 붙인다.
    """
    # 판정 파일은 릴리스마다 하나이고 이름이 버전이다(classify-all.sh). 하나를 못 받아도 나머지는 이어서 본다.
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
        # 여기까지 왔는데 계약을 어겼다면 대조가 못 잡는 종류다 — 쓰지 않고 그대로 알린다.
        return errs + [f"병합 결과가 계약 위반: {m}" for m in broken], []

    _write_json_atomic(summaries, data)
    return errs, sorted(r["version"] for r in accepted)


# 원문의 대괄호 접두어 → 영역. 접두어가 표면을 그대로 말해 주는 항목이라 판정기에 묻지 않는다 — 같은 접두어가
# 수십 개 이어지는 릴리스에서 판정기가 같은 답을 되풀이하다 개수를 틀렸다(v2.1.336, `[VSCode]` 83개 → 80개).
# 여기 없는 접두어는 판정기가 정한다.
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
    """판정기에 물을 항목 — {번호: 항목}. 번호는 릴리스 안 자리(1부터)라 입력과 출력이 같은 항목을 가리킨다."""
    return {str(n): it for n, it in enumerate(release["items"], 1) if _area_by_prefix(it) is None}


def _untagged(release: dict) -> bool:
    """영역을 아직 받지 못한 릴리스인가 — 항목이 하나라도 영역이 없으면 그렇다. 항목 0개는 받을 것이 없다."""
    return any("area" not in it for it in release.get("items", []))


def area_pending(summaries: Path, out_dir: Path, limit: int = None) -> int:
    """영역이 없는 릴리스를 골라 영역 판정 입력을 쓴다 — 최신부터, `limit` 개까지.

    **대상은 새로 판정된 릴리스가 아니라 영역이 없는 릴리스 전부다** — 판정할 때 한 번만 물으면 그 호출이
    한 번 실패한 릴리스는 영역이 영영 빠진다(이미 판정돼 다시 묻지 않는다). 영역이 없는 동안은 실행마다
    다시 대상이 되므로 실패가 스스로 메워지고, 기존 릴리스를 채우는 일도 같은 길로 끝난다.

    입력에는 번호(`n`)와 원문(`en`)만 넣는다 — `impact`·`weight`·`ko` 를 보여 주면 영역 판정이 그 값에 섞인다.
    접두어로 영역이 정해지는 항목은 넣지 않는다.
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
    """영역 판정 출력을 summaries.json 의 해당 릴리스에 붙인다. (붙인 버전 목록, 못 붙인 사유 목록).

    물은 릴리스(`pending_dir`)마다 결과를 대조해 붙이고, 못 붙인 것은 영역 없이 둔다 — 다음 실행에서 다시
    대상이 된다. 쓰기는 전체 계약을 통과한 뒤 원자적으로 한다(merge 와 같은 불변식).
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
        # 릴리스마다 검증한 뒤라 여기서 걸리면 붙이기가 못 잡는 종류다 — 쓰지 않고 그대로 알린다.
        return [], missing + [f"붙인 결과가 계약 위반: {m}" for m in broken]
    _write_json_atomic(summaries, data)
    return tagged, missing


def _attach_area(release: dict, area_file: Path) -> str:
    """영역 판정 출력(`prompts/area.md`)을 계약을 통과한 릴리스에 붙인다. 못 붙이면 사유, 붙였으면 빈 문자열.

    **영역 판정의 출력에서는 번호별 영역만 받는다** — 물은 번호와 답한 번호가 다르면 다른 항목의 영역이 섞였을
    수 있으므로 통째로 붙이지 않는다. 접두어로 정해지는 항목은 여기서 채운다. 사본에 붙여 계약을 본 뒤 통과할 때만 실제 릴리스에
    붙인다 — 이 릴리스는 이미 계약을 통과했으므로 사본의 위반은 영역의 것이고, 원본은 건드리지 않는다.
    """
    got, reason = _read_answer(area_file, release["version"])
    if reason:
        return reason
    areas = got.get("areas")
    if not isinstance(areas, dict):
        return "영역이 번호별 객체가 아님"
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
    """모든 릴리스에 `OUTSIDE_TERMINAL` 을 적용하고 바꾼 항목 수를 낸다. 바뀐 것이 없으면 파일도 쓰지 않는다.

    새 판정은 `read_judged` 가 이미 맞춘다. 매번 전부 보는 것은 표에 머리말을 더하면 예전 요약도 함께 맞추려는 것이다.
    """
    data = json.loads(summaries.read_text(encoding="utf-8"))
    hidden = sum(_hide_outside_terminal(r["items"]) for r in data["releases"])
    if hidden:
        _write_json_atomic(summaries, data)
    return hidden


def normalize_terms(summaries: Path) -> tuple:
    """모든 릴리스의 `ko` 를 용어표의 표기로 맞춘다. (바꾼 항목 수, 80자를 넘어 그대로 둔 항목).

    **새 릴리스만 보지 않고 매번 전부 본다** — 용어표에 용어를 더하면 예전 요약도 다음 실행에서 함께 맞춰진다.
    `ko` 말고는 건드리지 않는다. 바뀐 것이 없으면 파일도 쓰지 않는다.
    """
    data = json.loads(summaries.read_text(encoding="utf-8"))
    limit = _schema()["$defs"]["item"]["properties"]["ko"]["maxLength"]
    changed, too_long = 0, []
    for r in data["releases"]:
        for it in r["items"]:
            ko = terms.normalize(it["ko"], it["en"])
            if len(ko) > limit:
                too_long.append(f"{r['version']}: {it['ko']}")
                # 백틱 · 따옴표를 붙여 넘친 것이면 용어만이라도 맞춘다.
                ko = terms.normalize_terms(it["ko"], it["en"])
            if ko == it["ko"] or len(ko) > limit:
                continue
            it["ko"] = ko
            changed += 1
    if changed:
        broken = validate_data(data)
        if broken:
            raise ValueError(f"용어를 맞춘 결과가 계약 위반 — {_summarize(broken)}")
        _write_json_atomic(summaries, data)
    return changed, too_long


# ── 검증 ──────────────────────────────────────────────────────────────────
# jsonschema 를 쓰지 않는다 — 의존성을 표준 라이브러리로 묶었다. 계약이 얕아 필요한 제약이
# required·enum·pattern·범위·배열 원소(개수·목록)뿐이고, 그것만 직접 본다.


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
        # fullmatch 를 쓴다 — match 는 `$` 가 끝의 개행 앞에서도 맞아 "v2.1.251\n" 이 통과하고,
        # 훅이 통지 기록과 문자열 일치로 대조하므로 그런 값은 영영 매칭되지 않아 매 세션 재통지된다.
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
                # 이 상한이 곧 "화면 한 줄" 계약이라, 안 보면 계약이 없는 것과 같다.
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
    """정렬 검증 전용 키. 버전은 문자열이 아니라 정수 튜플로 비교한다.

    훅의 통지 판정에는 버전 대소 비교가 없고(배열 안 위치로 찾는다) 여기서도 되살리지
    않는다. 이 비교는 그 인덱스 판정이 딛는 **순서 자체**를 생성 시점에 확인하는 용도이고,
    정수 튜플이라 v2.1.9 > v2.1.10 이 되는 문자열 비교의 함정도 없다.
    """
    return (release.get("date", ""), tuple(int(n) for n in re.findall(r"\d+", str(release.get("version", "")))))


@functools.lru_cache(maxsize=None)
def _schema() -> dict:
    """계약 스키마. 한 실행 안에서 여러 번 검증해도 한 번만 읽는다."""
    return json.loads((ROOT / "schema/summaries.schema.json").read_text(encoding="utf-8"))


def _summarize(errs: list) -> str:
    """오류 목록을 거부 사유 한 줄로 — 첫 오류와 나머지 건수."""
    return errs[0] + (f" 외 {len(errs) - 1}건" if len(errs) > 1 else "")


def _write_json_atomic(path: Path, data: dict) -> None:
    """임시 파일에 쓰고 rename 한다 — 훅·병합이 부분 상태를 읽지 않게 한다."""
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def _release_errors(release: dict) -> list:
    """릴리스 하나를 계약의 `release` 정의로 검증한다 — merge 가 받아들이기 전에 건다."""
    schema = _schema()
    errs = []
    _check(release, schema["$defs"]["release"], schema["$defs"], str(release.get("version")), errs)
    return errs


def validate_data(data: dict, label: str = "summaries") -> list:
    """디스크가 아니라 **데이터**를 검증한다 — merge 가 쓰기 전에 같은 검사를 돌린다."""
    schema = _schema()
    errs = []
    _check(data, schema, schema["$defs"], label, errs)

    releases = data.get("releases")
    # 형태 오류는 위에서 이미 보고했다. 그래도 순회하면 보고 대신 traceback 이 나가고,
    # 계약 위반을 알리는 것이 이 도구의 존재 이유라 그 자리에서 빈손이 된다.
    if not isinstance(releases, list) or not all(isinstance(r, dict) for r in releases):
        return errs

    # 정렬은 JSON Schema 로 표현되지 않아 여기서 검증한다 — 훅이 배열 안 위치로 판정하므로
    # 이 순서가 깨지면 통지가 조용히 어긋난다. 날짜만 보면 같은 날 두 릴리스의 역전을 놓치는데,
    # 원본 피드에 같은 날짜 쌍이 실제로 있고 그 역전이 곧 통지 누락이다.
    keys = [_order_key(r) for r in releases]
    if keys != sorted(keys, reverse=True):
        errs.append("releases: 최신 우선 정렬이 아님 (훅이 배열 위치로 통지를 판정한다)")

    # 훅은 통지 기록과 일치하는 **첫** 원소를 찾으므로, 중복이 있으면 미통지 구간이 잘린다.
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
    # 한국어 요약과 ✓ 를 읽고 쓰므로 로케일 기본값에 맡기지 않는다 — LC_ALL=C 나 Windows
    # 기본 인코딩에서 UnicodeDecodeError/UnicodeEncodeError 로 죽는다.
    for stream in (sys.stdout, sys.stderr):
        stream.reconfigure(encoding="utf-8")

    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)

    e = sub.add_parser("extract", help="atom 에서 요약 재료를 뽑는다")
    e.add_argument("--url", default=ATOM_URL)
    e.add_argument("--out", type=Path, default=ROOT / "data/extracted.json")

    pd = sub.add_parser("pending", help="아직 판정되지 않은 릴리스만 추린다")
    pd.add_argument("--extracted", type=Path, default=ROOT / "data/extracted.json")
    pd.add_argument("--summaries", type=Path, default=ROOT / "data/summaries.json")
    pd.add_argument("--out", type=Path, default=ROOT / "data/pending.json")
    pd.add_argument("--split-dir", type=Path, default=None, help="릴리스마다 한 파일씩 더 쓴다")
    pd.add_argument("--glossary", type=Path, default=None, help="판정기에 전달할 임시 용어표 (파일이 없으면 저장소의 용어표)")

    mg = sub.add_parser("merge", help="판정 결과를 summaries.json 에 병합한다")
    mg.add_argument("--pending", type=Path, default=ROOT / "data/pending.json")
    mg.add_argument("--judged-dir", type=Path, default=ROOT / "data/judged", help="릴리스별 판정 파일이 있는 디렉터리")
    mg.add_argument("--summaries", type=Path, default=ROOT / "data/summaries.json")

    ap_ = sub.add_parser("area-pending", help="영역이 없는 릴리스의 영역 판정 입력을 쓴다")
    ap_.add_argument("--summaries", type=Path, default=ROOT / "data/summaries.json")
    ap_.add_argument("--out-dir", type=Path, default=ROOT / "data/area-pending")
    ap_.add_argument("--limit", type=int, default=None, help="한 실행에 물을 릴리스 상한 (최신부터)")

    at = sub.add_parser("attach-area", help="영역 판정 출력을 summaries.json 에 붙인다")
    at.add_argument("--pending-dir", type=Path, default=ROOT / "data/area-pending")
    at.add_argument("--areas-dir", type=Path, default=ROOT / "data/areas")
    at.add_argument("--summaries", type=Path, default=ROOT / "data/summaries.json")

    sc = sub.add_parser("scope", help="터미널 밖에서만 겪는 변경을 화면에서 숨긴다")
    sc.add_argument("--summaries", type=Path, default=ROOT / "data/summaries.json")

    tm = sub.add_parser("terms", help="요약의 용어를 용어표의 표기로 맞춘다")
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
        # 영역이 없는 릴리스 수도 함께 낸다 — 판정할 것이 없어도 영역을 채울 것이 있으면 판정기를
        # 설치해야 해서, 이 단계 하나가 "할 일이 있나" 를 다 답한다.
        untagged = 0
        if args.summaries.exists():
            untagged = sum(map(_untagged, json.loads(args.summaries.read_text(encoding="utf-8"))["releases"]))
        print(f"✓ 판정 대기 릴리스 {n} · 영역 없는 릴리스 {untagged}")
        # 둘 다 없으면 뒤 단계를 통째로 건너뛰어야 한다 — 빈 판정을 LLM 에 묻는 것은
        # 사용량만 쓰고 아무것도 바꾸지 않는다.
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
        # 거부가 있어도 통과분은 이미 들어갔으므로 여기서 죽지 않는다 — 커밋까지 마친 뒤
        # 호출한 쪽이 빨간 run 으로 끝내 저자에게 알린다.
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
        print(f"✓ {args.summaries.name} — 영역을 붙인 릴리스 {len(tagged)}: {', '.join(tagged) or '없음'}")
        for m in missing:
            print(f"  영역 미부착: {m}", file=sys.stderr)
        # 못 붙인 것은 다음 실행에서 다시 대상이 되므로 여기서 죽지 않는다 — 수는 호출한 쪽이 알린다.
        gh = os.environ.get("GITHUB_OUTPUT")
        if gh:
            with open(gh, "a", encoding="utf-8") as f:
                f.write(f"missing={len(missing)}\n")
                f.write(f"tagged={', '.join(tagged)}\n")
        return 0

    if args.cmd == "terms":
        changed, too_long = normalize_terms(args.summaries)
        print(f"✓ {args.summaries.name} — 용어를 맞춘 항목 {changed}")
        for m in too_long:
            print(f"  80자를 넘어 그대로 둠: {m}", file=sys.stderr)
        table, skipped = terms.load()
        waiting = [terms.name_of(r) for r in table["terms"] if r.get("undecided")]
        if waiting:
            print(f"::warning::미정인 채 merge 되어 적용하지 않은 용어 {len(waiting)}개: {', '.join(waiting)}")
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
