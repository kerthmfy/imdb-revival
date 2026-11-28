#!/usr/bin/env python3
"""Build the app-config payloads the tweak serves at the app-config URL.

The app reads its home layout from the app config, not from the homepage
response:

    http://ios-app-config.media-imdb.com/3.4.2/ipad.json.gz
    -> data.home_page.sections

That URL is logged today as a pass-through, so serving it is the one way to add
a widget to the home screen. The file it serves is plain JSON even though the URL
ends in .gz (the archived copy is ASCII, not gzip).

Two outputs, deliberately separate:

  app-config-ipad.json             the upstream file unchanged. Serving it must
                                   change nothing on screen; that is the rollback
                                   test, run before the widget is added.
  app-config-ipad.comingsoon.json  the same file plus one section naming
                                   IMComingSoonWidget as `cs`.

The widget is named `cs`, not `hm_cs_1`: metrics tags are a page prefix plus the
widget name plus an optional cell index (`tt_pstr`, `hm_inth_1`), so `hm_cs_1..5`
are the cells of a widget called `cs`.

Usage: ./build-app-config.py
"""

import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "fixtures", "ios-app-config", "3.4.2", "ipad.json")
OUT_PLAIN = os.path.join(HERE, "fixtures", "app-config-ipad.json")
OUT_CS = os.path.join(HERE, "fixtures", "app-config-ipad.comingsoon.json")

COMING_SOON_SECTION = {
    "type": "section",
    "borderTop": {"style": "gradientSolid"},
    "items": [{"type": "widget", "class": "IMComingSoonWidget", "name": "cs"}],
}


def main():
    with open(SRC, "rb") as f:
        raw = f.read()
    doc = json.loads(raw)

    # 1. The upstream copy, byte for byte. A re-serialised file would also be
    #    "the same config", but this one has to prove the route alone is inert.
    with open(OUT_PLAIN, "wb") as f:
        f.write(raw)

    sections = doc["data"]["home_page"]["sections"]
    names = [
        w.get("name")
        for s in sections
        for w in s.get("items", [])
        if isinstance(w, dict) and w.get("type") == "widget"
    ]
    if "inth" not in names:
        sys.exit("no inth section in %s (found %r)" % (SRC, names))
    if "cs" in names:
        sys.exit("a cs widget is already in %s" % SRC)

    # After the inth section, per the brief.
    at = len(sections)
    for i, s in enumerate(sections):
        if any(isinstance(w, dict) and w.get("name") == "inth" for w in s.get("items", [])):
            at = i + 1
            break
    sections.insert(at, COMING_SOON_SECTION)

    with open(OUT_CS, "w") as f:
        json.dump(doc, f, separators=(",", ":"))

    print("plain:      %s (%d bytes)" % (OUT_PLAIN, len(raw)))
    print("comingsoon: %s (%d bytes)" % (OUT_CS, os.path.getsize(OUT_CS)))
    print("sections:   %s -> %s" % (names, names[:at] + ["cs"] + names[at:]))


if __name__ == "__main__":
    main()
