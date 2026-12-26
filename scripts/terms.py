"""요약(`ko`)의 용어를 용어표의 표기로 바꾼다. 공식 용어는 영어 원문으로, 일반 용어는 정한 한글로 통일한다.
요약에 그대로 옮긴 영어의 백틱과 따옴표도 원문(`en`)과 같게 바꾼다(`follow_marks`).

용어표는 data/terms.json 이고 조회(hooks/show.sh)도 같은 표를 사용하여 바꾸기 전의 표기로 검색할 수 있게 한다.

  term  요약에 쓸 표기
  name  판정기에게 알려 줄 원문 이름. 없으면 term 이 곧 원문 이름이다(공식 용어)
  verb  true 면 뒤에 붙은 `하다` 를 `되다` 로 바꾼다. `크래시할 때` 는 `비정상 종료될 때` 가 된다
  en    원문에서 그 용어를 찾는 정규식. 원문에 없으면 바꾸지 않는다. `압축` 은 compaction 일 수도 있고
        gzip 일 수도 있어 한글만으로는 구분할 수 없다
  ko    바꿀 표기. term 이 영어이고 batchim 이 없으면 첫 한글 표기는 term 과 받침이 같아야 한다(조사를 선택하는 기준이다). 조건이 있으면 객체로 적는다
          to          term 대신 쓸 표기. `크래시가 나던` 은 `비정상 종료되던` 이 된다
          not_after   이 문자열이 앞에 오면 바꾸지 않는다. `git push` 는 명령 이름이다
          not_before  이 문자열이 뒤에 오면 바꾸지 않는다. `압축된 대화` 처럼 동작을 풀어 쓴 표현은 기능 이름이 아니다
          not_en      원문에 이 정규식과 일치하는 말이 있으면 바꾸지 않는다. 한 항목에 gzip 과 compaction 이 모두 있으면
                      `압축` 의 뜻을 구분할 수 없다
          search      false 면 검색에는 사용하지 않는다. 사용하면 `플러그인` 의 검색 결과에 mod 항목이 모두 포함된다
  batchim  영어 term 의 받침. 없으면 첫 한글 표기로 판단한다. true · false · "ㄹ"(`으로` 대신 `로` 를 쓴다) 가운데 하나이고,
        null 은 아직 정하지 않았다는 뜻이므로 받침에 따라 달라지는 조사 앞에서는 표기를 바꾸지 않는다
  find  검색에만 사용하는 표기. 요약은 바꾸지 않는다
  undecided  true 면 오너가 표기를 확정하지 않은 용어다. 치환 · 판정기의 기준 · 조회에 사용하지 않는다. 확인 PR 이 추가하는 행에는
        항상 이 표시가 있고 오너만 제거한다

`ko` 에는 term 과 같은 표기를 포함할 수 있다. 확인 PR(scripts/new_terms.py)은 제출된 표기를 모두 기재하여 term 만 수정해도 이전 표기가 보존되게 한다.
표의 `ignored` 는 등록하지 않기로 한 용어의 원문 이름이며 치환과 조회에는 사용하지 않는다.

확정한 행에 없는 표기가 기록(data/term-log.json)에 있으면 함께 바꾼다(`with_log`). 미정인 동안에도 새 표기가 계속 나오기 때문이다.
바꾸지 않을 표기는 `ko` 에 `{ "text": "분기", "to": "분기" }` 처럼 자신으로 바꾸도록 기재한다.

표는 위에서부터 적용한다. mod 의 `플러그인` 에는 plugin 을 먼저 바꾸고 남은 것(원문에 plugin 이 없는 것)만 해당한다.
"""

import functools
import json
import re
from pathlib import Path

TERMS_FILE = Path(__file__).resolve().parent.parent / "data/terms.json"
LOG_FILE = TERMS_FILE.with_name("term-log.json")

