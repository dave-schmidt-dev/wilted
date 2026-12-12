"""Bounded, no-DTD parser for explicitly allowlisted public podcast feeds."""

from __future__ import annotations

import email.utils
import re
import unicodedata
import zlib
from dataclasses import dataclass
from datetime import datetime, timezone
from typing import Iterable
from urllib.parse import urlsplit
import xml.etree.ElementTree as ET

from Server.identity import canonical_https_url, derive_podcast_episode, normalize_rss_guid, episode_fingerprint


MAX_FEED_BYTES = 16 * 1024 * 1024
MAX_ITEMS = 100_000
MAX_TITLE_BYTES = 16 * 1024
MAX_NOTES_BYTES = 16 * 1024
MAX_GUID_BYTES = 4_096
_ENCODING_ATTRIBUTE = re.compile(r"(?<!\S)encoding\s*=\s*(['\"])([^'\"]*)\1")
_ENCODING_ALIASES = {
    "UTF-8": "utf-8", "UTF-16": "utf-16", "UTF-16LE": "utf-16-le", "UTF-16BE": "utf-16-be",
    "UTF-32": "utf-32", "UTF-32LE": "utf-32-le", "UTF-32BE": "utf-32-be",
    "ISO-8859-1": "iso-8859-1", "WINDOWS-1252": "cp1252",
}
_XML_NS = "http://www.w3.org/XML/1998/namespace"
_KNOWN_NAMESPACES = frozenset({
    "http://www.w3.org/2005/Atom",
    "http://www.itunes.com/dtds/podcast-1.0.dtd",
    "http://purl.org/dc/elements/1.1/",
    "http://purl.org/rss/1.0/modules/content/",
    "https://podcastindex.org/namespace/1.0",
})


class FeedRejected(ValueError):
    """Feed bytes or fields violate the bounded podcast parser contract."""


@dataclass(frozen=True, slots=True)
class FeedEpisode:
    """One immutable feed observation with stable identity and display fields."""

    episode_id: str
    title: str
    notes: str
    guid: str | None
    enclosure_url: str
    published_at_ms: int | None
    duration_ms: int | None
    byte_count: int | None
    fingerprint: str


@dataclass(frozen=True, slots=True)
class ParsedFeed:
    """A validated feed response prepared for an atomic catalog update."""

    canonical_url: str
    title: str
    episodes: tuple[FeedEpisode, ...]


