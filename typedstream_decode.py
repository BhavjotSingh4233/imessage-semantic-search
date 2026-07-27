"""Decode iMessage `message.attributedBody` (legacy NSArchiver `typedstream`) to plain text.

See SCHEMA_NOTES.md: `text` is NULL for ~87% of rows, so this is on the critical path.

Two implementations:
  * `fast_decode`  — the minimal targeted extractor validated in SCHEMA_NOTES.md
                     (20,000/20,000 exact match against rows where `text` is ground truth).
                     ~50x faster than a full unarchive, which matters at 1.4M rows.
  * `slow_decode`  — full unarchive via `pytypedstream`; used only when `fast_decode`
                     returns nothing, and as the correctness oracle in `validate.py`.

`decode` tries fast then slow.
"""

from __future__ import annotations

MAGIC = b"\x04\x0bstreamtyped"

# Placeholder codepoint Messages uses for attachments / app payloads inside the string.
OBJ_REPLACEMENT = "￼"


def _read_len(buf: bytes, i: int) -> tuple[int, int]:
    """Read a typedstream length/integer at `buf[i]`. Returns (value, next_index)."""
    b = buf[i]
    if b == 0x81:
        return int.from_bytes(buf[i + 1 : i + 3], "little"), i + 3
    if b == 0x82:
        return int.from_bytes(buf[i + 1 : i + 4], "little"), i + 4
    if b == 0x83:
        return int.from_bytes(buf[i + 1 : i + 5], "little"), i + 5
    return b, i + 1


def fast_decode(blob: bytes) -> str | None:
    """Pull the backing NSString out of an archived NSAttributedString.

    Layout after the header is: ... `NSString` class name, `\\x01\\x94\\x84` object/type
    preamble, `+` (0x2B, "C string follows"), varint byte length, then UTF-8 bytes.
    """
    if not blob or not blob.startswith(MAGIC):
        return None
    idx = blob.find(b"NSString", len(MAGIC))
    if idx < 0:
        return None
    plus = blob.find(b"+", idx)
    if plus < 0 or plus - idx > 32:
        return None
    n, start = _read_len(blob, plus + 1)
    if n <= 0 or start + n > len(blob):
        return None
    try:
        return blob[start : start + n].decode("utf-8")
    except UnicodeDecodeError:
        try:
            return blob[start : start + n].decode("utf-8", "replace")
        except Exception:
            return None


_unarchive = None


def _find_nsstring(node, depth: int = 0):
    """Depth-first hunt for the backing NSString.

    `NSMutableAttributedString` nests the immutable `NSAttributedString` (which owns the
    string) under `super_object`, so a flat scan of `contents` misses it entirely.
    """
    if node is None or depth > 8:
        return None
    # Messages emits both NSString and NSMutableString as the backing store.
    if type(node).__name__ in ("NSString", "NSMutableString"):
        return node.value
    for attr in ("super_object",):
        found = _find_nsstring(getattr(node, attr, None), depth + 1)
        if found:
            return found
    for item in getattr(node, "contents", None) or []:
        found = _find_nsstring(getattr(item, "value", None), depth + 1)
        if found:
            return found
    return None


def slow_decode(blob: bytes) -> str | None:
    """Full unarchive; returns the backing NSString of the archived attributed string."""
    global _unarchive
    if _unarchive is None:
        import typedstream

        _unarchive = typedstream.unarchive_from_data
    try:
        obj = _unarchive(blob)
    except Exception:
        return None
    return _find_nsstring(obj)


def decode(blob: bytes | None) -> str | None:
    if not blob:
        return None
    s = fast_decode(blob)
    if s is None:
        s = slow_decode(blob)
    return s


_CONTROL = {c: None for c in range(32) if c not in (9, 10)} | {127: None}


def clean(s: str | None) -> str:
    """Normalise a message body for indexing.

    Drops the U+FFFC attachment placeholder and U+FEFF BOM, normalises CR/CRLF to LF
    (real messages contain bare CRs, which would otherwise corrupt the one-line-per-
    message transcript layout), and strips remaining C0 control characters.
    """
    if not s:
        return ""
    s = s.replace(OBJ_REPLACEMENT, " ").replace("﻿", "")
    s = s.replace("\r\n", "\n").replace("\r", "\n")
    return s.translate(_CONTROL).strip()