# 받침이 있을 때와 없을 때의 조사. 음차 표기는 대부분 받침이 같으므로(훅을 → hook 을) 받침이 달라지는 표기에만 적용한다.
JOSA = (
    ("이", "가"), ("을", "를"), ("은", "는"), ("이나", "나"), ("이라는", "라는"), ("이라고", "라고"), ("이라면", "라면"), ("이며", "며"), ("이면", "면"),
    *((f"과{t}", f"와{t}") for t in ("", "의", "는", "도")),
    *((f"으로{t}", f"로{t}") for t in ("", "는", "도", "만", "의", "부터")),
)
# 원문에 mode 도 있으면 `모드` 가 mod 와 mode 가운데 무엇인지 앞의 문자열로 구분한다. mode 는 이름(plan · 읽기 전용 …) 뒤에
# 오므로 이름이 올 수 없는 위치(문장 처음 · 조사 뒤)만 mod 로 판단한다. 잘못 바꾸는 것보다 유지하는 편이 낫다.
NOT_AFTER_NAME = re.compile(r"(?:^|[—,:(] ?|(?:에서|[이가을를은는의]) )$")
# 원문에 mode 라는 말이 없을 때(예: `headless` 만 있는 원문) 앞의 이름으로 mode 를 구분하는 데 사용한다.
MODE_NAME = re.compile(r"(?:헤드리스|화면|플랜|계획|권한|자동|수동|편집|전용|안전|headless|fullscreen|plan|auto|vim)`? ?$", re.I)


# 백틱이나 따옴표로 표시한 말.
MARKED = re.compile(r"`[^`]+`|\"[^\"`]+\"")


def _has_batchim(word: str) -> bool:
    return (ord(word[-1]) - ord("가")) % 28 > 0


# 띄어 쓴 어절 전체가 조사인 것. 다음 낱말의 첫 글자와 구분하기 위해 어절 끝까지 비교한다.
JOSA_WORD = r"(?:이|가|을|를|은|는|의|도|이?나|이?며|이?라[는고면]|(?:에|에서|에게|까지|부터|보다|처럼|만|과|와|으?로)(?:는|도|만|의|부터)?)(?![가-힣])"
# 영어 표기는 조사와 띄어 쓰지만(`push 를`) 한글로 바꾸면 붙여 써야 하므로 띄어 쓴 조사와 `하다`·`되다` 의 활용형까지
# 함께 찾는다. `push 한 번` 의 `한` 은 수 관형사이므로 제외한다.
SPACED_JOSA = (
    rf"(?: (?={JOSA_WORD}|(?:[하되](?:던|는|지|고|면|며|거나|도록|기|려|려는|려고|려던|여|어)|[할함된될됨해돼]|했던?|됐던?"
    r"|한(?! (?:번|개|대|명|줄|곳|건|쪽|가지|차례)))(?![가-힣])))?"
)

HADA = str.maketrans("하한할함합해했", "되된될됨됩돼됐")

# 요약은 원문의 머리말을 `VS Code 에서` · `VSCode:` 로 풀어 적거나 누락하기도 한다. `VS Code 1.103` 은 버전의
# 이름이므로 유지한다.
VSCODE = "[VSCode] "
VSCODE_LEAD = re.compile(rf"^(?:\[VS ?Code\] ?|VS ?Code(?:: ?| ?(?:에서|의) | (?!{JOSA_WORD}|용(?![가-힣])|\d)))")


def is_korean(word: str) -> bool:
    return "가" <= word[-1] <= "힣"


def _pattern(text: str, stop: str, before: str = "", josa: str = "", keep: tuple = ()) -> re.Pattern:
    """`text` 와 뒤에 붙은 조사. 뒤에 `stop`, 앞에 `before`(전방 부정 정규식)가 있으면 맞지 않는다.

    앞에 한글이 붙은 것은 다른 낱말이다(웹훅). 영어 표기는 명령·경로의 일부일 수 있으므로 기호가 이어지면 제외한다.
    백틱 안은 사용자가 그대로 입력하는 문자열이므로 전체를 먼저 제외한다(이때 조사 그룹은 None 이다).
    `keep` 의 말도 같은 방식으로 제외한다. 제외하지 않으면 `한도` 를 `일일 한도` 로 바꿀 때마다 `일일` 이 추가된다."""
    if not is_korean(text):
        before, stop = before + r"(?<![/._\-])", stop + r"|[/_-]|\.[A-Za-z]"
    skip = "|".join(["`[^`]*`", *map(re.escape, keep)])
    return re.compile(rf"{skip}|(?<![가-힣A-Za-z]){before}{re.escape(text)}(?!{stop}){josa}([가-힣]*)")


def name_of(row: dict) -> str:
    """용어표의 행이 가리키는 원문 이름."""
    return row.get("name", row["term"])


