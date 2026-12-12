"""Python equivalent of WiltedDomain's stable podcast identity functions."""

from __future__ import annotations

import hashlib
import ipaddress
import re
import unicodedata
from urllib.parse import urlsplit


_MALFORMED_ESCAPE = re.compile(r"%(?![0-9a-fA-F]{2})")
_PERCENT_ESCAPE = re.compile(r"%[0-9a-fA-F]{2}")
_UNRESERVED = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
_SUB_DELIMITERS = "!$&'()*+,;="
_PCHAR = _UNRESERVED + _SUB_DELIMITERS + ":@"
_PATH_ALLOWED = frozenset(_PCHAR + "/")
_QUERY_ALLOWED = frozenset(_PCHAR + "/?")
_IPV_FUTURE = re.compile(r"v[0-9a-fA-F]+\.[A-Za-z0-9._~!$&'()*+,;=:-]+", re.IGNORECASE)


def _canonical_url_component(value: str, field: str) -> str:
    """Escape non-RFC characters and reject ambiguous mixed escaped components."""
    allowed = _PATH_ALLOWED if field == "path" else _QUERY_ALLOWED
    has_escape = bool(_PERCENT_ESCAPE.search(value))
    needs_encoding = any(
        character != "%" and (ord(character) > 127 or character not in allowed)
        for character in value
    )
    if has_escape and needs_encoding:
        raise ValueError(f"URL {field} mixes percent escapes with characters requiring encoding")

    result: list[str] = []
    index = 0
    while index < len(value):
        character = value[index]
        if character == "%":
            # Malformed escapes are rejected before component canonicalization.
            result.append(value[index : index + 3])
            index += 3
        elif character in allowed:
            result.append(character)
            index += 1
        else:
            try:
                result.extend(f"%{byte:02X}" for byte in character.encode("utf-8"))
            except UnicodeEncodeError as error:
                raise ValueError(f"URL {field} contains invalid Unicode") from error
            index += 1
    return "".join(result)


def _canonical_host(netloc: str, host: str) -> str:
    """Validate a credential-free RFC-style host and preserve literal syntax."""
    if netloc.startswith("["):
        closing_bracket = netloc.find("]")
        if closing_bracket < 0:
            raise ValueError("URL host has an unclosed IP literal")
        literal = host.lower()
        try:
            ipaddress.IPv6Address(literal)
        except ipaddress.AddressValueError:
            if not _IPV_FUTURE.fullmatch(literal):
                raise ValueError("URL IP literal is unsupported")
        return f"[{literal}]"

    if "[" in netloc or "]" in netloc:
        raise ValueError("URL host contains an invalid bracket")
    if any(character not in (_UNRESERVED + _SUB_DELIMITERS + ".") for character in host):
        raise ValueError("URL host contains an invalid character")
    if len(host) > 253:
        raise ValueError("URL host is too long")

    labels = host.split(".")
    for label in labels:
        if label.lower().startswith("xn--"):
            try:
                decoded = label.encode("ascii").decode("idna")
                encoded = decoded.encode("idna").decode("ascii")
            except UnicodeError as error:
                raise ValueError("URL host contains invalid punycode") from error
            if encoded.lower() != label.lower():
                raise ValueError("URL host contains noncanonical punycode")

    # Reject dotted numeric strings that resemble but are not valid IPv4.
    if "." in host and re.fullmatch(r"[0-9.]+", host):
        try:
            ipaddress.IPv4Address(host)
        except ipaddress.AddressValueError as error:
            raise ValueError("URL IPv4 host is invalid") from error
    return host.lower()


def canonical_https_url(value: str) -> str:
    """Canonicalize an HTTPS URL the same way as ``ItemID.canonicalURL``."""
    if not isinstance(value, str) or not value:
        raise ValueError("URL must be a nonempty string")
    if value[0].isspace():
        raise ValueError("URL must not begin with whitespace")
    if any(unicodedata.category(character) in {"Cc", "Cf"} for character in value):
        raise ValueError("URL must not contain control characters")
    if "\\" in value:
        raise ValueError("URL must not contain an unescaped backslash")
    if _MALFORMED_ESCAPE.search(value):
        raise ValueError("URL contains a malformed percent escape")
    try:
        parts = urlsplit(value)
    except ValueError as error:
        raise ValueError("URL is invalid") from error
    host = parts.hostname
    if parts.scheme.lower() != "https" or not host:
        raise ValueError("URL must be HTTPS with a host")
    if not parts.netloc.isascii() or "@" in parts.netloc or "%" in parts.netloc:
        raise ValueError("URL authority must be ASCII and credential-free")
    if parts.netloc.endswith(":"):
        raise ValueError("URL port is invalid")
    try:
        port = parts.port
    except ValueError as error:
        raise ValueError("URL port is invalid") from error

    canonical_host = _canonical_host(parts.netloc, host)
    authority = canonical_host
    if port is not None and port != 443:
        authority += f":{port}"
    path = _canonical_url_component(parts.path, "path")
    query = _canonical_url_component(parts.query, "query")
    # urlsplit intentionally discards whether an empty query marker was present.
    before_fragment = value.split("#", 1)[0]
    has_query_marker = "?" in before_fragment
    canonical = f"https://{authority}{path}"
    if has_query_marker:
        canonical += f"?{query}"
    return canonical


