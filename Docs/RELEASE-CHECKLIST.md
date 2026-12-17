# tvOS release checklist (this fork)

1. Build the package with the **build-tvos-python** workflow (reuse the runtime artifact for dependencies). The regular
   **build-tvos** workflow does not embed Python: its IPA hides every Python source in the sources list (canBrowse requires
   `EmbeddedPythonHost.available`). Use build-tvos only for compile checks.
2. Run `Scripts/check-ipa-python.sh <ipa>`; it must print `OK`. Also read `ipa-tvos-verify.txt`: the source commit must be the
   commit you mean to ship, and the version/build must match `project.yml`.
3. Ship only when the fixes accepted for this round are verified. Separate code/compile, simulator and device evidence in
   the notes; anything not reproduced or not run on a device is listed as unverified, not as fixed.
