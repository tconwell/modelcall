"""Text folding and similarity used for candidate ranking, few-shot selection and blocking.

Character trigrams over accent-stripped, case-folded text, plus whole-token
overlap. Pure Python, so the core needs no pg_trgm.
"""

import re
import unicodedata

_PUNCT = re.compile(r"[^\w\s]|_", re.UNICODE)


def fold(text: str) -> str:
    """Accent-stripped, case-folded, punctuation-free text for similarity."""
    decomposed = unicodedata.normalize("NFKD", text)
    stripped = "".join(ch for ch in decomposed if not unicodedata.combining(ch))
    return " ".join(_PUNCT.sub(" ", stripped.replace(".", "").replace("'", "").replace("’", "")).casefold().split())


def trigrams(text: str) -> set[str]:
    padded = f"  {text} "
    return {padded[i:i + 3] for i in range(len(padded) - 2)}


def similarity(a: str, b: str) -> float:
    """Similarity of two already-folded strings, about 0 to 1.3."""
    if not a or not b:
        return 0.0
    if a == b:
        return 1.0
    ta, tb = trigrams(a), trigrams(b)
    score = len(ta & tb) / len(ta | tb)
    tokens_a, tokens_b = set(a.split()), set(b.split())
    if tokens_a & tokens_b:
        score += 0.2 * len(tokens_a & tokens_b) / len(tokens_a | tokens_b)
    if a in b or b in a:
        score += 0.1
    return score


def most_similar(target: str, candidates: list[str], limit: int) -> list[int]:
    """Indexes of the `limit` candidates most similar to `target` (long texts are compared on their first 2,000 characters)."""
    folded = fold(target[:2000])
    scored = sorted(((similarity(folded, fold(c[:2000])), -i) for i, c in enumerate(candidates)), reverse=True)
    return [-i for _, i in scored[:limit]]