def _encoding_name(raw: bytes) -> tuple[str, str]:
    """Resolve a supported XML encoding and reject BOM/signature conflicts."""
    signatures = (
        (b"\x00\x00\xfe\xff", "utf-32-be", 4), (b"\xff\xfe\x00\x00", "utf-32-le", 4),
        (b"\xef\xbb\xbf", "utf-8", 3), (b"\xfe\xff", "utf-16-be", 2), (b"\xff\xfe", "utf-16-le", 2),
        (b"\x00\x00\x00<", "utf-32-be", 0), (b"<\x00\x00\x00", "utf-32-le", 0),
        (b"\x00<\x00?", "utf-16-be", 0), (b"<\x00?\x00", "utf-16-le", 0),
    )
    encoding = "utf-8"
    skip = 0
    signature_fixed = False
    for marker, found, length in signatures:
        if raw.startswith(marker):
            encoding, skip, signature_fixed = found, length, True
            break
    if b"\x00" in raw and not signature_fixed:
        raise FeedRejected("malformed_encoding")
    unit = 4 if encoding.startswith("utf-32") else 2 if encoding.startswith("utf-16") else 1
    if signature_fixed and (len(raw) - skip) % unit:
        raise FeedRejected("malformed_encoding")

    decoder_encoding = encoding
    try:
        # Decode by the byte signature before examining declarations. This is
        # what makes UTF-16/32 declarations visible to the same checks.
        probe_codec = decoder_encoding if signature_fixed else "latin-1"
        probe = raw[skip:].decode(probe_codec, "strict")
    except (LookupError, UnicodeDecodeError) as error:
        raise FeedRejected("malformed_encoding") from error
    declarations: list[str] = []
    if probe.startswith("<?xml") and len(probe) > 5 and probe[5] in " \t\r\n":
        prolog_end = probe.find("?>", 6, 4096)
        if prolog_end < 0:
            if len(probe) >= 4096:
                raise FeedRejected("xml_prolog_limit")
        else:
            prolog = probe[:prolog_end + 2]
            if len(prolog.encode("utf-8")) > 4096:
                raise FeedRejected("xml_prolog_limit")
            declarations = [match[1] for match in _ENCODING_ATTRIBUTE.findall(prolog)]
            for name in declarations:
                if (not name or len(name) > 64 or not name[0].isalpha()
                        or any(not (char.isascii() and (char.isalnum() or char in "._-")) for char in name)):
                    raise FeedRejected("unsupported_encoding")
    declared_codecs: list[str] = []
    for name in declarations:
        codec = _ENCODING_ALIASES.get(name.upper())
        if codec is None:
            raise FeedRejected("unsupported_encoding")
        declared_codecs.append(codec)
    if declared_codecs and any(name != declared_codecs[0] for name in declared_codecs):
        raise FeedRejected("encoding_disagreement")
    declared = declared_codecs[0] if declared_codecs else None

    if signature_fixed:
        allowed_declarations = {
            "utf-8": {"utf-8"},
            "utf-16-le": {"utf-16", "utf-16-le"}, "utf-16-be": {"utf-16", "utf-16-be"},
            "utf-32-le": {"utf-32", "utf-32-le"}, "utf-32-be": {"utf-32", "utf-32-be"},
        }.get(encoding, {encoding})
        if declared is not None and declared not in allowed_declarations:
            raise FeedRejected("encoding_disagreement")
    elif declared is not None:
        if declared in {"utf-16", "utf-16-le", "utf-16-be", "utf-32", "utf-32-le", "utf-32-be"}:
            raise FeedRejected("encoding_disagreement")
        encoding = declared

    try:
        text = raw[skip:].decode(encoding, "strict")
    except (LookupError, UnicodeDecodeError) as error:
        raise FeedRejected("malformed_encoding") from error
    if encoding == "cp1252" and any(byte in raw for byte in (b"\x81", b"\x8d", b"\x8f", b"\x90", b"\x9d")):
        raise FeedRejected("malformed_encoding")
    if not text:
        raise FeedRejected("empty_feed")
    # NUL and XML-forbidden controls are refused before handing text to Expat.
    if any((ord(char) < 0x20 and char not in "\t\n\r") or 0xD800 <= ord(char) <= 0xDFFF for char in text):
        raise FeedRejected("malformed_encoding")
    return encoding, text


def _utf8_parser_payload(text: str) -> bytes:
    """Re-encode classified XML as UTF-8 while preserving parser checks."""
    if text.startswith("<?xml") and len(text) > 5 and text[5] in " \t\r\n":
        end = text.find("?>", 6, 4096)
        if end >= 0:
            declaration = text[:end + 2]
            declaration = _ENCODING_ATTRIBUTE.sub('encoding="UTF-8"', declaration)
            text = declaration + text[end + 2:]
    return text.encode("utf-8")


def _bounded_payload(payload: bytes) -> bytes:
    if not isinstance(payload, bytes) or not payload or len(payload) > MAX_FEED_BYTES:
        raise FeedRejected("feed_size_limit")
    if not payload.startswith(b"\x1f\x8b"):
        return payload
    decompressor = zlib.decompressobj(16 + zlib.MAX_WBITS)
    output = bytearray()
    try:
        for offset in range(0, len(payload), 64 * 1024):
            chunk = decompressor.decompress(payload[offset:offset + 64 * 1024], MAX_FEED_BYTES + 1 - len(output))
            output.extend(chunk)
            if len(output) > MAX_FEED_BYTES or decompressor.unconsumed_tail:
                raise FeedRejected("decompressed_size_limit")
        output.extend(decompressor.flush(MAX_FEED_BYTES + 1 - len(output)))
    except (zlib.error, ValueError) as error:
        if isinstance(error, FeedRejected):
            raise
        raise FeedRejected("invalid_compression") from error
    if len(output) > MAX_FEED_BYTES or not decompressor.eof or decompressor.unused_data:
        raise FeedRejected("decompressed_size_limit")
    return bytes(output)


