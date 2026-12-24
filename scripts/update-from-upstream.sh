#!/bin/bash
# Merges the latest upstream release into the current branch and tests the result.
# --check: leave the branch untouched and only report whether the merge and tests pass.
# --install: also install the app on this Mac.
# Exit codes: 0 merged or already current, 3 merge conflict, 4 build or tests failed.
set -euo pipefail
cd "$(dirname "$0")/.."

# With Xcode selected, plain xcrun can still look for a Command Line Tools SDK that is not installed.
xcrun --show-sdk-version >/dev/null 2>&1 || export SDKROOT=macosx

# These tests open real windows and take the keyboard focus, so only CI runs them.
skip=()
[[ -n "${CI:-}" ]] || skip=(--skip UpdaterMenuTests)

check=0 install=0
for arg in "$@"; do
    case "$arg" in
        --check) check=1 ;;
        --install) install=1 ;;
        *) echo "Unknown argument: $arg" >&2; exit 2 ;;
    esac
done

if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
    echo "Commit or stash your changes first." >&2
    exit 2
fi

upstream=https://github.com/LewisOrton/tailremote.git
tag=$(git ls-remote --tags --refs --sort=-v:refname "$upstream" 'v[0-9]*' | awk -F/ '$NF ~ /^v[0-9]+\.[0-9]+\.[0-9]+$/ {print $NF; exit}')
[[ -n "$tag" ]] || { echo "No upstream release found." >&2; exit 2; }
git fetch --quiet --no-tags "$upstream" "refs/tags/$tag:refs/tags/$tag"

if git merge-base --is-ancestor "$tag" HEAD; then
    echo "Already on $tag."
else
    before=$(git rev-parse HEAD)
    if ! git merge --no-edit "$tag"; then
        git diff --name-only --diff-filter=U
        git merge --abort
        echo "$tag conflicts with this fork." >&2
        exit 3
    fi
    if ! { ./tailrtc/scripts/build_mbedtls_min.sh &&
        TAILREMOTE_SKIP_WEBRTC=1 swift test --package-path macos --filter HostHTTPServerTests ${skip[@]+"${skip[@]}"}; }; then
        git checkout --quiet -- macos/Package.resolved
        git reset --keep "$before"
        echo "$tag merges, but its build or tests fail here." >&2
        exit 4
    fi
    git checkout --quiet -- macos/Package.resolved
    if [[ "$check" == 1 ]]; then
        git reset --keep "$before"
        echo "$tag merges cleanly and passes the tests."
    else
        echo "Merged $tag."
    fi
fi

if [[ "$install" == 1 && "$check" == 0 ]]; then
    ./macos/install.sh
fi
