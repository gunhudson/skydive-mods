"""Word-preserving natural-prosody chunker and active-session delta tracker."""

from __future__ import annotations

from dataclasses import dataclass

_ABBREVIATIONS = {
    "mr.", "mrs.", "ms.", "dr.", "prof.", "sr.", "jr.", "st.",
    "vs.", "etc.", "e.g.", "i.e.", "u.s.", "u.k.", "no.", "fig.",
}

# Words that should start the NEXT phrase rather than dangle at the end of a chunk.
_CLAUSE_STARTERS = {
    "and", "but", "so", "because", "which", "while", "when",
    "then", "that", "if", "since", "although", "though", "or",
}

# Weak trailing words we avoid ending a chunk on when splitting mid-clause.
_AVOID_TRAILING = _CLAUSE_STARTERS | {
    "the", "a", "an", "to", "for", "of", "in", "on", "at", "by", "with",
    "from", "into", "about", "your", "my", "our", "their", "this", "these",
    "no", "not", "is", "are", "was", "were", "be", "been", "has", "have",
    "had", "can", "could", "will", "would", "should", "may", "might", "found",
}


@dataclass(frozen=True)
class SpeechChunk:
    text: str
    seam_before: str  # "start", "continuation", "clause", "sentence"


def _is_sentence_end(token: str) -> bool:
    stripped = token.rstrip("\"'”’)]}")
    if not stripped or stripped[-1] not in ".!?":
        return False
    lower = stripped.lower()
    if lower in _ABBREVIATIONS:
        return False
    if stripped[-1] == "." and len(stripped) <= 2 and stripped[0].isalpha():
        return False
    return True


def _is_clause_break(token: str) -> bool:
    stripped = token.rstrip("\"'”’)]}")
    return bool(stripped) and stripped[-1] in ",;:"


def _norm_word(token: str) -> str:
    return token.strip("\"'”’()[]{}.,;:!?").lower()


def _seam_after_token(token: str) -> str:
    if _is_sentence_end(token):
        return "sentence"
    if _is_clause_break(token):
        return "clause"
    return "continuation"


def seam_gap_ms(seam_kind: str, speed: float) -> int:
    """Natural perceived seam silence in ms, scaled cleanly for playback speed."""
    spd = max(0.75, min(2.0, float(speed)))
    if seam_kind == "start":
        return 0
    if seam_kind == "sentence":
        return max(120, min(320, int(round(360.0 / spd))))
    if seam_kind == "clause":
        return max(45, min(110, int(round(115.0 / spd))))
    # Mid-sentence continuation: tight so speech flows seamlessly without sounding broken.
    return 18


