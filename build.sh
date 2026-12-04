#!/bin/bash
# Builds Homebrew bottles for every formula in formulae.txt (and its dependencies)
# that has no official bottle for this macOS/arch, and publishes them to the
# "$TAG" release of this repository with a manifest that mac-dev-up consumes.
#
# manifest.txt line format (dependencies before dependents):
#   name|pkg_version|asset|bottle_file|sha256|build_seconds
set -euo pipefail

TAG="${TAG:-sequoia}"
REPO="${GITHUB_REPOSITORY:?}"
BUDGET="${BUDGET:-19800}"          # stop starting new builds after this many seconds
DEFAULT_ESTIMATE="${DEFAULT_ESTIMATE:-2700}"
START=$(date +%s)
WORK="${RUNNER_TEMP:-/tmp}/bottles"
HERE="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$WORK/out" "$WORK/dl" "$WORK/bin"
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 \
       HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1 HOMEBREW_NO_ENV_HINTS=1

summary() { echo "$*"; [ -n "${GITHUB_STEP_SUMMARY:-}" ] && echo "$*" >> "$GITHUB_STEP_SUMMARY"; return 0; }

# gh is itself one of the formulae we rebuild, so keep a private copy of the runner's binary.
cp "$(command -v gh)" "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH"

gh release view "$TAG" -R "$REPO" >/dev/null 2>&1 ||
  gh release create "$TAG" -R "$REPO" --title "Bottles ($TAG, x86_64)" \
    --notes "Homebrew bottles built by GitHub Actions. Consumed by mac-dev-up (BOTTLE_REPO)."
gh release download "$TAG" -R "$REPO" -p manifest.txt -D "$WORK" --clobber 2>/dev/null || : > "$WORK/manifest.txt"
MANIFEST="$WORK/manifest.txt"

brew update --quiet
brew ruby "$HERE/plan.rb" "$HERE/formulae.txt" > "$WORK/plan.txt"

row() { awk -F'|' -v n="$1" '$1 == n' "$2"; }
ours_current() { [ "$(row "$1" "$MANIFEST" | cut -d'|' -f2)" = "$2" ]; }

TODO=""
while IFS='|' read -r name ver official deps; do
  [ "$official" = 1 ] && continue
  ours_current "$name" "$ver" || TODO="$TODO $name"
done < "$WORK/plan.txt"

if [ -z "$TODO" ]; then
  summary "Nothing to build: every formula has an up-to-date bottle."
  exit 0
fi
summary "To build:$TODO"

# Start from an empty Cellar so bottles link only against what we install here.
brew tap --force homebrew/core >/dev/null
preinstalled=$(brew list --formula -1)
# shellcheck disable=SC2086 # one formula name per word
[ -n "$preinstalled" ] && brew uninstall --force --ignore-dependencies $preinstalled >/dev/null

plan_line() { row "$1" "$WORK/plan.txt"; }
installed_current() { [ "$(brew list --versions "$1" 2>/dev/null | awk '{print $NF}')" = "$2" ]; }

install_ours() {
  local name=$1 line asset file sum
  line=$(row "$name" "$MANIFEST")
  asset=$(echo "$line" | cut -d'|' -f3)
  file=$(echo "$line" | cut -d'|' -f4)
  sum=$(echo "$line" | cut -d'|' -f5)
  gh release download "$TAG" -R "$REPO" -p "$asset" -O "$WORK/dl/$file" --clobber
  echo "$sum  $WORK/dl/$file" | shasum -a 256 -c - >/dev/null
  brew install "$WORK/dl/$file"
  rm -f "$WORK/dl/$file"
}

ensure_installed() {
  local name=$1 ver official
  ver=$(plan_line "$name" | cut -d'|' -f2)
  official=$(plan_line "$name" | cut -d'|' -f3)
  installed_current "$name" "$ver" && return 0
  if [ "$official" = 1 ]; then
    brew install "$name"
  elif ours_current "$name" "$ver"; then
    install_ours "$name"
  else
    return 1
  fi
}

