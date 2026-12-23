#!/usr/bin/env python3
"""check_bundle_sources.py -- does the runtime bundle carry every path the chart loads?

Every bundle-loader initContainer `cp`s paths named as `"src" "<path>"` in the
templates from /bundle/<path>. bundle/Dockerfile decides what /bundle holds,
and it COPYs file by file or directory by directory. The two lists are written
by hand in different files, so they can drift apart.

Nothing else sees that drift. The render is correct, the image exists, and the
pins check passes. The first sign is every pod that loads the missing path
failing in Init with "can't stat". Measured: the three declaration intakes
(ADR-0050) on their first roll, because the Dockerfile never learned
declaration-intake.yaml.

A src passes when /bundle/<src> is a COPY destination, or lies under a
directory destination (one ending in "/").

A src that is not a literal is not checked as a path, and the output says so
with a count on every run. One form is read: (printf "<format>" ...). Its
folder (the format up to its first verb, cut back to a "/") must lie under a
directory destination; the file the value names is not checked here. Any
other form fails the check, because nothing here can say what it loads.
A format whose first verb sits inside a folder name (say a/b%s/c.yaml) is
held to the folder above it (a/) and no further.

The key and its value may be parted by any run of blanks, a line end
included: the templates are read as whole texts, not line by line.

Exit 0 when every src is covered; 1 with one line per uncovered src or per
src that cannot be read.
"""
from __future__ import annotations

import argparse
import pathlib
import re
import sys

HERE = pathlib.Path(__file__).resolve().parent
SRC_RE = re.compile(r'"src"\s+"([^"]+)"')
# The key and every blank after it, taken whole: what follows is then looked at
# once, so a second blank is never mistaken for the start of a value.
KEY_RE = re.compile(r'"src"(?:\s+|\Z)')
BUILT_RE = re.compile(r'\(\s*printf\s+"([^"]+)"')
COPY_RE = re.compile(r"^\s*COPY\s+(?:--\S+\s+)*\S+\s+(/bundle/\S*)\s*$")


def template_sources(templates: pathlib.Path) -> set[str]:
    out: set[str] = set()
    for f in sorted(templates.rglob("*")):
        if f.suffix in (".yaml", ".tpl") and f.is_file():
            out.update(SRC_RE.findall(f.read_text(encoding="utf-8")))
    return out


def built_sources(templates: pathlib.Path) -> tuple[dict[str, int], list[str]]:
    """Every src that is not a literal: {printf format: places}, and the ones in no form read here."""
    built: dict[str, int] = {}
    unread: list[str] = []
    for f in sorted(templates.rglob("*")):
        if f.suffix in (".yaml", ".tpl") and f.is_file():
            text = f.read_text(encoding="utf-8")
            for m in KEY_RE.finditer(text):
                if text.startswith('"', m.end()):
                    continue  # a literal: template_sources reads it
                b = BUILT_RE.match(text, m.end())
                if b:
                    built[b.group(1)] = built.get(b.group(1), 0) + 1
                else:
                    line = text.count("\n", 0, m.start()) + 1
                    rest = text[m.end():m.end() + 40].splitlines()
                    what = rest[0].strip() if rest else "(the file ends here)"
                    unread.append(f'{f.name}:{line}: "src" {what}')
    return built, unread


def built_folder(fmt: str) -> str:
    """The folder a printf format always names: up to its first verb, cut back to a "/"."""
    return fmt.split("%", 1)[0].rpartition("/")[0]


def copy_destinations(dockerfile: pathlib.Path) -> list[str]:
    return [m.group(1) for line in dockerfile.read_text(encoding="utf-8").splitlines()
            if (m := COPY_RE.match(line))]


def covered(src: str, dests: list[str]) -> bool:
    path = "/bundle/" + src.strip("/")
    for d in dests:
        if d.endswith("/"):
            if path == d.rstrip("/") or path.startswith(d):
                return True
        elif path == d:
            return True
    return False


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--dockerfile", type=pathlib.Path, default=HERE.parent / "bundle" / "Dockerfile")
    ap.add_argument("--templates", type=pathlib.Path, default=HERE.parent / "openddil-demo" / "templates")
    a = ap.parse_args()

    srcs = template_sources(a.templates)
    dests = copy_destinations(a.dockerfile)
    if not srcs or not dests:
        # An empty side would pass vacuously; a check that cannot fail is not one.
        print(f"FAIL: parsed {len(srcs)} template src path(s) and {len(dests)} COPY destination(s)")
        return 1
    missing = sorted(s for s in srcs if not covered(s, dests))
    for s in missing:
        print(f"MISSING: templates load {s!r} but {a.dockerfile.name} copies nothing to /bundle/{s}")
    built, unread = built_sources(a.templates)
    for u in unread:
        print(f"UNREADABLE: {u}: a src that is neither a literal nor (printf \"<format>\" ...)")
    folders = [d for d in dests if d.endswith("/")]
    for fmt in sorted(built):
        folder = built_folder(fmt)
        if not folder:
            unread.append(fmt)
            print(f"UNREADABLE: a src built from {fmt!r} names no folder before its first verb")
        elif not covered(folder, folders):
            missing.append(fmt)
            print(f"MISSING: templates build a src from {fmt!r} but {a.dockerfile.name} copies no folder to /bundle/{folder}/")
    if missing or unread:
        return 1
    print(f"OK: {len(srcs)} template src path(s) covered by {len(dests)} COPY destination(s)")
    if built:
        # Declared, never silent: these are loaded and not checked as paths.
        print(f"NOT CHECKED: {len(built)} src path(s) built from a value, in {sum(built.values())} place(s): "
              + ", ".join(repr(f) for f in sorted(built))
              + " -- the bundle copies the folder; the file the value names is not checked here")
    return 0


if __name__ == "__main__":
    sys.exit(main())