def split_speech_chunks_with_seams(
    text: str,
    *,
    first_chunk_max_words: int = 8,
    first_chunk_min_words: int = 3,
    second_chunk_max_words: int = 14,
    next_chunk_max_words: int = 20,
) -> list[SpeechChunk]:
    """Break text into natural phrase chunks with progressive sizing and exact word preservation.

    Guarantees: `" ".join(c.text for c in chunks).split() == text.split()`.
    """
    words = text.split()
    if not words:
        return []

    if len(words) <= first_chunk_max_words + 2:
        return [SpeechChunk(text=" ".join(words), seam_before="start")]

    chunks: list[SpeechChunk] = []
    idx = 0
    total = len(words)

    # 1) Opening chunk: fastest clean onset without dangling connectors.
    first_limit = min(total, first_chunk_max_words)
    split_at: int | None = None

    # Prefer a complete short sentence within the opening window.
    for pos in range(1, first_limit):
        if _is_sentence_end(words[pos]):
            split_at = pos + 1
            break

    # Else prefer a natural clause break (, ; :) after at least `first_chunk_min_words`.
    if split_at is None:
        for pos in range(max(1, first_chunk_min_words - 1), first_limit):
            if _is_clause_break(words[pos]):
                split_at = pos + 1
                break

    # Else prefer splitting right BEFORE a natural clause starter ("and", "but", "so", "which"...).
    if split_at is None:
        for pos in range(max(3, first_chunk_min_words), min(total, first_limit + 2)):
            if _norm_word(words[pos]) in _CLAUSE_STARTERS and pos <= first_limit:
                split_at = pos
                break

    # Fallback: split at first_limit, backing up past dangling articles/prepositions/conjunctions.
    if split_at is None:
        split_at = first_limit
        while split_at > first_chunk_min_words and _norm_word(words[split_at - 1]) in _AVOID_TRAILING:
            split_at -= 1

    if 0 < total - split_at <= 2:
        split_at = total

    chunks.append(SpeechChunk(text=" ".join(words[:split_at]), seam_before="start"))
    idx = split_at

    # 2) Progressive ramp for subsequent chunks: chunk 2 <= 14w (fast buffer build), chunk 3+ <= 20w.
    chunk_num = 1
    while idx < total:
        seam_before = _seam_after_token(words[idx - 1])
        max_w = second_chunk_max_words if chunk_num == 1 else next_chunk_max_words
        remaining = total - idx
        if remaining <= max_w + 3:
            chunks.append(SpeechChunk(text=" ".join(words[idx:]), seam_before=seam_before))
            break

        window_end = min(total, idx + max_w)
        cut: int | None = None

        # Prefer the LAST sentence end inside the window so sentences stay intact.
        for pos in range(window_end - 1, idx + 2, -1):
            if _is_sentence_end(words[pos]):
                cut = pos + 1
                break

        # Else prefer the LAST clause break in the second half of the window.
        if cut is None:
            min_clause = idx + max(4, max_w // 2)
            for pos in range(window_end - 1, min_clause - 1, -1):
                if _is_clause_break(words[pos]):
                    cut = pos + 1
                    break

        # Else prefer splitting right BEFORE a clause starter in the second half of the window.
        if cut is None:
            min_conj = idx + max(4, max_w // 2)
            for pos in range(window_end - 1, min_conj - 1, -1):
                if _norm_word(words[pos]) in _CLAUSE_STARTERS:
                    cut = pos
                    break

        if cut is None:
            cut = window_end
            while cut > idx + 4 and _norm_word(words[cut - 1]) in _AVOID_TRAILING:
                cut -= 1

        if 0 < total - cut <= 2:
            cut = total

        chunks.append(SpeechChunk(text=" ".join(words[idx:cut]), seam_before=seam_before))
        idx = cut
        chunk_num += 1

    return chunks


def split_into_speech_chunks(
    text: str,
    *,
    first_chunk_max_words: int = 8,
    first_chunk_min_words: int = 3,
    next_chunk_max_words: int = 20,
) -> list[str]:
    """Convenience wrapper returning chunk strings only."""
    return [
        c.text
        for c in split_speech_chunks_with_seams(
            text,
            first_chunk_max_words=first_chunk_max_words,
            first_chunk_min_words=first_chunk_min_words,
            next_chunk_max_words=next_chunk_max_words,
        )
    ]


@dataclass(frozen=True)
class DeltaResult:
    delta_text: str
    skipped_duplicate: bool = False
    prefix_trimmed: bool = False


class IncrementalSessionTracker:
    """Prevents repeated chunks during an active incremental speech session."""

    def __init__(self) -> None:
        self._accumulated = ""
        self._last_submitted = ""

    @property
    def accumulated_text(self) -> str:
        return self._accumulated

    def reset(self) -> None:
        self._accumulated = ""
        self._last_submitted = ""

    def extract_delta(self, text: str) -> DeltaResult:
        clean = " ".join(text.split())
        if not clean:
            return DeltaResult("", skipped_duplicate=False, prefix_trimmed=False)

        if not self._accumulated:
            self._accumulated = clean
            self._last_submitted = clean
            return DeltaResult(clean, skipped_duplicate=False, prefix_trimmed=False)

        if clean == self._last_submitted or clean == self._accumulated:
            return DeltaResult("", skipped_duplicate=True, prefix_trimmed=False)

        suffix = self._extract_prefix_suffix(self._accumulated, clean)
        if suffix is not None:
            self._accumulated = clean
            self._last_submitted = clean
            if not suffix:
                return DeltaResult("", skipped_duplicate=True, prefix_trimmed=True)
            return DeltaResult(suffix, skipped_duplicate=False, prefix_trimmed=True)

        if self._last_submitted != self._accumulated:
            suffix = self._extract_prefix_suffix(self._last_submitted, clean)
            if suffix is not None:
                if suffix:
                    self._accumulated = f"{self._accumulated} {suffix}".strip()
                self._last_submitted = clean
                if not suffix:
                    return DeltaResult("", skipped_duplicate=True, prefix_trimmed=True)
                return DeltaResult(suffix, skipped_duplicate=False, prefix_trimmed=True)

        self._accumulated = f"{self._accumulated} {clean}".strip()
        self._last_submitted = clean
        return DeltaResult(clean, skipped_duplicate=False, prefix_trimmed=False)

    @staticmethod
    def _extract_prefix_suffix(prefix: str, candidate: str) -> str | None:
        if not prefix or len(candidate) < len(prefix):
            stripped_prefix = prefix.rstrip(",;:. ")
            if (
                len(stripped_prefix) >= 6
                and candidate.startswith(stripped_prefix)
                and len(candidate) >= len(stripped_prefix)
            ):
                rest = candidate[len(stripped_prefix):]
                if not rest or rest[0] in " ,.;:!?":
                    return rest.lstrip(" ,;:. ")
            return None

        if candidate.startswith(prefix):
            rest = candidate[len(prefix):]
            if not rest:
                return ""
            if rest[0] in " ,.;:!?-)\"'/" or prefix[-1] in ",.;:!?-":
                return rest.lstrip(" ,;:-")

        stripped_prefix = prefix.rstrip(",;:. ")
        if (
            len(stripped_prefix) >= 6
            and stripped_prefix != prefix
            and candidate.startswith(stripped_prefix)
        ):
            rest = candidate[len(stripped_prefix):]
            if not rest or rest[0] in " ,.;:!?":
                return rest.lstrip(" ,;:. ")

        return None
