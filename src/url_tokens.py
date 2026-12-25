"""Per-call encoded URL decoding and placeholder expansion for gemini-shell-bridge."""
from __future__ import annotations

import re
import shlex
from urllib.parse import urlsplit

MAX_ENCODED_URLS = 128
MAX_DECODED_URL_BYTES = 16 * 1024
MAX_ENCODED_TOKEN_CHARS = MAX_DECODED_URL_BYTES * 2  # worst-case 2x expansion for ^-escaping
ENCODED_URL_NAME_RE = re.compile(r"^[A-Za-z0-9_-]{1,32}$")
_UNESCAPED_FORBIDDEN = frozenset(":/.")
_ESCAPE_MAP = {
    "^": "^",
    "c": ":",
    "s": "/",
    "d": ".",
}

# Strictly match only the GSB_URL / GSB_URL_SH namespace (case-insensitive) so
# ordinary Jinja/Go/GitHub Actions {{...}} templates are never touched.
GSB_URL_PLACEHOLDER_RE = re.compile(
    r"\{\{(?P<ns>[Gg][Ss][Bb]_[Uu][Rr][Ll](?:_[Ss][Hh])?)\.(?P<id>[^}\s]*)\}\}"
)


def encode_url_token(url: str) -> str:
    """Encode a URL with uniform `^`-escaping (`^`->`^^`, `:`->`^c`, `/`->`^s`, `.`->`^d`)."""
    return (
        url.replace("^", "^^")
        .replace(":", "^c")
        .replace("/", "^s")
        .replace(".", "^d")
    )


def _decode_url_token(token: str, name: str) -> str:
    if not isinstance(token, str) or not token:
        raise ValueError(f"encodedUrls[{name}] must be a non-empty string")
    if len(token) > MAX_ENCODED_TOKEN_CHARS:
        raise ValueError(f"encodedUrls[{name}] exceeds {MAX_ENCODED_TOKEN_CHARS} characters")
    if any(ch.isspace() or ord(ch) < 0x20 or ord(ch) == 0x7F for ch in token):
        raise ValueError(f"encodedUrls[{name}] contains whitespace or control characters")

    out: list[str] = []
    i = 0
    n = len(token)
    while i < n:
        ch = token[i]
        if ch in _UNESCAPED_FORBIDDEN:
            raise ValueError(
                f"encodedUrls[{name}] contains unescaped {ch!r} "
                "(escape ':'->'^c', '/'->'^s', '.'->'^d', '^'->'^^')"
            )
        if ch == "^":
            if i + 1 >= n:
                raise ValueError(f"encodedUrls[{name}] has a trailing '^' escape")
            code = token[i + 1]
            mapped = _ESCAPE_MAP.get(code)
            if mapped is None:
                raise ValueError(
                    f"encodedUrls[{name}] has invalid escape '^{code}' "
                    "(allowed: '^c', '^s', '^d', '^^')"
                )
            out.append(mapped)
            i += 2
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def decode_encoded_urls(raw: object) -> dict[str, str]:
    """Decode one-call `^`-escaped URL tokens into a transient lowercase id -> URL map."""
    if raw is None:
        return {}
    if not isinstance(raw, dict):
        raise ValueError("encodedUrls must be an object")
    if len(raw) > MAX_ENCODED_URLS:
        raise ValueError(f"encodedUrls supports at most {MAX_ENCODED_URLS} entries")
    aliases: dict[str, str] = {}
    for name, token in raw.items():
        if not isinstance(name, str) or not ENCODED_URL_NAME_RE.fullmatch(name):
            raise ValueError("encodedUrls keys must match [A-Za-z0-9_-]{1,32}")
        url = _decode_url_token(token, name)
        if len(url.encode("utf-8")) > MAX_DECODED_URL_BYTES:
            raise ValueError(f"encodedUrls[{name}] exceeds {MAX_DECODED_URL_BYTES} bytes")
        if not url or any(ch.isspace() or ord(ch) < 0x20 or ord(ch) == 0x7F for ch in url):
            raise ValueError(f"encodedUrls[{name}] contains whitespace or control characters")
        try:
            parsed = urlsplit(url)
        except ValueError as exc:
            raise ValueError(f"encodedUrls[{name}] is not a valid URL") from exc
        if parsed.scheme.lower() not in {"http", "https"} or not parsed.netloc:
            raise ValueError(f"encodedUrls[{name}] must be an http(s) URL")
        key = name.lower()
        if key in aliases:
            raise ValueError(f"encodedUrls has duplicate id {name!r} (case-insensitive)")
        aliases[key] = url
    return aliases


def expand_url_placeholders(text: str, aliases: dict[str, str]) -> str:
    """Expand {{GSB_URL.<id>}} (raw) and {{GSB_URL_SH.<id>}} (POSIX shell-quoted).

    Fails fast on any unknown or malformed GSB_URL placeholder even when aliases is empty.
    Non-GSB_URL templates such as Jinja/Go {{ foo }} are left untouched.
    """
    if "{{" not in text:
        return text

    def _replace(match: re.Match[str]) -> str:
        ns = match.group("ns").lower()
        raw_id = match.group("id")
        if not raw_id or not ENCODED_URL_NAME_RE.fullmatch(raw_id):
            raise ValueError(f"invalid GSB_URL placeholder: {match.group(0)}")
        url = aliases.get(raw_id.lower())
        if url is None:
            raise ValueError(f"unknown encodedUrls id {raw_id!r} in placeholder {match.group(0)}")
        if ns == "gsb_url_sh":
            return shlex.quote(url)
        return url

    return GSB_URL_PLACEHOLDER_RE.sub(_replace, text)
