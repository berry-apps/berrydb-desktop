#!/usr/bin/env python3
"""Builds the website's self-hosted fonts from each font's own upstream release.

The pages used to load Inter, JetBrains Mono and Plus Jakarta Sans from
fonts.googleapis.com. That stylesheet differs per browser, so it cannot carry a
Subresource Integrity hash, and every page view sent the visitor's address to a
third party. The fonts are now served from public/fonts/.

Each source file is downloaded from the font project's GitHub repository at a
release tag and must match both the git blob id that tag records (the id GitHub
reports for the file at that tag) and the sha256 pinned below, so a changed
upstream file stops the build instead of reaching the site.

The upstream files are 180-350 KB each, against 10-50 KB for the subset a
visitor actually downloads from Google Fonts. To keep the download close to
that, every font is split into the same unicode-range subsets the Google Fonts css2
API serves for these families (ranges copied from its response on 2026-12-20).
A browser fetches only the subsets whose characters a page uses. Inter's
optical-size axis is fixed at 14, its default, as Google Fonts serves it when
a request names no "opsz", so headings render with the same letterforms as
before.

The subsets keep fontTools' default OpenType features (kerning, marks,
standard ligatures, contextual alternates, localized forms, fractions) plus
every feature a CSS font-variant-* property can switch on, such as tabular
figures, which the pages use. Character variants and stylistic sets, reachable
only through font-feature-settings, which the pages do not use, are dropped:
keeping every feature made the Latin subsets a fifth larger.

The fonts are licensed under the SIL Open Font License 1.1 with no Reserved
Font Name, so subsetting needs no rename. Each family's licence file is copied
next to its fonts, and the name table, which carries the copyright and licence
notices, is kept whole.

Usage (the tools are pinned by hash in requirements-fonts.txt):
    python3 -m venv "$VENV"
    "$VENV/bin/pip" install --require-hashes --no-deps -r webapp/deploy/requirements-fonts.txt
    "$VENV/bin/python" -I webapp/deploy/build-fonts.py
Then run build-assets.mjs, which compiles fonts.css into the stylesheet, and
test-third-party-assets.sh, and commit public/fonts/, public/css/, the pages,
fonts.css and third-party-assets.tsv. The output is reproducible: rerunning
with the same tools leaves the tree unchanged. The Latin subsets come out about
a fifth larger than the ones Google Fonts serves. Neither hinting nor the
extra features explain it (each adds under 2% to JetBrains Mono's, measured
with pyftsubset); Google serves its own builds of these families, such as
JetBrains Mono 2.211, with fewer glyphs. Google's build of Plus Jakarta Sans
also has a taller ascender (1038 against the release's 972 units), so an
element whose height comes from that font's line box, such as an inline span
in a heading, is up to 3 px shorter; every other position, size and colour on
the three pages matched in a layout comparison in headless Chrome.
"""

import hashlib
import shutil
import sys
import tempfile
import urllib.parse
import urllib.request
from pathlib import Path

from fontTools import subset, version as fonttools_version
from fontTools.ttLib import TTFont
from fontTools.varLib import instancer

DEPLOY_DIR = Path(__file__).resolve().parent
WEBAPP_DIR = DEPLOY_DIR.parent
FONTS_DIR = WEBAPP_DIR / "public" / "fonts"
FONTS_CSS = DEPLOY_DIR / "fonts.css"
MANIFEST = DEPLOY_DIR / "third-party-assets.tsv"

