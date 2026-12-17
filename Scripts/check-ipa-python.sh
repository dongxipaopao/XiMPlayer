#!/bin/bash
# Fails unless the tvOS IPA carries the Python runtime. The regular build-tvos workflow does not embed Python, so a package
# built by it hides every Python source (点播源 list loses them: canBrowse needs EmbeddedPythonHost.available). Run this on
# the IPA (or on the ipa-tvos-verify artifact's source) before any release; only build-tvos-python output may ship.
# Usage: Scripts/check-ipa-python.sh Yingxia-tvOS-unsigned.ipa
set -eu
ipa="${1:?usage: check-ipa-python.sh <ipa>}"
list="$(unzip -l "$ipa")"
framework=$(printf '%s\n' "$list" | grep -c 'Python.framework/Python$' || true)
host=$(printf '%s\n' "$list" | grep -c 'PythonHost' || true)
echo "Python.framework binaries: $framework, PythonHost entries: $host"
if [ "$framework" -lt 1 ] || [ "$host" -lt 1 ]; then
  echo "FAIL: this IPA has no Python runtime; Python sources will be missing. Build with build-tvos-python (reusing the runtime artifact), not build-tvos." >&2
  exit 1
fi
echo "OK: Python runtime present"