def normalize_rss_guid(value: str) -> str:
    """Trim and NFC-normalize a nonempty, bounded RSS GUID."""
    normalized = unicodedata.normalize("NFC", value.strip())
    if not normalized or len(normalized.encode("utf-8")) > 4_096:
        raise ValueError("RSS GUID must contain 1...4096 UTF-8 bytes")
    if any(unicodedata.category(character) in {"Cc", "Cf"} for character in normalized):
        raise ValueError("RSS GUID must not contain control characters")
    return normalized


def normalize_episode_title(value: str) -> str:
    """Normalize titles with the same conservative rules as Wilted on Swift.

    Punctuation remains significant. Unsupported controls, unassigned code
    points and lone surrogates are refused so a caller can hold the episode
    for review instead of making an unsafe non-match.
    """
    if not isinstance(value, str):
        raise ValueError("episode title must be text")
    if any(ord(character) in range(0x1C, 0x20) or unicodedata.category(character) == "Cn"
           or 0xD800 <= ord(character) <= 0xDFFF for character in value):
        raise ValueError("episode title contains unsupported characters")

    value = unicodedata.normalize("NFC", value)
    # Foundation's en_US_POSIX fold preserves these historical Cyrillic
    # characters where Python casefold would map them differently.
    folded = "".join(
        character if 0x1C80 <= ord(character) <= 0x1C88
        else character.casefold().lower()
        for character in value
    )
    folded = unicodedata.normalize("NFC", folded)
    output: list[str] = []
    prior_original = ""
    after_zs_space = False
    forbidden_before_space = {0x0D4E, 0x111C2, 0x111C3, 0x113D1, 0x1193F,
                              0x11941, 0x11D46, 0x11F02, *range(0x11A84, 0x11A8A)}
    for character in folded:
        if (unicodedata.category(character) == "Zs" and prior_original
                and (unicodedata.category(prior_original) == "Cf" or ord(prior_original) in forbidden_before_space)):
            raise ValueError("episode title contains unsupported grapheme adjacency")
        if character.isspace():
            output.append(" ")
            after_zs_space = unicodedata.category(character) == "Zs"
        elif after_zs_space:
            category = unicodedata.category(character)
            codepoint = ord(character)
            is_extender = (
                category in {"Mn", "Me"}
                or codepoint in {0x0E33, 0x0EB3, 0xFF9E, 0xFF9F, 0x200C, 0x200D}
                or 0x1F3FB <= codepoint <= 0x1F3FF
                or 0xE0020 <= codepoint <= 0xE007F
            )
            if category == "Mc":
                raise ValueError("episode title contains unsupported grapheme adjacency")
            if is_extender:
                prior_original = character
                continue
            output.append(character)
            after_zs_space = False
        else:
            output.append(character)
            after_zs_space = False
        prior_original = character
    return " ".join("".join(output).split())


def episode_fingerprint(value: str) -> str:
    """Hash the shared title identity used by the consented handover baseline."""
    return "sha256:" + hashlib.sha256(normalize_episode_title(value).encode("utf-8")).hexdigest()


def _namespaced_sha256(namespace: str, value: str) -> str:
    digest = hashlib.sha256(f"{namespace}\n{value}".encode("utf-8")).hexdigest()
    return f"item-{digest}"


def derive_podcast_feed(feed_url: str) -> str:
    """Derive a source-kind-namespaced podcast feed ID."""
    canonical = canonical_https_url(feed_url)
    return _namespaced_sha256("podcast.feed", canonical)


def derive_podcast_episode(feed_url: str, rss_guid: str | None, enclosure_url: str) -> str:
    """Derive an episode ID from its feed and GUID, or enclosure when absent."""
    canonical_feed = canonical_https_url(feed_url)
    canonical_enclosure = canonical_https_url(enclosure_url)
    if rss_guid is None:
        return _namespaced_sha256("podcast.episode.enclosure", canonical_enclosure)
    guid = normalize_rss_guid(rss_guid)
    return _namespaced_sha256("podcast.episode.guid", f"{canonical_feed}\n{guid}")


def derive_article_feed(feed_url: str) -> str:
    """Derive the article-feed namespace for the same canonical feed URL."""
    canonical = canonical_https_url(feed_url)
    return _namespaced_sha256("article.feed", canonical)


def derive_article_url(url: str) -> str:
    """Preserve the existing unnamespaced article URL identity."""
    canonical = canonical_https_url(url)
    return f"item-{hashlib.sha256(canonical.encode('utf-8')).hexdigest()}"


def derive_podcast_revision(item_id: str, content_hash: str) -> str:
    """Derive an immutable podcast revision from a verified SHA-256 value."""
    if len(content_hash) != 71 or not content_hash.startswith("sha256:"):
        raise ValueError("content hash must be sha256 followed by 64 lowercase hex digits")
    digest = content_hash.removeprefix("sha256:")
    if any(character not in "0123456789abcdef" for character in digest):
        raise ValueError("content hash must be sha256 followed by 64 lowercase hex digits")
    value = f"{item_id}\n{content_hash}"
    return "rev-" + hashlib.sha256(f"podcast.downloaded.audio\n{value}".encode()).hexdigest()


def derive_downloaded_revision(content_hash: str) -> str:
    """Derive the legacy content-only downloaded-audio namespace."""
    if len(content_hash) != 71 or not content_hash.startswith("sha256:"):
        raise ValueError("content hash must be sha256 followed by 64 lowercase hex digits")
    digest = content_hash.removeprefix("sha256:")
    if any(character not in "0123456789abcdef" for character in digest):
        raise ValueError("content hash must be sha256 followed by 64 lowercase hex digits")
    return "rev-" + hashlib.sha256(f"downloaded.audio\n{content_hash}".encode()).hexdigest()
