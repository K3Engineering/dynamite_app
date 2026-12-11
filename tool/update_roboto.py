"""Regenerate fonts/Roboto-Variable.woff2 from one pinned upstream TTF.

The generator fixes Roboto's width at 100%, keeps the Google Fonts Latin subset
plus EXTRA_CODEPOINTS, and writes WOFF2 locally with fontTools. The upstream
binary's commit-pinned URL and SHA-256 keep regeneration independent of changes
to Google's font-serving infrastructure.

Requires network access and the pinned packages in requirements-font.txt:

    python -m pip install -r tool/requirements-font.txt
    python tool/update_roboto.py

Use --check to regenerate without writing and require the checked-in asset to
match byte-for-byte. Both modes are deterministic with those pinned packages.
"""

import argparse
import hashlib
import io
from pathlib import Path
import tempfile
from urllib.request import urlopen

from fontTools import subset
from fontTools.ttLib import TTFont
from fontTools.varLib import instancer


_ROOT = Path(__file__).resolve().parents[1]
_FONT_PATH = _ROOT / "fonts/Roboto-Variable.woff2"
_SOURCE_URL = (
    "https://raw.githubusercontent.com/google/fonts/"
    "6183fc0d26361f6ddfd6f6b7a736e1467c6d8a43/ofl/roboto/"
    "Roboto%5Bwdth,wght%5D.ttf"
)
_SOURCE_SHA256 = "d7598e12c5dbef095ff8272cfc55da0250bd07fbdecbac8a530b9b277872a134"

# Preserve the codepoint set of the Google Fonts Latin WOFF2 formerly bundled
# by the app, including its control-character entries.
_BASE_CODEPOINTS = {
    0,
    2,
    13,
    *range(32, 127),
    *range(160, 256),
    305,
    338,
    339,
    700,
    710,
    730,
    732,
    768,
    769,
    771,
    777,
    803,
    8194,
    8201,
    8203,
    8211,
    8212,
    8216,
    8217,
    8218,
    8220,
    8221,
    8222,
    8226,
    8230,
    8242,
    8243,
    8249,
    8250,
    8260,
    8364,
    8482,
    8722,
    65279,
    65533,
}
_EXTRA_CODEPOINTS = {
    0x0394,  # Greek capital delta: offset-axis unit prefix.
}


def _require(condition: bool, message: str) -> None:
    if not condition:
        raise RuntimeError(message)


def _sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _comment_end(source: str, index: int) -> int | None:
    """Return the first index after a comment at [index], or None."""
    if source.startswith("//", index):
        end = source.find("\n", index)
        return len(source) if end < 0 else end + 1
    if source.startswith("/*", index):
        end = source.find("*/", index + 2)
        _require(end >= 0, "unterminated block comment in Dart source")
        return end + 2
    return None


def _string_codepoints(source: str, index: int) -> tuple[set[int], int]:
    """Read the string starting at [index]; return its codepoints and end."""
    quote = source[index]
    delimiter = quote * 3 if source.startswith(quote * 3, index) else quote
    raw = index > 0 and source[index - 1] in "rR"
    codepoints = set()
    index += len(delimiter)
    while index < len(source):
        if source.startswith(delimiter, index):
            return codepoints, index + len(delimiter)
        if not raw and source[index] == "\\":
            if source.startswith("\\u{", index):
                end = source.find("}", index + 3)
                _require(end >= 0, "unterminated Unicode escape in Dart string")
                codepoints.add(int(source[index + 3 : end], 16))
                index = end + 1
            elif source.startswith("\\u", index):
                codepoints.add(int(source[index + 2 : index + 6], 16))
                index += 6
            else:
                index += 2
            continue
        if not raw and source.startswith("${", index):
            end = _interpolation_end(source, index + 2)
            codepoints.update(_source_codepoints(source[index + 2 : end]))
            index = end + 1
            continue
        codepoint = ord(source[index])
        if codepoint > 127:
            codepoints.add(codepoint)
        index += 1
    raise RuntimeError("unterminated string literal in Dart source")