def decided_rows(table: dict) -> list:
    """오너가 표기를 확정한 행."""
    return [r for r in table["terms"] if not r.get("undecided")]


def spellings_of(row: dict) -> list:
    """`ko` 의 표기. 조건을 제외하고 문자열만 반환한다."""
    return [k["text"] if isinstance(k, dict) else k for k in row["ko"]]


def source_pattern(en: str) -> re.Pattern:
    """원문에서 용어를 찾는 정규식. 다른 낱말에 포함된 문자열은 제외한다."""
    return re.compile(rf"(?<![A-Za-z])(?:{en})(?![A-Za-z])", re.I)


def _ending(row: dict, to: str):
    """조사를 결정하는 `to` 의 받침 — True · False · "ㄹ". 영어 표기의 받침을 아직 정하지 않았으면 None 이다."""
    if is_korean(to):
        return "ㄹ" if (ord(to[-1]) - ord("가")) % 28 == 8 else _has_batchim(to)
    if "batchim" in row:
        return row["batchim"]
    # 첫 한글 표기로 판단한다.
    return next((_has_batchim(n) for n in spellings_of(row) if is_korean(n)), False)


def unstable(table: dict) -> list:
    """치환 결과에 치환을 다시 적용하면 값이 달라지는 용어. 이런 용어가 있으면 요약이 실행할 때마다 바뀐다."""
    compiled = compile_terms(table)
    again = ((r["term"], normalize(r["term"], name_of(r), compiled)) for r in decided_rows(table))
    return [f"{term}: 다시 치환하면 {got!r} 로 바뀜" for term, got in again if got != term]


def row_for(rows: list, name: str):
    """기록의 용어 이름에 해당하는 확정한 행. 없으면 None 이다."""
    return next((r for r in rows if not r.get("undecided") and (name == name_of(r) or re.fullmatch(r["en"], name, re.I))), None)


def unlisted(row: dict, spellings: list) -> list:
    """`spellings` 가운데 행에 없는 표기."""
    return [s for s in spellings if s != row["term"] and s not in spellings_of(row)]


def with_log(table: dict, log: dict) -> tuple:
    """(확정한 행에 기록의 표기를 더한 용어표, [더하지 못한 표기와 이유]).

    행을 추가한 뒤에 나온 표기는 `ko` 에 없다. 오너가 수정할 수 있는 행을 봇이 변경하지 않도록 치환할 때만 더한다.
    행의 표기에 포함되는 짧은 표기는 더하지 않는다. `사용량 한도` 의 `한도` 를 바꾸면 `컨텍스트 한도` 까지 바뀌고, 오너가 PR 에서
    확인하지 않은 표기라 잘못 바뀐 것을 알 수 없다."""
    rows, skipped = list(table["terms"]), []
    known = set(unstable(table))
    for name, spellings in log.items():
        found = row_for(rows, name)
        if found is None:
            continue
        at = rows.index(found)
        for s in unlisted(rows[at], spellings):
            ko = rows[at]["ko"]
            longer = next((k for k in [rows[at]["term"], *spellings_of(rows[at])] if s.lower() in k.lower()), None)
            if longer and s.lower() != longer.lower():
                skipped.append(f"{name}→{s}: {longer!r} 에 포함되는 표기")
                continue
            # 긴 표기를 먼저 바꿔야 하므로 이 표기에 포함되는 표기의 앞에 둔다.
            where = next((n for n, k in enumerate(spellings_of(rows[at])) if k in s), len(ko))
            row = dict(rows[at], ko=[*ko[:where], s, *ko[where:]])
            errs = set(unstable(dict(table, terms=[*rows[:at], row, *rows[at + 1:]]))) - known
            if errs:
                skipped.append(f"{name}→{s}: {min(errs)}")
            else:
                rows[at] = row
    return dict(table, terms=rows), skipped


@functools.lru_cache(maxsize=None)
def load() -> tuple:
    """저장소의 용어표에 기록의 표기를 더한 `with_log` 의 결과."""
    table = json.loads(TERMS_FILE.read_text(encoding="utf-8"))
    return with_log(table, json.loads(LOG_FILE.read_text(encoding="utf-8")) if LOG_FILE.exists() else {})


