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


def _source_codepoints(source: str) -> set[int]:
    """Return codepoints in Dart string literals, ignoring comments and code.

    This recognizes single/triple-quoted and raw strings, so URL delimiters in
    strings are not mistaken for comments and arrows in documentation are not
    mistaken for required font characters.
    """
    codepoints = set()
    index = 0
    while index < len(source):
        if source.startswith("//", index):
            end = source.find("\n", index)
            if end < 0:
                break
            index = end + 1
            continue
        if source.startswith("/*", index):
            end = source.find("*/", index + 2)
            _require(end >= 0, "unterminated block comment in Dart source")
            index = end + 2
            continue
        quote = source[index]
        if quote not in "'\"":
            index += 1
            continue
        delimiter = quote * 3 if source.startswith(quote * 3, index) else quote
        raw = index > 0 and source[index - 1] in "rR"
        index += len(delimiter)
        while index < len(source):
            if source.startswith(delimiter, index):
                index += len(delimiter)
                break
            if not raw and source[index] == "\\":
                index += 2
                continue
            codepoint = ord(source[index])
            if codepoint > 127:
                codepoints.add(codepoint)
            index += 1
        else:
            raise RuntimeError("unterminated string literal in Dart source")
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

    subsetter = subset.Subsetter()
    subsetter.populate(unicodes=sorted(_BASE_CODEPOINTS | _EXTRA_CODEPOINTS))
    subsetter.subset(font)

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