def _interpolation_end(source: str, index: int) -> int:
    """Return the closing-brace index for a ${...} starting at [index]."""
    depth = 1
    while index < len(source):
        comment_end = _comment_end(source, index)
        if comment_end is not None:
            index = comment_end
            continue
        if source[index] in "'\"":
            _, index = _string_codepoints(source, index)
            continue
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return index
        index += 1
    raise RuntimeError("unterminated interpolation in Dart string")


def _source_codepoints(source: str) -> set[int]:
    """Return codepoints in Dart string literals, including interpolations.

    The scanner skips comments and code, decodes Unicode escapes, and recurses
    into ${...} expressions so quotes there do not end the outer string.
    """
    codepoints = set()
    index = 0
    while index < len(source):
        comment_end = _comment_end(source, index)
        if comment_end is not None:
            index = comment_end
            continue
        if source[index] in "'\"":
            found, index = _string_codepoints(source, index)
            codepoints.update(found)
            continue
        index += 1
    return codepoints


def _generate() -> bytes:
    with urlopen(_SOURCE_URL, timeout=60) as response:
        data = response.read()
    _require(_sha256(data) == _SOURCE_SHA256, "upstream Roboto SHA-256 mismatch")

    font = TTFont(io.BytesIO(data), recalcTimestamp=False)
    # The source font's width range is 75..100%; Google's Latin WOFF2 is at 100%.
    font = instancer.instantiateVariableFont(
        font, {"wdth": 100}, updateFontNames=True
    )
    # Round-trip after instancing: fontTools 4.68 retains a dangling gvar
    # lookup for Roboto's replacement glyph, which subsetting otherwise trips.
    compiled = io.BytesIO()
    font.save(compiled)
    font = TTFont(io.BytesIO(compiled.getvalue()), recalcTimestamp=False)

    # Keep default nameIDs (0-6) plus OFL license description (13) and URL (14).
    subsetter = subset.Subsetter(
        subset.Options(name_IDs=[0, 1, 2, 3, 4, 5, 6, 13, 14])
    )
    subsetter.populate(unicodes=sorted(_BASE_CODEPOINTS | _EXTRA_CODEPOINTS))
    subsetter.subset(font)

    name_ids = {record.nameID for record in font["name"].names}
    _require({0, 13, 14}.issubset(name_ids), "Roboto license nameIDs missing")

    cmap = font.getBestCmap()
    required = _BASE_CODEPOINTS | _EXTRA_CODEPOINTS
    _require(set(cmap) == required, "local Roboto subset has unexpected coverage")
    for path in sorted((_ROOT / "lib").rglob("*.dart")):
        used = _source_codepoints(path.read_text(encoding="utf-8"))
        missing = used - set(cmap)
        _require(
            not missing,
            f"{path.relative_to(_ROOT)} uses glyphs missing from Roboto: "
            f"{', '.join(f'U+{cp:04X}' for cp in sorted(missing))}",
        )
    axes = font["fvar"].axes
    _require(
        len(axes) == 1 and axes[0].axisTag == "wght"
        and (axes[0].minValue, axes[0].defaultValue, axes[0].maxValue)
        == (100.0, 400.0, 900.0),
        "unexpected Roboto font axes",
    )

    font.flavor = "woff2"
    output = io.BytesIO()
    font.save(output)
    return output.getvalue()


def _write_atomic(data: bytes) -> None:
    with tempfile.NamedTemporaryFile(
        dir=_FONT_PATH.parent, prefix="Roboto-", suffix=".tmp", delete=False
    ) as temporary:
        temporary.write(data)
        temporary_path = Path(temporary.name)
    temporary_path.replace(_FONT_PATH)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--check",
        action="store_true",
        help="compare generated bytes with the asset without modifying it",
    )
    args = parser.parse_args()

    generated = _generate()
    summary = f"{len(generated)} bytes, sha256 {_sha256(generated)}"
    if args.check:
        _require(
            _FONT_PATH.read_bytes() == generated,
            f"{_FONT_PATH} is stale; run `python tool/update_roboto.py` "
            f"(generated {summary})",
        )
        print(f"Font reproducibility check passed: {summary}")
        return

    if _FONT_PATH.exists() and _FONT_PATH.read_bytes() == generated:
        print(f"Font already up to date: {summary}")
        return
    _write_atomic(generated)
    print(f"Wrote {_FONT_PATH}: {summary}")


if __name__ == "__main__":
    main()
