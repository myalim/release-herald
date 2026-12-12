"""공식 용어를 원문 표기로 맞춘다 — 요약(`ko`)이 한글로 옮겨 적은 기능 이름을 영어로 되돌린다.

용어표는 data/terms.json 이고 조회(hooks/show.sh)도 같은 표로 한글 검색어를 영어 표기와 잇는다.

  term  요약에 쓸 표기
  en    원문에서 그 용어를 알아보는 정규식. 원문에 없으면 바꾸지 않는다 — `압축` 은 compaction 이기도 하고
        gzip 이기도 해서 한글만 보고는 가를 수 없다
  ko    바꿀 한글 표기. 첫 표기는 term 과 받침이 같은 것을 둔다(조사를 고르는 기준이다). 조건이 있으면 객체로 적는다
          not_before  이 말이 뒤에 오면 바꾸지 않는다 — `압축된 대화` 처럼 동작을 풀어 쓴 말은 기능 이름이 아니다
          not_en      원문에 이 말도 있으면 바꾸지 않는다 — 한 항목이 gzip 과 compaction 을 함께 말하면 `압축` 이
                      어느 쪽인지 모른다
          search      false 면 검색어로는 잇지 않는다 — `플러그인` 으로 찾을 때 mod 항목이 모두 섞인다
  find  검색어로만 잇는 말 — 요약을 바꾸는 데는 쓰지 않는다

표는 위에서부터 적용한다 — mod 의 `플러그인` 은 plugin 을 먼저 바꾼 뒤 남은 것(원문에 plugin 이 없는 것)만 받는다.
"""

import functools
import json
import re
from pathlib import Path

TERMS_FILE = Path(__file__).resolve().parent.parent / "data/terms.json"

# 받침이 있을 때와 없을 때의 조사. 음차는 받침이 같아 그대로 맞고(훅을 → hook 을), 달라지는 표기만 바꾼다.
JOSA = (("이", "가"), ("을", "를"), ("은", "는"), ("과", "와"), ("으로", "로"))
# 원문에 mode 도 있으면 `모드` 가 둘 중 무엇인지 앞말로 가른다 — mode 는 이름(plan · 읽기 전용 …) 뒤에 온다.
# 이름이 올 수 없는 자리(문장 처음 · 조사 뒤)만 mod 로 본다. 틀리게 바꾸는 것보다 남겨 두는 편이 낫다.
NOT_AFTER_NAME = re.compile(r"(?:^|[—,:(] ?|(?:에서|[이가을를은는의]) )$")
# 원문이 mode 라는 말 없이 `headless` 로만 적기도 한다.
MODE_NAME = re.compile(r"(?:헤드리스|화면|플랜|계획|권한|자동|수동|편집|전용|안전|headless|fullscreen|plan|auto|vim)`? ?$", re.I)


def _has_batchim(word: str) -> bool:
    return (ord(word[-1]) - ord("가")) % 28 > 0


def _pattern(text: str, stop: str, before: str = "") -> re.Pattern:
    """`text` 와 뒤에 붙은 조사. `stop` 이 이어지거나 앞 글자가 `before` 에 들면 맞지 않는다.

    앞에 한글이 붙은 것은 다른 낱말이다(웹훅). 백틱 안은 사용자가 그대로 치는 문자열이라 통째로 먼저
    걸러 낸다(그때 조사 묶음은 None 이다)."""
    return re.compile(rf"`[^`]*`|(?<![가-힣A-Za-z{before}]){text}(?!{stop})([가-힣]*)")


@functools.lru_cache(maxsize=None)
def _terms() -> list:
    """[(term, 원문 정규식, [(한글 정규식, {조사: 바꿀 조사}, 원문에 있으면 안 되는 말)])]"""
    rows = []
    for r in json.loads(TERMS_FILE.read_text(encoding="utf-8"))["terms"]:
        names = [k if isinstance(k, dict) else {"text": k} for k in r["ko"]]
        batchim = _has_batchim(names[0]["text"])
        # 복수형은 단수로 맞춘다. 뒤에 영어가 이어지면 화면 문구를 그대로 인용한 것이고("N hooks ran"),
        # `/skills` · `hooks.json` 은 사용자가 그대로 치는 이름이다.
        forms = [(_pattern(f"{r['term']}s", r"[ .]?[A-Za-z]|[/_-]", r"/._\-"), {}, None)]
        for k in names:
            josa = {}
            if _has_batchim(k["text"]) != batchim:
                josa = {b: a for a, b in JOSA} if batchim else dict(JOSA)
            stop = "|".join(["[A-Za-z]", *map(re.escape, k.get("not_before", []))])
            not_en = re.compile(k["not_en"], re.I) if "not_en" in k else None
            forms.append((_pattern(re.escape(k["text"]), stop), josa, not_en))
        rows.append((r["term"], re.compile(rf"(?<![A-Za-z])(?:{r['en']})(?![A-Za-z])", re.I), forms))
    return rows


def mentions(en: str) -> bool:
    """원문에 용어표의 용어가 하나라도 있나."""
    return any(pattern.search(en) for _, pattern, _ in _terms())


def _is_mode(before: str, ko: str, has_mode: bool) -> bool:
    """`모드` 가 mod 가 아니라 mode 인가. `before` 는 그 앞 글."""
    if not has_mode:
        return MODE_NAME.search(before) is not None
    # 요약이 mod 를 이미 원문대로 적었으면 남은 `모드` 는 mode 다.
    return re.search(r"(?<![A-Za-z])mods?(?![A-Za-z])", ko) is not None or not NOT_AFTER_NAME.search(before)


def normalize(ko: str, en: str) -> str:
    """`ko` 의 한글 표기를 원문에 있는 용어로 바꾼다."""
    has_mode = re.search(r"\bmodes?\b", en, re.I) is not None
    for term, pattern, forms in _terms():
        if not pattern.search(en):
            continue
        for ko_pattern, josa, not_en in forms:
            if not_en and not_en.search(en):
                continue

            def swap(m: re.Match) -> str:
                if m.group(1) is None:
                    return m.group(0)
                if m.group(0).startswith("모드") and _is_mode(m.string[:m.start()], m.string, has_mode):
                    return m.group(0)
                tail = josa.get(m.group(1), m.group(1))
                return f"{term} {tail}" if tail else term

            ko = ko_pattern.sub(swap, ko)
    return ko
