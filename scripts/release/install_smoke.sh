#!/usr/bin/env bash
# Clean-install smoke gate for a freshly built lutaml gem artifact
# (lutaml/lutaml#2106).
#
# Installs GEM_FILE into a fresh GEM_HOME, then runs the installed-gem smoke
# and the LML/LML-plan clean-install smoke against that install with the
# repository absent from the load path. Used by:
#   - .github/workflows/release-train.yml (prebuilt platform artifact or
#     freshly built source gem, before publish);
#   - .github/workflows/release.yml (post-publish clean install hook).
#
# Usage:
#   scripts/release/install_smoke.sh GEM_FILE [EXPECTED_VERSION]
set -euo pipefail

if [ "$#" -lt 1 ]; then
  echo "usage: $0 GEM_FILE [EXPECTED_VERSION]" >&2
  exit 2
fi

gem_file="$1"
if [ ! -f "$gem_file" ]; then
  echo "gem artifact not found: $gem_file" >&2
  exit 2
fi
gem_file="$(cd "$(dirname "$gem_file")" && pwd)/$(basename "$gem_file")"
expected_version="${2:-${EXPECTED_LUTAML_VERSION:-}}"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$script_dir/../.." && pwd)"

work="$(mktemp -d "${TMPDIR:-/tmp}/lutaml-install-smoke.XXXXXX")"
cleanup() { rm -rf "$work"; }
trap cleanup EXIT

home="$work/gems"
mkdir -p "$home/scripts"
cp "$root/.github/scripts/test_installed_gem.rb" "$home/scripts/"
cp "$root/scripts/release/clean_install_smoke.rb" "$home/scripts/"

echo "installing $(basename "$gem_file") into a fresh GEM_HOME"
gem install "$gem_file" --install-dir "$home" --no-document
if [ "${LUTAML_SKIP_TOML_GEMS:-0}" != "1" ]; then
  gem install tomlib toml-rb --install-dir "$home" --no-document
fi

gem_path="$home:$(ruby -e 'puts Gem.path.join(":")')"
export GEM_HOME="$home"
export GEM_PATH="$gem_path"
if [ -n "$expected_version" ]; then
  export EXPECTED_LUTAML_VERSION="$expected_version"
fi

echo "running installed-gem smoke"
(cd "$work" && ruby "$home/scripts/test_installed_gem.rb")
echo "running clean-install LML smoke"
(cd "$work" && ruby "$home/scripts/clean_install_smoke.rb")

if [ -n "${LUTAML_SMOKE_COMMAND:-}" ]; then
  echo "running clean-install smoke hook"
  if [ -n "${LUTAML_SMOKE_HOOK_OUT:-}" ]; then
    (cd "$work" && bash -c "$LUTAML_SMOKE_COMMAND") | tee "$LUTAML_SMOKE_HOOK_OUT"
  else
    (cd "$work" && bash -c "$LUTAML_SMOKE_COMMAND")
  fi
fi
echo "clean-install smoke OK"
