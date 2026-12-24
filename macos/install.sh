#!/bin/bash
set -eu
cd "$(dirname "$0")"
# macOS ties privacy permissions to the signature, and an ad hoc one changes with every build.
if [[ -z "${SIGN_IDENTITY:-}" ]] && security find-certificate -c "TailRemote Local Signing" >/dev/null 2>&1; then
    export SIGN_IDENTITY="TailRemote Local Signing"
fi
./build.sh
app="$HOME/Applications/TailRemote.app"
mkdir -p "$HOME/Applications"
if [[ -e "$app" ]] && [[ "$(defaults read "$app/Contents/Info" CFBundleIdentifier)" != com.reddawn.tailremote ]]; then
    echo "Another app occupies $app." >&2
    exit 1
fi
rsync -a --delete .build/TailRemote.app/ "$app/"
codesign --verify --deep --strict "$app"

cli_target="$app/Contents/MacOS/TailRemote"
if [[ -d /opt/homebrew/bin && -w /opt/homebrew/bin ]]; then
    ln -sf "$cli_target" /opt/homebrew/bin/tailremote
    printf 'Installed %s (CLI: /opt/homebrew/bin/tailremote)\n' "$app"
else
    mkdir -p "$HOME/.local/bin"
    ln -sf "$cli_target" "$HOME/.local/bin/tailremote"
    printf 'Installed %s (CLI: %s/.local/bin/tailremote)\n' "$app" "$HOME"
fi
