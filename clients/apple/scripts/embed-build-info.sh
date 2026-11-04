#!/bin/bash
set -euo pipefail

# Generate the macOS input plist before Xcode processes and signs the bundle.
# The iOS target continues using its checked-in plist directly.
[[ "${PLATFORM_NAME:-}" == macosx ]] || exit 0

plist="${DERIVED_FILE_DIR}/MyRSSInfo.plist"
cp "${SRCROOT}/Configuration/Info-${CONFIGURATION}.plist" "$plist"
repo_guess="$(cd "${SRCROOT}/../.." && pwd -P)"
commit="unknown"
branch="unknown"
repo=""

if command -v git >/dev/null 2>&1 && git -C "$repo_guess" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    repo="$(git -C "$repo_guess" rev-parse --show-toplevel 2>/dev/null || true)"
    commit="$(git -C "$repo_guess" rev-parse --verify HEAD 2>/dev/null || true)"
    branch="$(git -C "$repo_guess" branch --show-current 2>/dev/null || true)"
    [[ -n "$commit" ]] || commit="unknown"
    [[ -n "$branch" ]] || branch="unknown"
fi

/usr/bin/plutil -replace MyRSSGitCommit -string "$commit" "$plist"
/usr/bin/plutil -replace MyRSSGitBranch -string "$branch" "$plist"
/usr/bin/plutil -replace MyRSSGitRepoPath -string "$repo" "$plist"