estimate() {
  local secs
  secs=$(row "$1" "$MANIFEST" | cut -d'|' -f6)
  echo "${secs:-$DEFAULT_ESTIMATE}"
}

needed_later() {
  local name=$1 other deps
  for other in $REMAINING; do
    deps=$(plan_line "$other" | cut -d'|' -f4)
    case " $deps " in *" $name "*) return 0 ;; esac
  done
  return 1
}

publish() {
  local name=$1 ver=$2 secs=$3 file sum asset old
  (cd "$WORK/out" && rm -f ./*.bottle.* && brew bottle --json --no-rebuild "$name" >/dev/null)
  file=$(cd "$WORK/out" && for f in ./*.bottle.tar.gz; do echo "${f#./}"; break; done)
  sum=$(shasum -a 256 "$WORK/out/$file" | awk '{print $1}')
  asset=${file//@/-at-}
  [ "$asset" != "$file" ] && mv "$WORK/out/$file" "$WORK/out/$asset"
  old=$(row "$name" "$MANIFEST" | cut -d'|' -f3)
  gh release upload "$TAG" -R "$REPO" "$WORK/out/$asset" --clobber
  [ -n "$old" ] && [ "$old" != "$asset" ] && gh release delete-asset "$TAG" "$old" -R "$REPO" -y || true
  # Rewrite the manifest in plan order so dependencies always precede dependents.
  { awk -F'|' -v n="$name" '$1 != n' "$MANIFEST"; echo "$name|$ver|$asset|$file|$sum|$secs"; } > "$WORK/m.unsorted"
  : > "$MANIFEST"
  while IFS='|' read -r n _; do row "$n" "$WORK/m.unsorted" >> "$MANIFEST"; done < "$WORK/plan.txt"
  gh release upload "$TAG" -R "$REPO" "$MANIFEST" --clobber
}

BUILT="" FAILED="" DEFERRED="" REMAINING="$TODO"
for name in $TODO; do
  REMAINING=$(echo "$REMAINING" | tr ' ' '\n' | grep -vx "$name" | tr '\n' ' ' || true)
  line=$(plan_line "$name")
  ver=$(echo "$line" | cut -d'|' -f2)
  deps=$(echo "$line" | cut -d'|' -f4)

  elapsed=$(( $(date +%s) - START ))
  if [ $(( elapsed + $(estimate "$name") * 5 / 4 )) -gt "$BUDGET" ]; then
    DEFERRED="$DEFERRED $name"; continue
  fi

  missing=""
  for d in $deps; do ensure_installed "$d" || missing="$missing $d"; done
  if [ -n "$missing" ]; then
    summary "- $name: skipped, dependencies not available:$missing"
    FAILED="$FAILED $name"; continue
  fi

  brew uninstall --force --ignore-dependencies "$name" >/dev/null 2>&1 || true
  t0=$(date +%s)
  if brew install --build-bottle "$name" && publish "$name" "$ver" $(( $(date +%s) - t0 )); then
    BUILT="$BUILT $name"
    summary "- $name $ver: built in $(( ($(date +%s) - t0) / 60 )) min"
  else
    FAILED="$FAILED $name"
    summary "- $name $ver: FAILED"
  fi
  needed_later "$name" || brew uninstall --force --ignore-dependencies "$name" >/dev/null 2>&1 || true
done

summary ""
summary "Built:${BUILT:- none}"
summary "Failed:${FAILED:- none}"
summary "Deferred to next run:${DEFERRED:- none}"

if [ -n "$DEFERRED" ] && [ -n "$BUILT" ] && [ -n "${GITHUB_WORKFLOW_REF:-}" ]; then
  gh workflow run build.yml -R "$REPO" --ref "${GITHUB_REF_NAME:-main}"
  summary "Queued another run for the deferred formulae."
fi
[ -z "$FAILED" ]