def _scan_declarations(text: str) -> None:
    """Refuse podcast DTD/entity markup before creating an XML parser."""
    state = "content"
    quote = ""
    index = 0
    while index < len(text):
        if state == "content" and text.startswith("<!--", index):
            state, index = "comment", index + 4
            continue
        if state == "content" and text.startswith("<![CDATA[", index):
            state, index = "cdata", index + 9
            continue
        if state == "content" and text.startswith("<?", index):
            state, index = "pi", index + 2
            continue
        if state == "content" and text.startswith("<!DOCTYPE", index):
            raise FeedRejected("doctype_refused")
        if state == "content" and text.startswith("<!ENTITY", index):
            raise FeedRejected("entity_declaration")
        char = text[index]
        if state == "comment" and text.startswith("-->", index):
            state, index = "content", index + 3
            continue
        if state == "cdata" and text.startswith("]]>", index):
            state, index = "content", index + 3
            continue
        if state == "pi" and text.startswith("?>", index):
            state, index = "content", index + 2
            continue
        if state == "content" and char == "<":
            state = "tag"
        elif state == "tag":
            if char in "\"'":
                quote = char
                state = "tag_quote"
            elif char == ">":
                state = "content"
        elif state == "tag_quote" and char == quote:
            state = "tag"
        index += 1


def _split_name(tag: str) -> tuple[str, str]:
    if tag.startswith("{"):
        namespace, local = tag[1:].split("}", 1)
        if namespace not in _KNOWN_NAMESPACES | {_XML_NS}:
            raise FeedRejected("untrusted_namespace")
        return namespace, local
    return "", tag


def _children(element: ET.Element, local_name: str) -> list[ET.Element]:
    return [child for child in element if _split_name(child.tag)[1].lower() == local_name.lower()]


def _field(element: ET.Element, name: str, *, required: bool = False) -> str | None:
    values = ["".join(node.itertext()).strip() for node in _children(element, name)]
    values = [value for value in values if value]
    if len(set(values)) > 1:
        raise FeedRejected("conflicting_identity_field")
    if required and not values:
        raise FeedRejected("missing_identity_field")
    return values[0] if values else None


def _duration_ms(value: str | None) -> int | None:
    if value is None:
        return None
    try:
        parts = value.split(":")
        if len(parts) == 1:
            seconds = float(parts[0])
        elif len(parts) in {2, 3}:
            seconds = sum(float(part) * (60 ** position) for position, part in enumerate(reversed(parts)))
        else:
            raise ValueError
    except (ValueError, OverflowError) as error:
        raise FeedRejected("invalid_duration") from error
    if seconds < 0 or seconds > 366 * 24 * 3600:
        raise FeedRejected("invalid_duration")
    return round(seconds * 1000)


def _published_ms(value: str | None) -> int | None:
    if value is None:
        return None
    try:
        try:
            parsed = email.utils.parsedate_to_datetime(value)
        except (TypeError, ValueError):
            parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            raise ValueError
        return round(parsed.astimezone(timezone.utc).timestamp() * 1000)
    except (OverflowError, OSError, ValueError) as error:
        raise FeedRejected("invalid_publication_date") from error


def _enclosure(item: ET.Element, *, allowed_origins: frozenset[str]) -> tuple[str, int | None]:
    candidates: list[tuple[str, str | None]] = []
    for node in item:
        namespace, local = _split_name(node.tag)
        if namespace == "" and local.lower() == "enclosure":
            url = node.attrib.get("url") or node.attrib.get("href")
            if url:
                candidates.append((url.strip(), node.attrib.get("length")))
        elif namespace == "http://www.w3.org/2005/Atom" and local.lower() == "link":
            if node.attrib.get("rel") == "enclosure" and node.attrib.get("href"):
                candidates.append((node.attrib["href"].strip(), node.attrib.get("length")))
    if not candidates:
        raise FeedRejected("missing_enclosure")
    canonical: list[tuple[str, int | None]] = []
    for url, length in candidates:
        try:
            value = canonical_https_url(url)
            origin = "https://" + urlsplit(value).netloc
        except ValueError as error:
            raise FeedRejected("invalid_enclosure_url") from error
        if origin not in allowed_origins:
            raise FeedRejected("enclosure_origin_not_allowlisted")
        if length is None:
            count = None
        else:
            try:
                count = int(length)
            except ValueError as error:
                raise FeedRejected("invalid_enclosure_length") from error
            if count < 0 or count >= 2**63:
                raise FeedRejected("invalid_enclosure_length")
        canonical.append((value, count))
    if len(set(canonical)) > 1:
        raise FeedRejected("conflicting_identity_field")
    return canonical[0]


