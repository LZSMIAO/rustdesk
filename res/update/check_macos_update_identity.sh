#!/bin/sh
# Compare the identities that macOS uses to carry privacy grants across updates.
set -eu

if [ "$#" -ne 2 ]; then
    echo 'Usage: check_macos_update_identity.sh INSTALLED.app UPDATE.app' >&2
    exit 2
fi

requirement() {
    /usr/bin/codesign --display -r- "$1" 2>/dev/null |
        /usr/bin/sed -En 's/^(# )?designated => (.+)$/\2/p'
}

/usr/bin/codesign --verify --deep --strict "$1"
/usr/bin/codesign --verify --deep --strict "$2"
installed_requirement=$(requirement "$1")
update_requirement=$(requirement "$2")
if [ -z "$installed_requirement" ] || [ -z "$update_requirement" ]; then
    echo 'Cannot read the signing identity used for Screen Recording.' >&2
    exit 1
fi

# An implicit ad hoc requirement refers to the host slice of a universal app.
# Identical requirements already passed each bundle's own signature check above.
if [ "$installed_requirement" != "$update_requirement" ]; then
    if ! /usr/bin/codesign --verify -R "=$installed_requirement" "$2" ||
       ! /usr/bin/codesign --verify -R "=$update_requirement" "$1"; then
        echo 'Update stopped before replacement: the signing identities are incompatible with the existing Screen Recording grant.' >&2
        exit 1
    fi
fi
