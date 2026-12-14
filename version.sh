#!/bin/bash
# Single source of the app version: the latest release tag (vX.Y.Z).
#
# Sourced by build_gui.sh and build_driver.sh. Sets:
#   APP_VERSION           X.Y.Z from the newest vX.Y.Z tag reachable from HEAD
#   APP_BUILD             number of commits on HEAD (always increases)
#   APP_COMMIT            short commit hash
#   APP_COMMITS_SINCE     commits after the release tag (0 for a release build)
#   APP_DIRTY             1 if built with uncommitted changes, else 0
#
# APP_VERSION can be overridden from the environment (e.g. APP_VERSION=0.2.0
# ./build_all.sh) to stamp a release before its tag exists.

_version_root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_describe="$(git -C "$_version_root" describe --tags --long --dirty --match 'v[0-9]*' 2>/dev/null || true)"

APP_COMMIT="$(git -C "$_version_root" rev-parse --short HEAD 2>/dev/null || echo unknown)"
APP_BUILD="$(git -C "$_version_root" rev-list --count HEAD 2>/dev/null || echo 0)"
APP_COMMITS_SINCE=0
APP_DIRTY=0
_tag_version="0.0.0"
if [[ "$_describe" =~ ^v([0-9]+\.[0-9]+\.[0-9]+)-([0-9]+)-g([0-9a-f]+)(-dirty)?$ ]]; then
    _tag_version="${BASH_REMATCH[1]}"
    APP_COMMITS_SINCE="${BASH_REMATCH[2]}"
    [ -n "${BASH_REMATCH[4]}" ] && APP_DIRTY=1
elif [ -n "$(git -C "$_version_root" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
    APP_DIRTY=1
fi
APP_VERSION="${APP_VERSION:-$_tag_version}"
export APP_VERSION APP_BUILD APP_COMMIT APP_COMMITS_SINCE APP_DIRTY

# Writes the version keys into an Info.plist.
stamp_version_plist() {
    local plist="$1"
    local buddy=/usr/libexec/PlistBuddy
    local key value
    for key in CFBundleShortVersionString CFBundleVersion JoyCon2MacCommit \
               JoyCon2MacCommitsSinceRelease JoyCon2MacDirtyBuild; do
        "$buddy" -c "Delete :$key" "$plist" >/dev/null 2>&1 || true
    done
    "$buddy" -c "Add :CFBundleShortVersionString string $APP_VERSION" "$plist"
    "$buddy" -c "Add :CFBundleVersion string $APP_BUILD" "$plist"
    "$buddy" -c "Add :JoyCon2MacCommit string $APP_COMMIT" "$plist"
    "$buddy" -c "Add :JoyCon2MacCommitsSinceRelease integer $APP_COMMITS_SINCE" "$plist"
    "$buddy" -c "Add :JoyCon2MacDirtyBuild bool $([ "$APP_DIRTY" = 1 ] && echo true || echo false)" "$plist"
}
