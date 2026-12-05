#!/bin/sh
# platform: host-agnostic -- launches Thunderbird inside the app container
set -u

profile_root="$HOME/.thunderbird"
profile="$profile_root/porthole.default-esr"
seed=/usr/local/share/porthole/preset-assets/xulstore.json

# Porthole can create its keyring before the first Thunderbird launch.
# Only seed a new profile in the otherwise empty app data directory.
if [ -f "$seed" ] && [ -d "$profile_root" ] && [ ! -L "$profile_root" ] &&
   [ -z "$(find "$profile_root" -mindepth 1 -maxdepth 1 ! -name .keyrings -print -quit)" ]; then
    if mkdir -m 0700 "$profile" && install -m 0600 "$seed" "$profile/xulstore.json"; then
        touch "$profile/.porthole-profile"
    else
        echo "Thunderbird: could not set the default Compose toolbar" >&2
    fi
fi

# Gecko can choose a different installation-default profile without an explicit path.
# Select the directory only if this launcher created it.
if [ -f "$profile/.porthole-profile" ] && [ ! -L "$profile" ]; then
    exec thunderbird -profile "$profile" "$@"
fi
exec thunderbird "$@"
