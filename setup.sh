#!/bin/bash
# One-command setup for the Claude automation template

set -euo pipefail

echo "Setting up Claude automation template..."

git config core.hooksPath .hooks

if [[ -f package.json ]]; then
  # corepack honours the "packageManager" pin. A bare `pnpm` on PATH can rewrite
  # the lockfile into another version's format.
  if command -v corepack &>/dev/null; then
    corepack enable
  else
    # Pin the fallback to the same "packageManager" version.
    pnpm_spec=$(node -e 'process.stdout.write(require("./package.json").packageManager || "pnpm")')
    echo "Installing ${pnpm_spec}..."
    npm install -g "$pnpm_spec"
  fi

  pnpm install
fi

if [[ -f uv.lock ]] && command -v uv &>/dev/null; then
  uv sync --all-extras
fi

# Without mergiraf on PATH and merge.mergiraf.driver set, git ignores the
# merge=mergiraf attributes silently. The pinned asset is linux_amd64 only.
if [[ "$(uname -s) $(uname -m)" = "Linux x86_64" ]]; then
  # Under $HOME, because a root-owned /usr/local/bin makes the installer call sudo.
  # `timeout` runs sudo outside the foreground process group, so nobody can answer
  # its password prompt.
  mergiraf_dest="${HOME}/.local/bin"
  mkdir -p "$mergiraf_dest" # bare-mkdir-ok: install-mergiraf.sh's PATH guard is the post-condition
  echo "Installing mergiraf (pinned, digest-verified) into ${mergiraf_dest}..."
  # curl's --connect-timeout does not cap an established transfer.
  if ! timeout --kill-after=10 300 bash .github/scripts/install-mergiraf.sh "$mergiraf_dest"; then
    echo "⚠ mergiraf install failed — this checkout keeps git's line merge" >&2
  elif [[ -z "$(git config --local --get merge.mergiraf.driver)" ]]; then
    # install-mergiraf.sh exits 0 after installing the binary even when git
    # refuses the checkout (dubious ownership), so check the config instead.
    echo "⚠ mergiraf installed but merge.mergiraf.driver is unset — merges use git's line merge" >&2
  fi
else
  echo "Skipping mergiraf: no pinned asset for this host — this checkout keeps git's line merge"
fi

if [[ "$(git config core.hooksPath)" = ".hooks" ]]; then
  echo ""
  echo "✓ Setup complete!"
  echo ""
  echo "Next steps:"
  echo "  1. Edit CLAUDE.md with your project details"
  if [[ -f package.json ]]; then
    echo "  2. Configure scripts in package.json"
  fi
  echo "  Start coding!"
else
  echo ""
  echo "⚠ Error: Git hooks are not configured correctly (core.hooksPath != .hooks)." >&2
  echo "  Run: git config core.hooksPath .hooks" >&2
  exit 1
fi
