#!/usr/bin/env python3
"""Verify the embedded modern Top Shelf extension in the built or extracted tvOS app."""

import plistlib
import re
import sys
from pathlib import Path


def require(condition, message):
    if not condition:
        raise SystemExit(f"Top Shelf: {message}")


app = Path(sys.argv[1])
extension = app / "PlugIns" / "XiMPlayer-TopShelf-tvOS.appex"
require(app.suffix == ".app" and extension.is_dir(), f"not embedded in {app}")
with (extension / "Info.plist").open("rb") as file:
    info = plistlib.load(file)
with (app / "Info.plist").open("rb") as file:
    host = plistlib.load(file)
registration = info.get("NSExtension")
require(isinstance(registration, dict), "NSExtension dictionary is missing")
require(registration.get("NSExtensionPointIdentifier") == "com.apple.tv-top-shelf",
        "wrong Top Shelf extension point")
principal = registration.get("NSExtensionPrincipalClass", "")
require(re.fullmatch(r"[A-Za-z_]\w*\.TopShelfProvider", principal),
        "NSExtensionPrincipalClass must contain the expanded Swift module and TopShelfProvider")
require(info.get("CFBundlePackageType") == "XPC!", "bundle is not an app extension")
require(info.get("CFBundleIdentifier") == host["CFBundleIdentifier"] + ".TopShelf",
        "extension identifier does not match its containing app")
for key in ("CFBundleShortVersionString", "CFBundleVersion"):
    require(info.get(key) == host[key], f"{key} does not match its containing app")
executable = info.get("CFBundleExecutable")
require(executable and (extension / executable).is_file(), "declared executable is missing")
print(f"Top Shelf: embedded {extension.name}; com.apple.tv-top-shelf; {principal}")