SUBSET_RANGES = {
    "cyrillic-ext": "U+0460-052F, U+1C80-1C8A, U+20B4, U+2DE0-2DFF, U+A640-A69F, U+FE2E-FE2F",
    "cyrillic": "U+0301, U+0400-045F, U+0490-0491, U+04B0-04B1, U+2116",
    "greek-ext": "U+1F00-1FFF",
    "greek": "U+0370-0377, U+037A-037F, U+0384-038A, U+038C, U+038E-03A1, U+03A3-03FF",
    "vietnamese": "U+0102-0103, U+0110-0111, U+0128-0129, U+0168-0169, U+01A0-01A1, U+01AF-01B0, "
    "U+0300-0301, U+0303-0304, U+0308-0309, U+0323, U+0329, U+1EA0-1EF9, U+20AB",
    "latin-ext": "U+0100-02BA, U+02BD-02C5, U+02C7-02CC, U+02CE-02D7, U+02DD-02FF, U+0304, U+0308, "
    "U+0329, U+1D00-1DBF, U+1E00-1E9F, U+1EF2-1EFF, U+2020, U+20A0-20AB, U+20AD-20C4, U+2113, "
    "U+2C60-2C7F, U+A720-A7FF",
    "latin": "U+0000-00FF, U+0131, U+0152-0153, U+02BB-02BC, U+02C6, U+02DA, U+02DC, U+0304, U+0308, "
    "U+0329, U+2000-206F, U+20AC, U+2122, U+2191, U+2193, U+2212, U+2215, U+FEFF, U+FFFD",
}

# Features that font-variant-ligatures, -caps, -position and -numeric map to
# (CSS Fonts Module Level 4, section 6).
CSS_VARIANT_FEATURES = {
    "liga", "clig", "dlig", "hlig", "calt",
    "smcp", "c2sc", "pcap", "c2pc", "unic", "titl",
    "sups", "subs",
    "lnum", "onum", "pnum", "tnum", "frac", "afrc", "ordn", "zero",
}

# weights: the range the pages requested from Google Fonts, declared as one
# variable face. subsets: the ones Google Fonts serves for the family, in the
# order it lists them; later @font-face rules win where ranges overlap.
FAMILIES = [
    {
        "family": "Inter",
        "slug": "inter",
        "version": "4.1",
        "repo": "rsms/inter",
        "tag": "v4.1",
        "font": ("docs/font-files/InterVariable.woff2",
                 "5a8d3e72ad7ffb62af3b146e1b1f54ab5813a212",
                 "693b77d4f32ee9b8bfc995589b5fad5e99adf2832738661f5402f9978429a8e3"),
        "licence": ("LICENSE.txt",
                    "9b2ca37b3ffc77391d8b2ebef4a974ef32bf46ea",
                    "262481e844521b326f5ecd053e59b98c8b2da78c8ee1bdbb6e8174305e54935a"),
        "pin_axes": {"opsz": 14},
        "weights": (400, 800),
        "subsets": ["cyrillic-ext", "cyrillic", "greek-ext", "greek", "vietnamese", "latin-ext", "latin"],
    },
    {
        "family": "JetBrains Mono",
        "slug": "jetbrains-mono",
        "version": "2.304",
        "repo": "JetBrains/JetBrainsMono",
        "tag": "v2.304",
        "font": ("fonts/variable/JetBrainsMono[wght].ttf",
                 "b60e77f5dbf5505436c1904cb7a9ac4111ee76d0",
                 "662a196d58f1183bf2d77428b6d5283fe3f45161ab021bea4036bc98e5cac016"),
        "licence": ("OFL.txt",
                    "8bee4148c1d54dbf5dae6d6c117fc80414266abb",
                    "30f0c136e3c88e422d0791acd97238870f9054a9729bc34cf2ff0d4ed8cac4ad"),
        "pin_axes": {},
        "weights": (400, 700),
        "subsets": ["cyrillic-ext", "cyrillic", "greek", "vietnamese", "latin-ext", "latin"],
    },
    {
        "family": "Plus Jakarta Sans",
        "slug": "plus-jakarta-sans",
        "version": "2.7.1",
        "repo": "tokotype/PlusJakartaSans",
        "tag": "2.7.1",
        "font": ("fonts/variable/PlusJakartaSans[wght].ttf",
                 "8aef312b5a9daed33ef0632e513563ff394fe1d4",
                 "3c9102733d96af218ea12aab89fd2c04a6d3c2bee9acf37057fc9b29139b451b"),
        "licence": ("OFL.txt",
                    "ea69b0ca12a02556c436680ea0a159efb7a748fa",
                    "995c7199cab65954f545996326755daee7b63cc6b42b06c13da1f9502ab08a99"),
        "pin_axes": {},
        "weights": (600, 800),
        "subsets": ["cyrillic-ext", "vietnamese", "latin-ext", "latin"],
    },
]


