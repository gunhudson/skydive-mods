"""Clean pasted Skydive / AI replies so they sound natural when spoken."""

from __future__ import annotations

import re

_CODE_BLOCK_RE = re.compile(r"```[\s\S]*?```", re.MULTILINE)
_INLINE_CODE_RE = re.compile(r"`([^`]+)`")
_MD_LINK_RE = re.compile(r"\[([^\]]+)\]\((https?://[^)]+)\)")
_BARE_URL_RE = re.compile(r"https?://\S+")
_HEADING_RE = re.compile(r"(?m)^\s{0,3}#{1,6}\s+(.+?)\s*$")
_BULLET_RE = re.compile(r"(?m)^\s*(?:[-*+•]|\d+[.)])\s+")
_BLOCKQUOTE_RE = re.compile(r"(?m)^\s*>\s?")
_BOLD_ITALIC_RE = re.compile(r"(\*\*\*|___|\*\*|__|\*|_)(?=\S)(.+?)(?<=\S)\1")
_MULTI_SPACE_RE = re.compile(r"[ \t]{2,}")


def _join_lines_naturally(text: str, *, punctuate_lines: bool) -> str:
    lines = [ln.strip() for ln in text.split("\n")]
    out: list[str] = []
    for ln in lines:
        if not ln:
            continue
        if punctuate_lines and ln[-1] not in ".!?,;:":
            ln = ln + "."
        out.append(ln)
    return " ".join(out)


def clean_reply_text(text: str, *, clean_markdown: bool = True, max_chars: int = 12000) -> str:
    """Normalize pasted text for speech synthesis."""
    cleaned = text.replace("\r\n", "\n").replace("\r", "\n").strip()
    if not cleaned:
        return ""

    if clean_markdown:
        had_bullets_or_multiline = bool(_BULLET_RE.search(cleaned)) or ("\n" in cleaned)
        cleaned = _CODE_BLOCK_RE.sub(" Code block omitted. ", cleaned)
        cleaned = _MD_LINK_RE.sub(r"\1", cleaned)
        cleaned = _INLINE_CODE_RE.sub(r"\1", cleaned)
        cleaned = _BARE_URL_RE.sub("link", cleaned)
        cleaned = _BLOCKQUOTE_RE.sub("", cleaned)
        cleaned = _HEADING_RE.sub(lambda m: m.group(1).rstrip(".:!?") + ".", cleaned)
        cleaned = _BULLET_RE.sub("", cleaned)
        # Run twice for nested bold/italic.
        cleaned = _BOLD_ITALIC_RE.sub(r"\2", cleaned)
        cleaned = _BOLD_ITALIC_RE.sub(r"\2", cleaned)
        cleaned = _join_lines_naturally(cleaned, punctuate_lines=had_bullets_or_multiline)
    else:
        cleaned = re.sub(r"\n{2,}", ". ", cleaned).replace("\n", " ")

    cleaned = _MULTI_SPACE_RE.sub(" ", cleaned).strip()
    cleaned = re.sub(r"\.\s*\.", ".", cleaned)

    if max_chars > 0 and len(cleaned) > max_chars:
        cleaned = cleaned[:max_chars].rsplit(" ", 1)[0].strip()

    return cleaned
