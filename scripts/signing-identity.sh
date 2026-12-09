# Sourced by package-app.sh and package-dmg.sh. Sets SIGNING_IDENTITY, in this order:
#   1. CODESIGN_IDENTITY, if set ("-" signs ad-hoc).
#   2. "OpenScribe Signing", the project's self-signed certificate (see docs/UPDATES.md, "Code signing").
#      It is untrusted by design, so `security find-identity -v` hides it; it is matched without -v.
#   3. The first valid code-signing identity in the Keychain.
# A stable identity keeps the designated requirement the same from build to build, so macOS keeps
# Accessibility, Microphone and Screen Recording grants across updates. Ad-hoc signatures do not.
SIGNING_IDENTITY="${CODESIGN_IDENTITY:-}"
# The certificate lives in its own keychain so codesign never shows a Keychain dialog. Extra keychains
# lock at restart; unlock it with its password file (both in ~/.openscribe-release, chmod 600).
SIGNING_KEYCHAIN="${OPENSCRIBE_SIGNING_KEYCHAIN:-$HOME/.openscribe-release/openscribe-signing.keychain-db}"
if [[ -z "$SIGNING_IDENTITY" && -f "$SIGNING_KEYCHAIN" && -f "${SIGNING_KEYCHAIN%-db}.password" ]]; then
    security unlock-keychain -p "$(<"${SIGNING_KEYCHAIN%-db}.password")" "$SIGNING_KEYCHAIN"
fi
if [[ -z "$SIGNING_IDENTITY" ]] && security find-identity -p codesigning | grep -q '"OpenScribe Signing"'; then
    SIGNING_IDENTITY="OpenScribe Signing"
fi
if [[ -z "$SIGNING_IDENTITY" ]]; then
    SIGNING_IDENTITY="$(security find-identity -v -p codesigning | /usr/bin/awk 'match($0, /"[^"]+"/) { print substr($0, RSTART + 1, RLENGTH - 2); exit }')"
fi
if [[ -z "$SIGNING_IDENTITY" ]]; then
    print -u2 "No code-signing identity found. Restore \"OpenScribe Signing\" (docs/UPDATES.md) or set CODESIGN_IDENTITY."
    exit 1
fi