def git_blob_id(data):
    return hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest()


def sha256_file(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def fetch_verified(repo, tag, path, blob_id, sha256, dest_dir):
    url = "https://raw.githubusercontent.com/%s/%s/%s" % (repo, tag, urllib.parse.quote(path))
    with urllib.request.urlopen(url, timeout=60) as response:
        data = response.read()
    if git_blob_id(data) != blob_id:
        sys.exit("%s: git blob %s, expected %s" % (url, git_blob_id(data), blob_id))
    if hashlib.sha256(data).hexdigest() != sha256:
        sys.exit("%s: sha256 %s, expected %s" % (url, hashlib.sha256(data).hexdigest(), sha256))
    out = dest_dir / Path(path).name
    out.write_bytes(data)
    return url, out


def parse_unicode_range(text):
    codepoints = set()
    for part in text.split(","):
        part = part.strip()[2:]
        start, _, end = part.partition("-")
        codepoints.update(range(int(start, 16), int(end or start, 16) + 1))
    return codepoints


def pin_axes(source, axes, dest_dir):
    """Writes the source with the given axes fixed, as a separate file that
    build_subset reads back, because fontTools 4.69.1 cannot subset the
    instancer result while it is still in memory. After a partial instance
    (Inter keeps its wght axis), gvar.variations has no entry for '.notdef',
    and with notdef_outline=True the subsetter's gvar.subset_glyphs looks it
    up and raises KeyError '.notdef'. Saving and reopening the font gives
    every glyph an entry. Minimal reproduction with InterVariable.woff2 from
    the v4.1 tag:

        font = instancer.instantiateVariableFont(TTFont(path), {"opsz": 14})
        options = subset.Options(notdef_outline=True)
        subsetter = subset.Subsetter(options)
        subsetter.populate(unicodes=range(0x20, 0x7F))
        subsetter.subset(font)  # KeyError: '.notdef'

    No fontTools issue reports this yet (fonttools/fonttools searched on
    2026-12-20). Remove the save-and-reopen, and subset the instancer result
    directly, once a fontTools release passes that reproduction."""
    font = TTFont(source, recalcTimestamp=False)
    font = instancer.instantiateVariableFont(font, axes, updateFontNames=False)
    font.recalcTimestamp = False
    out = dest_dir / ("pinned-" + source.with_suffix(".ttf").name)
    font.flavor = None
    font.save(str(out))
    return out


def build_subset(source, codepoints, out_path):
    # recalcTimestamp=False keeps head.modified from the source, so a rebuild
    # produces the same bytes.
    font = TTFont(source, recalcTimestamp=False)
    options = subset.Options()
    options.flavor = "woff2"
    options.layout_features = sorted(set(options.layout_features) | CSS_VARIANT_FEATURES)
    options.name_IDs = ["*"]
    options.name_languages = ["*"]
    options.name_legacy = True
    options.notdef_outline = True
    subsetter = subset.Subsetter(options)
    subsetter.populate(unicodes=sorted(codepoints))
    subsetter.subset(font)
    subset.save_font(font, str(out_path), options)


def manifest_rows(prefix):
    if not MANIFEST.exists():
        return []
    return [line for line in MANIFEST.read_text().splitlines()
            if line and not line.startswith("#") and not line.startswith(prefix)]


def write_manifest(rows, owned_prefix):
    header = [
        "# Every third-party file the website serves, with where it came from.",
        "# test-third-party-assets.sh fails when a file's sha256 differs from this",
        "# record, or when a file under public/vendor/ or public/fonts/ is missing",
        "# from it. Rows are written by build-assets.mjs and build-fonts.py.",
        "# path\tsha256\tcomponent\tversion\tlicence\tsource\tverified",
    ]
    kept = manifest_rows(owned_prefix)
    MANIFEST.write_text("\n".join(header + sorted(kept + rows)) + "\n")


def main():
    if FONTS_DIR.exists():
        shutil.rmtree(FONTS_DIR)
    rules = []
    rows = []
    with tempfile.TemporaryDirectory() as tmp:
        for spec in FAMILIES:
            download_dir = Path(tempfile.mkdtemp(dir=tmp))
            path, blob_id, sha = spec["font"]
            url, source = fetch_verified(spec["repo"], spec["tag"], path, blob_id, sha, download_dir)
            lpath, lblob, lsha = spec["licence"]
            lurl, licence = fetch_verified(spec["repo"], spec["tag"], lpath, lblob, lsha, download_dir)

            out_dir = FONTS_DIR / ("%s-%s" % (spec["slug"], spec["version"]))
            out_dir.mkdir(parents=True)
            licence_out = out_dir / licence.name
            shutil.copyfile(licence, licence_out)
            rows.append("\t".join([
                licence_out.relative_to(WEBAPP_DIR).as_posix(), sha256_file(licence_out),
                spec["family"], spec["version"], "OFL-1.1", lurl,
                "git blob %s at tag %s; sha256 %s" % (lblob, spec["tag"], lsha),
            ]))

            if spec["pin_axes"]:
                source = pin_axes(source, spec["pin_axes"], download_dir)
            cmap = TTFont(source, lazy=True).getBestCmap()
            for name in spec["subsets"]:
                codepoints = parse_unicode_range(SUBSET_RANGES[name])
                if not codepoints & set(cmap):
                    sys.exit("%s has no glyph in the %s subset" % (spec["family"], name))
                # The name carries the file's own hash: nginx caches woff2 as
                # immutable, and a new fontTools release or subsetting option
                # changes the bytes without changing the font version.
                built = download_dir / ("%s-%s.woff2" % (spec["slug"], name))
                build_subset(source, codepoints, built)
                out_path = out_dir / ("%s-%s.%s.woff2" % (spec["slug"], name, sha256_file(built)[:16]))
                shutil.move(str(built), str(out_path))
                rel = out_path.relative_to(WEBAPP_DIR).as_posix()
                pinned = "".join("; %s pinned at %s" % kv for kv in spec["pin_axes"].items())
                rows.append("\t".join([
                    rel, sha256_file(out_path), spec["family"], spec["version"], "OFL-1.1", url,
                    "git blob %s at tag %s; sha256 %s; %s subset made with fontTools %s%s"
                    % (blob_id, spec["tag"], sha, name, fonttools_version, pinned),
                ]))
                rules.append(
                    "@font-face {\n"
                    "  font-family: '%s';\n"
                    "  font-style: normal;\n"
                    "  font-weight: %d %d;\n"
                    "  font-display: swap;\n"
                    "  src: url(../fonts/%s/%s) format('woff2');\n"
                    "  unicode-range: %s;\n"
                    "}\n" % (spec["family"], spec["weights"][0], spec["weights"][1],
                             out_dir.name, out_path.name, SUBSET_RANGES[name]))
                print("%-48s %7d bytes" % (rel, out_path.stat().st_size))

    FONTS_CSS.write_text(
        "/* Written by build-fonts.py; build-assets.mjs places it at the top of the\n"
        "   compiled stylesheet, whose url()s resolve from public/css/. */\n\n"
        + "\n".join(rules))
    write_manifest(rows, "public/fonts/")


if __name__ == "__main__":
    main()