@functools.lru_cache(maxsize=None)
def _default() -> list:
    return compile_terms(load()[0])


def compile_terms(table: dict) -> list:
    """[(term, 원문 이름, 원문 정규식, [(한글 정규식, 바꿀 말, {조사: 바꿀 조사}, {활용 첫 글자: 바꿀 글자}, 원문에 있으면 안 되는 말)])]

    치환과 판정기의 기준이 모두 이 결과를 사용하므로 미정 용어는 여기서 제외한다."""
    rows = []
    for r in decided_rows(table):
        names = [k if isinstance(k, dict) else {"text": k} for k in r["ko"]]
        korean = is_korean(r["term"])
        # 복수형은 단수로 바꾼다. 뒤에 영어가 이어지면 화면 문구를 인용한 것이고("N hooks ran") `/skills` · `hooks.json` 은
        # 사용자가 그대로 입력하는 이름이므로 제외한다.
        forms = [] if korean else [(_pattern(f"{r['term']}s", "[ .]?[A-Za-z]"), r["term"], {}, {}, None)]
        # 받침을 직접 지정한 영어 term 은 바꾸기 전의 표기가 영어여도 조사를 바꾼다.
        given = not korean and "batchim" in r
        # 자신으로 바꾸도록 적은 표기는 바꾸지 않는다. 그 표기에 포함된 짧은 표기(`이용 한도` 의 `한도`)도 제외해야 한다.
        fixed = [k["text"] for k in names if k.get("to") == k["text"]]
        for k in names:
            if k["text"] == r["term"] and "to" not in k:
                continue
            to = k.get("to", r["term"])
            ending = _ending(r, to)
            josa = {}
            if ending is None:
                josa = dict.fromkeys(j for pair in JOSA for j in pair)
            elif korean or given or (is_korean(k["text"]) and _has_batchim(k["text"]) != bool(ending)):
                josa = {b: a for a, b in JOSA} if ending else dict(JOSA)
                # ㄹ 받침 뒤에는 `으로` 가 아니라 `로` 를 쓴다(`충돌로`).
                if ending == "ㄹ":
                    josa = {k: v for k, v in josa.items() if not k.startswith("로")} | {a: b for a, b in JOSA if a.startswith("으로")}
            stop = "|".join(["[A-Za-z]", *map(re.escape, k.get("not_before", []))])
            not_en = re.compile(k["not_en"], re.I) if "not_en" in k else None
            spaced = SPACED_JOSA if (korean or given) and not is_korean(k["text"]) else ""
            before = "".join(f"(?<!{re.escape(t)})" for t in k.get("not_after", []))
            forms.append((_pattern(k["text"], stop, before, spaced, tuple(w for w in (to, *fixed) if k["text"] in w and k["text"] != w)), to, josa, HADA if r.get("verb") else {}, not_en))
        rows.append((r["term"], name_of(r), source_pattern(r["en"]), forms))
    return rows


def mentions(en: str) -> bool:
    """원문에 용어표의 용어가 하나라도 있는지 확인한다."""
    return bool(glossary([en]))


def glossary(ens: list, compiled: list = None) -> dict:
    """원문들에 나온 용어의 {원문 이름: 요약에 쓸 표기}. 판정기가 처음부터 같은 표기를 사용하도록 전달한다.

    `compiled`(`compile_terms` 의 결과)를 지정하면 저장소의 용어표 대신 사용한다."""
    return {name: term for term, name, pattern, _ in compiled or _default() if any(pattern.search(en) for en in ens)}


def _is_mode(before: str, ko: str, has_mode: bool) -> bool:
    """`모드` 가 mod 가 아니라 mode 를 뜻하는지 확인한다. `before` 는 그 앞의 문자열이다."""
    if not has_mode:
        return MODE_NAME.search(before) is not None
    # 요약에 mod 가 이미 원문 표기로 있으면 남은 `모드` 는 mode 를 뜻한다.
    return re.search(r"(?<![A-Za-z])mods?(?![A-Za-z])", ko) is not None or not NOT_AFTER_NAME.search(before)


def _bare(text: str) -> str:
    """표시 없이 적힌 `text` 를 찾는 정규식. 다른 낱말 · 경로 · 옵션에 포함된 문자열은 제외한다.

    NUL 문자는 표시한 문자열이 있던 위치다(`follow_marks`). 그 옆의 기호는 구분 기호다(`?`/`#` 의 `/`)."""
    return rf"(?<![A-Za-z0-9_./\-\0]){re.escape(text)}(?![A-Za-z0-9_/\-\0]|\.[A-Za-z])"


