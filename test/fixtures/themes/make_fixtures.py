#!/usr/bin/env python3
"""Regenerate the theme packages that test_theme.bats installs.

The tests cannot build these themselves: the test images do not have `zip`
(and not all of them have python). Run this script after changing a fixture.
The timestamps are fixed, so that the files only change when their content does.
"""
import base64
import os
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
DATE = (2020, 1, 1, 0, 0, 0)

# A 1x1 transparent PNG
PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
)

CONF = """id=midnight-demo
name=Midnight Demo
version=1.0.0
author=Pi-hole community
license=EUPL-1.2
base=dark
css=theme.css
"""

CSS = """/* Midnight Demo: a dark theme with its own chart palette */
:root {
  --ph-main: #7c4dff;
  --allowed-color: #26a69a;
  --blocked-color: #ef5350;
  --cached-color: #42a5f5;
  --other-color: #ffca28;
  --chart-1: #7c4dff;
  --chart-2: #26a69a;
  --chart-3: #ef5350;
  --chart-4: #42a5f5;
  --chart-5: #ffca28;
  --chart-6: #ab47bc;
  --chart-7: #66bb6a;
  --chart-8: #ff7043;
  --chart-9: #26c6da;
  --chart-10: #d4e157;
  --chart-11: #ec407a;
  --chart-12: #8d6e63;
  --chart-13: #78909c;
  --chart-14: #5c6bc0;
  --chart-15: #9ccc65;
  --chart-16: #bdbdbd;
}
body {
  background-image: url(pattern.png);
}
"""


def write(name, entries):
    """entries: list of (name, bytes) or (name, bytes, external_attr)"""
    with zipfile.ZipFile(os.path.join(HERE, name), "w", zipfile.ZIP_DEFLATED) as z:
        for entry in entries:
            info = zipfile.ZipInfo(entry[0], DATE)
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = entry[2] if len(entry) > 2 else (0o100644 << 16)
            z.writestr(info, entry[1])


write("midnight-demo.zip", [
    ("theme.conf", CONF.encode()),
    ("theme.css", CSS.encode()),
    ("pattern.png", PNG),
])

# An entry that tries to leave the directory it is unpacked to
write("traversal.zip", [
    ("theme.conf", CONF.encode()),
    ("theme.css", CSS.encode()),
    ("pattern.png", PNG),
    ("../escaped.css", b"body{}"),
])

# theme.css is a symbolic link to a file of the system
write("symlink.zip", [
    ("theme.conf", CONF.encode()),
    ("theme.css", b"/etc/passwd", 0o120777 << 16),
    ("pattern.png", PNG),
])

# A stylesheet that would make the browser fetch something from another host
write("external-css.zip", [
    ("theme.conf", CONF.encode()),
    ("theme.css", b"@import url(https://tracker.example/x.css);\nbody{}\n"),
    ("pattern.png", PNG),
])
