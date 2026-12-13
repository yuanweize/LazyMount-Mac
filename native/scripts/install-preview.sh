#!/usr/bin/env bash
# Install or archive the local app independently from its LaunchAgent.
set -euo pipefail
umask 077
if [[ "$(uname -s)" != Darwin || "$(id -u)" == 0 ]]; then
    echo 'Run as the macOS login user.' >&2
    exit 1
fi
project="$(cd "$(dirname "$0")/.." && pwd)"
applications="$HOME/Applications"
target="$applications/LazyMount.app"
source_app="$project/.build/preview/LazyMount.app"
bundle_id='org.lazymount.native.preview'
mode="${1:-install}"
matches_bundle() {
    [[ -d "$1" && ! -L "$1" ]] &&
        [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$1/Contents/Info.plist")" == "$bundle_id" ]]
}
case "$mode" in
    install|uninstall) ;;
    *) echo 'Usage: install-preview.sh install|uninstall' >&2; exit 64 ;;
esac
mkdir -p "$applications"
if [[ -L "$applications" || ! -O "$applications" ]]; then
    echo 'Applications directory must be owned and cannot be a symbolic link.' >&2
    exit 1
fi
if [[ -e "$target" || -L "$target" ]]; then
    if ! matches_bundle "$target"; then
        echo 'A different application already uses this name.' >&2
        exit 1
    fi
    if pgrep -f '/LazyMount[.]app/Contents/MacOS/lazymount-(menu|runtime)' >/dev/null; then
        echo 'Stop the installed native runtime and quit the app before replacing its bundle.' >&2
        exit 1
    fi
fi
stash="$(mktemp -d "$applications/.lazymount-XXXXXX")"
previous="$stash/Previous.app"
if [[ "$mode" == uninstall ]]; then
    if [[ -d "$target" ]]; then
        mv "$target" "$previous"
        printf 'Archived app for rollback: %s\n' "$previous"
    else
        rmdir "$stash"
    fi
    exit 0
fi
if ! matches_bundle "$source_app"; then
    echo 'Build the local app bundle first.' >&2
    rmdir "$stash"
    exit 1
fi
staged="$stash/Staged.app"
/usr/bin/ditto "$source_app" "$staged"
/usr/bin/codesign --verify --strict "$staged"
if [[ -d "$target" ]]; then mv "$target" "$previous"; fi
if ! mv "$staged" "$target"; then
    if [[ -d "$previous" && ! -e "$target" ]]; then mv "$previous" "$target"; fi
    exit 1
fi
if [[ -d "$previous" ]]; then printf 'Rollback bundle: %s\n' "$previous"; else rmdir "$stash"; fi
printf 'Installed app: %s\n' "$target"