def parse_feed(payload: bytes, *, feed_url: str, allowed_enclosure_origins: Iterable[str]) -> ParsedFeed:
    """Parse one synthetic or fetched podcast feed under the 16 MiB boundary."""
    try:
        canonical_feed_url = canonical_https_url(feed_url)
    except ValueError as error:
        raise FeedRejected("invalid_feed_url") from error
    raw = _bounded_payload(payload)
    _encoding, text = _encoding_name(raw)
    _scan_declarations(text)
    try:
        root = ET.fromstring(_utf8_parser_payload(text))
    except (ET.ParseError, ValueError, RecursionError) as error:
        raise FeedRejected("malformed_xml") from error
    root_namespace, root_name = _split_name(root.tag)
    if root_name.lower() not in {"rss", "feed"}:
        raise FeedRejected("unsupported_feed_root")
    if root_name.lower() == "feed" and root_namespace != "http://www.w3.org/2005/Atom":
        raise FeedRejected("unsupported_feed_root")
    # Validate namespaces across attributes too, not only those used below.
    for node in root.iter():
        _split_name(node.tag)
        for attribute in node.attrib:
            _split_name(attribute)
    if root_name.lower() == "rss":
        channels = _children(root, "channel")
        if len(channels) != 1:
            raise FeedRejected("invalid_rss_channel")
        channel = channels[0]
        items = _children(channel, "item")
        feed_title = _field(channel, "title") or ""
    else:
        channel = root
        items = _children(root, "entry")
        feed_title = _field(root, "title") or ""
    if len(items) > MAX_ITEMS:
        raise FeedRejected("item_count_limit")
    if len(feed_title.encode("utf-8")) > MAX_TITLE_BYTES:
        raise FeedRejected("title_limit")
    allowed = frozenset(allowed_enclosure_origins)
    parsed: list[FeedEpisode] = []
    seen_ids: dict[str, FeedEpisode] = {}
    for item in items:
        title = _field(item, "title") or ""
        if len(title.encode("utf-8")) > MAX_TITLE_BYTES:
            raise FeedRejected("title_limit")
        notes = _field(item, "description") or _field(item, "summary") or ""
        if len(notes.encode("utf-8")) > MAX_NOTES_BYTES:
            raise FeedRejected("notes_limit")
        guid_value = _field(item, "guid")
        atom_id = _field(item, "id")
        if guid_value and atom_id and normalize_rss_guid(guid_value) != normalize_rss_guid(atom_id):
            raise FeedRejected("conflicting_identity_field")
        identity_value = guid_value or atom_id
        guid = normalize_rss_guid(identity_value) if identity_value is not None else None
        enclosure_url, byte_count = _enclosure(item, allowed_origins=allowed)
        try:
            item_id = derive_podcast_episode(canonical_feed_url, guid, enclosure_url)
        except ValueError as error:
            raise FeedRejected("invalid_episode_identity") from error
        duration_value = _field(item, "duration")
        if duration_value is None:
            duration_value = _field(item, "itunes:duration")
        duration_ms = _duration_ms(duration_value)
        pub_value = _field(item, "pubDate") or _field(item, "published") or _field(item, "updated")
        try:
            fingerprint = episode_fingerprint(title)
        except ValueError as error:
            raise FeedRejected("unsupported_title") from error
        episode = FeedEpisode(item_id, title, notes, guid, enclosure_url,
                              _published_ms(pub_value), duration_ms, byte_count, fingerprint)
        previous = seen_ids.get(item_id)
        if previous is not None and previous != episode:
            raise FeedRejected("conflicting_duplicate_episode")
        if previous is None:
            parsed.append(episode)
            seen_ids[item_id] = episode
    return ParsedFeed(canonical_feed_url, feed_title, tuple(parsed))
