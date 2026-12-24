"""Leave out the sounds of thinking: "um", "uh", "э-э", "мм".

The recorder does the same to what it hears (`Hesitation` in
record_realtime.swift), so keep the two alike. Here it catches what the
translation lets through or adds.

Kept: words that mean something ("mm-hmm", "uh-huh", "ага", "а"), units ("10 mm"),
abbreviations ("UM"), and a sound in quotes, which is being talked about.
"""
import re

SOUND = re.compile(
    r"(?:u+h+m*|u+m+|e+rm+|e+r|e+h|h+m+|m{2,}"
    r"|э+(?:-э+)*(?:-?[мх]*м)?|[мхг]м+|м{2,}|м+(?:-м+)+|а{3,}|а+(?:-а+)+|ы{2,})", re.I)
UNIT = re.compile(r"mm|мм", re.I)
# "ten mm", "в мм": the unit, not the sound.
COUNTED = re.compile(
    r".*\d|в|in|per|сколько|несколько|few|"
    r"(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thir|fif|twen|for|hundred|"
    r"од[ин]|дв[аеу]|тр[ие]|четыр|пят|шест|сем|вос[еь]м|девя|деся|сорок|сто$|полтор).*", re.I)
LETTER = re.compile(r"букв\w*|letter", re.I)
OPEN, CLOSE = "—–-…", ",.!?…;:—–-"


def without_hesitation(text: str) -> str:
    out: list[list[str]] = []            # [space before, word]
    space, capital = "", False           # left behind by a sound that was dropped
    for m in re.finditer(r"(\s*)(\S+)", text):
        gap, token = m.groups()
        body = token.lstrip(OPEN).rstrip(CLOSE)
        tail = token.lstrip(OPEN)[len(body):]
        before = out[-1][1] if out else ""
        bare = before.strip(",.!?…;:—–-\"'«»()")
        sound = bool(body) and (SOUND.fullmatch(body) is not None
                                or (body.lower() == "ah" and tail[:1] in (",", "…")))
        if sound and len(body) > 1 and body.isupper():
            sound = False
        if sound and UNIT.fullmatch(body) and COUNTED.fullmatch(bare):
            sound = False
        if sound and LETTER.fullmatch(bare):
            sound = False
        if sound:
            if "\n" in gap and "\n" not in space:
                space = gap
            starts = not before or before[-1] in ".!?…"
            capital = capital or (starts and body[0].isupper())
            # Its full stop ends the words before it.
            end = tail.strip("…—–-,;:")
            if end and end != "..." and before and before[-1] not in ".!?…":
                out[-1][1] = before.rstrip(",;:—–-") + end[0]
            continue
        if space:
            gap, space = space, ""
        if capital:
            token, capital = token[:1].upper() + token[1:], False
        out.append([gap if out else "", token])
    return "".join(a + b for a, b in out)
