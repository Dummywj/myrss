#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

if git config --get core.hooksPath >/dev/null; then
    echo 'Git is configured with core.hooksPath. Add scripts/ci.sh to your custom pre-push hook.' >&2
    exit 1
fi

hook=$(git rev-parse --git-path hooks/pre-push)
mkdir -p "$(dirname "$hook")"

if [[ -e "$hook" || -L "$hook" ]]; then
    echo "A pre-push hook already exists at $hook. Add scripts/ci.sh to it to run CI." >&2
    exit 1
fi

# Git shares the default hooks directory across linked worktrees.
(
    set -o noclobber
    # shellcheck disable=SC2016
    printf '%s\n' '#!/usr/bin/env bash' 'set -euo pipefail' \
        'root=$(git rev-parse --show-toplevel)' \
        'if [[ -f "$root/scripts/ci.sh" ]]; then' \
        '    exec "$root/scripts/ci.sh"' \
        'fi' > "$hook"
)
chmod +x "$hook"
echo "Installed $hook"
