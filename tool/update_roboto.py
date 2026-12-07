"""Regenerate fonts/Roboto-Variable.woff2 with the app's extra glyphs.

The base is the original Google Fonts Latin Roboto variable font. Google's
`text` subsetting endpoint adds EXTRA_CODEPOINTS while retaining the base
coverage; FontTools canonicalizes timestamps and recompresses the result.

Requires network access and the pinned packages in requirements-font.txt:

    python -m pip install -r tool/requirements-font.txt
    python tool/update_roboto.py

Use --check to regenerate without writing and require the checked-in asset to
match byte-for-byte. Both modes are deterministic with those pinned packages.
"""

import argparse
import hashlib
import io
import os
from pathlib import Path
import re
import tempfile
from urllib.parse import parse_qs, urlencode, urlparse
from urllib.request import Request, urlopen

from fontTools.ttLib import TTFont


_FONT_PATH = Path(__file__).resolve().parents[1] / "fonts/Roboto-Variable.woff2"
_BASE_URL = (
    "https://fonts.gstatic.com/s/roboto/v51/"
    "KFO7CnqEu92Fr1ME7kSn66aGLdTylUAMa3yUBA.woff2"
)
_BASE_SHA256 = "1404ca348bd75ef836f4dd8b6f2cc719458642d1237c368296b2fc652dca47dc"
_EXTRA_CODEPOINTS = {
    0x0394,  # Greek capital delta: offset-axis unit prefix.
}
_ROBOTO_CSS_VERSION = "v51"
_USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 (KHTML, like Gecko) "
    "Chrome/131.0.0.0 Safari/537.36"
)
_WOFF2_URL_PATTERN = re.compile(r"src: url\(([^)]+)\) format\('woff2'\)")


def _download(url: str) -> bytes:
    request = Request(url, headers={"User-Agent": _USER_AGENT})
    with urlopen(request, timeout=60) as response:
        return response.read()


def _load_woff2(data: bytes) -> TTFont:
    font = TTFont(io.BytesIO(data), recalcTimestamp=False)
    _require(font.flavor == "woff2", "expected a WOFF2 font")
    return font


def _require(condition: bool, message: str) -> None:
    if not condition:
        raise RuntimeError(message)


def _sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _weight_axis(font: TTFont) -> tuple[str, float, float, float]:
    axes = font["fvar"].axes
    _require(len(axes) == 1 and axes[0].axisTag == "wght", "unexpected axes")
    axis = axes[0]
    return axis.axisTag, axis.minValue, axis.defaultValue, axis.maxValue


def _custom_subset_url(codepoints: set[int]) -> str:
    # Include controls in the base cmap too: dropping them would make the new
    # asset differ from the original beyond the explicitly requested additions.
    text = "".join(chr(codepoint) for codepoint in sorted(codepoints))
    query = urlencode(
        {
            "family": "Roboto:wght@100..900",
            "text": text,
            "display": "swap",
        }
    )
    css = _download(f"https://fonts.googleapis.com/css2?{query}").decode("utf-8")
    urls = _WOFF2_URL_PATTERN.findall(css)
    _require(len(urls) == 1, f"expected one font in Google CSS, got {len(urls)}")
    version = parse_qs(urlparse(urls[0]).query).get("v")
    _require(
        version == [_ROBOTO_CSS_VERSION],
        f"Google served Roboto {version}, expected {_ROBOTO_CSS_VERSION}",
    )
    return urls[0]


def _glyph_description(glyf: object, glyph_name: str) -> tuple:
    glyph = glyf[glyph_name]
    if glyph.isComposite():
        # Adding a glyph renumbers component references, including Google's
        # generated `glyphNNNNN` names. Compare resolved shapes and transforms,
        # not table-local identities.
        return "composite", tuple(
            (
                tuple(
                    sorted(
                        (key, value)
                        for key, value in vars(component).items()
                        if key != "glyphName"
                    )
                ),
                _glyph_description(glyf, component.glyphName),
            )
            for component in glyph.components
        )
    if glyph.numberOfContours == 0:
        return ("empty",)
    return (
        "simple",
        tuple(glyph.coordinates),
        tuple(glyph.flags),
        tuple(glyph.endPtsOfContours),
    )


def _validate(base: TTFont, generated: TTFont, required: set[int]) -> None:
    base_cmap = base.getBestCmap()
    generated_cmap = generated.getBestCmap()
    _require(
        set(generated_cmap) == required,
        "generated cmap differs from base plus EXTRA_CODEPOINTS: "
        f"added={sorted(set(generated_cmap) - required)}, "
        f"removed={sorted(required - set(generated_cmap))}",
    )
    _require(
        len(generated.getGlyphOrder())
        == len(base.getGlyphOrder()) + len(_EXTRA_CODEPOINTS),
        "unexpected generated glyph count",
    )
    _require(
        _weight_axis(generated) == ("wght", 100.0, 400.0, 900.0),
        "generated weight axis differs",
    )
    _require(
        generated["head"].unitsPerEm == base["head"].unitsPerEm,
        "generated units/em differs",
    )

    # Cmap identity alone would not catch an upstream substitution that keeps
    # character coverage but changes existing shapes or advances.
    for codepoint, base_glyph in base_cmap.items():
        generated_glyph = generated_cmap[codepoint]
        _require(
            base["hmtx"][base_glyph] == generated["hmtx"][generated_glyph],
            f"metrics changed for U+{codepoint:04X}",
        )
        _require(
            _glyph_description(base["glyf"], base_glyph)
            == _glyph_description(generated["glyf"], generated_glyph),
            f"outline changed for U+{codepoint:04X}",
        )


def _generate() -> bytes:
    base_data = _download(_BASE_URL)
    _require(
        _sha256(base_data) == _BASE_SHA256,
        "base font hash mismatch; review the upstream font and update the pin",
    )
    base = _load_woff2(base_data)
    required = set(base.getBestCmap()) | _EXTRA_CODEPOINTS
    generated = _load_woff2(_download(_custom_subset_url(required)))
    _validate(base, generated, required)

    # Google's custom-subsetting service can stamp each generation separately.
    # These timestamps have no typographic meaning; inheriting the base values
    # makes repeated output byte-identical.
    generated["head"].created = base["head"].created
    generated["head"].modified = base["head"].modified
    generated.flavor = "woff2"
    output = io.BytesIO()
    generated.save(output)
    return output.getvalue()


def _write_atomic(data: bytes) -> None:
    temporary_name = None
    try:
        with tempfile.NamedTemporaryFile(
            dir=_FONT_PATH.parent, prefix="Roboto-", suffix=".tmp", delete=False
        ) as temporary:
            temporary.write(data)
            temporary_name = temporary.name
        os.replace(temporary_name, _FONT_PATH)
    finally:
        if temporary_name is not None and os.path.exists(temporary_name):
            os.unlink(temporary_name)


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
        actual = _FONT_PATH.read_bytes()
        _require(
            actual == generated,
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