def follow_marks(ko: str, en: str) -> str:
    """`ko` 에 그대로 옮긴 영어의 백틱 · 따옴표를 원문과 같게 바꾼다. 원문에 없는 문자열은 유지한다."""
    marked = MARKED.findall(en)
    # 같은 문자열을 두 가지로 표시했으면 원문에 먼저 나온 표시를 쓴다.
    mark = {m[1:-1]: m for m in reversed(marked)}
    rest = MARKED.sub("\0", en)

    def fix(m: re.Match) -> str:
        text = m[0][1:-1]
        if m[0] in marked:
            return m[0]
        if text in mark:
            return mark[text]
        return text if re.search(_bare(text), rest) else m[0]

    ko = MARKED.sub(fix, ko)
    # 원문에 같은 문자열이 표시 없이도 있으면 요약이 어느 쪽을 옮긴 것인지 알 수 없으므로 유지한다. 요약은 용어를 단수로
    # 적으므로 원문의 복수형(hooks)도 `hook` 과 같은 것으로 처리한다.
    todo = [t for t in mark if len(t) > 1 and re.search("[A-Za-z]", t) and not re.search(f"{_bare(t)}|(?i:{_bare(t + 's')})", rest)]
    if not todo:
        return ko
    # 앞뒤에 영어가 이어지면 더 긴 이름의 일부다(`claude` 와 claude agents).
    words = "|".join(_bare(t) for t in sorted(todo, key=len, reverse=True))
    plain = re.compile(rf"{MARKED.pattern}|'({words})'|(?<![A-Za-z0-9] )({words})(?! [A-Za-z0-9])")
    return plain.sub(lambda m: mark.get(m[1] or m[2], m[0]), ko)


def normalize(ko: str, en: str, compiled: list = None) -> str:
    """`ko` 의 용어를 용어표의 표기로, 백틱 · 따옴표를 원문의 표시로 바꾼다."""
    # 용어를 바꾸면 원문과 같은 문자열이 새로 생기고(`거부` → deny) 표시를 제거하면 바꿀 용어가 나타나므로 앞뒤에서 모두 적용한다.
    return follow_marks(normalize_terms(follow_marks(ko, en), en, compiled), en)


def normalize_terms(ko: str, en: str, compiled: list = None) -> str:
    """`ko` 의 용어를 용어표의 표기로 바꾼다. 원문에 그 용어가 있을 때만 바꾼다."""
    # 원문의 화면 문구를 인용한 따옴표는 임시 문자로 바꾸었다가 복원한다. 그 안의 용어는 바꾸지 않는다.
    quoted = [q for q in MARKED.findall(ko) if q[0] == '"' and q[1:-1] in en]
    for n, q in enumerate(quoted):
        ko = ko.replace(q, chr(0xE000 + n), 1)
    if en.startswith(VSCODE) and not ko.startswith(VSCODE):
        ko = VSCODE + VSCODE_LEAD.sub("", ko)
    has_mode = re.search(r"\bmodes?\b", en, re.I) is not None
    for term, _, pattern, forms in compiled or _default():
        if not pattern.search(en):
            continue
        for ko_pattern, to, josa, verb, not_en in forms:
            # 요약에 용어가 이미 있으면 남은 다의어는 다른 뜻으로 본다. 예: `키 충돌로 비정상 종료`.
            if not_en and (not_en.search(en) or term in ko):
                continue

            def swap(m: re.Match) -> str:
                if m.group(1) is None:
                    return m.group(0)
                if m.group(0).startswith("모드") and _is_mode(m.string[:m.start()], m.string, has_mode):
                    return m.group(0)
                if josa.get(m.group(1), "") is None:
                    return m.group(0)
                tail = josa.get(m.group(1), m.group(1)[:1].translate(verb) + m.group(1)[1:])
                return f"{to} {tail}" if tail and not is_korean(to) else to + tail

            ko = ko_pattern.sub(swap, ko)
    for n, q in enumerate(quoted):
        ko = ko.replace(chr(0xE000 + n), q)
    return ko
