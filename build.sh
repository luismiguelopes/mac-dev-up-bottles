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
HARD_LIMIT="${HARD_LIMIT:-20400}"  # kill a build still running at this point (job timeout is 355 min)
DEFAULT_ESTIMATE="${DEFAULT_ESTIMATE:-2700}"
START=$(date +%s)
WORK="${RUNNER_TEMP:-/tmp}/bottles"
HERE="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$WORK/out" "$WORK/dl" "$WORK/bin"
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 \
       HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1 HOMEBREW_NO_ENV_HINTS=1

# GitHub's API drops requests now and then; a lost upload must not pass as published.
retry() {
  local i
  for i in 1 2 3 4 5; do
    "$@" && return 0
    echo "attempt $i failed: $*" >&2
    sleep $(( i * 15 ))
  done
  return 1
}

summary() { echo "$*"; [ -n "${GITHUB_STEP_SUMMARY:-}" ] && echo "$*" >> "$GITHUB_STEP_SUMMARY"; return 0; }

# gh is itself one of the formulae we rebuild, so keep a private copy of the runner's binary.
cp "$(command -v gh)" "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH"

gh release view "$TAG" -R "$REPO" >/dev/null 2>&1 ||
  gh release create "$TAG" -R "$REPO" --title "Bottles ($TAG, x86_64)" \
    --notes "Homebrew bottles built by GitHub Actions. Consumed by mac-dev-up (BOTTLE_REPO)."
gh release download "$TAG" -R "$REPO" -p manifest.txt -D "$WORK" --clobber 2>/dev/null || : > "$WORK/manifest.txt"
MANIFEST="$WORK/manifest.txt"
# Lower bounds for builds that were cut off by HARD_LIMIT: name|seconds
gh release download "$TAG" -R "$REPO" -p estimates.txt -D "$WORK" --clobber 2>/dev/null || : > "$WORK/estimates.txt"
ESTIMATES="$WORK/estimates.txt"

brew update --quiet
brew ruby "$HERE/plan.rb" "$HERE/formulae.txt" > "$WORK/plan.txt"

row() { awk -F'|' -v n="$1" '$1 == n' "$2"; }
# The manifest alone is not proof: an earlier upload could have failed after it
# was written, so the bottle must also exist in the release.
ASSETS=$(retry gh release view "$TAG" -R "$REPO" --json assets -q '.assets[].name')
ours_current() {
  local line
  line=$(row "$1" "$MANIFEST")
  [ "$(echo "$line" | cut -d'|' -f2)" = "$2" ] && grep -qxF "$(echo "$line" | cut -d'|' -f3)" <<< "$ASSETS"
}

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
# Uninstalling keeps config files in etc/, and formulae that inreplace their own
# freshly installed config (e.g. openldap) fail when an older copy is already there.
ETC="$(brew --prefix)/etc"
[ -d "$ETC" ] && mv "$ETC" "$WORK/etc.runner" && mkdir -p "$ETC"

plan_line() { row "$1" "$WORK/plan.txt"; }
installed_current() { [ "$(brew list --versions "$1" 2>/dev/null | awk '{print $NF}')" = "$2" ]; }

install_ours() {
  local name=$1 line asset file sum
  line=$(row "$name" "$MANIFEST")
  asset=$(echo "$line" | cut -d'|' -f3)
  file=$(echo "$line" | cut -d'|' -f4)
  sum=$(echo "$line" | cut -d'|' -f5)
  # Kept after use: the per-formula clean environment reinstalls the same deps often.
  if ! echo "$sum  $WORK/dl/$file" | shasum -a 256 -c - >/dev/null 2>&1; then
    retry gh release download "$TAG" -R "$REPO" -p "$asset" -O "$WORK/dl/$file" --clobber || return 1
    echo "$sum  $WORK/dl/$file" | shasum -a 256 -c - >/dev/null || return 1
  fi
  brew install --overwrite "$WORK/dl/$file"
}

# Leaves only the given formulae installed. A build otherwise links against
# whatever an earlier build left behind (python@3.15 picked up gettext's libintl
# without declaring it), producing bottles that break where that is missing.
clean_env() {
  local keep=" $1 " f
  for f in $(brew list --formula -1); do
    case "$keep" in *" $f "*) ;; *) brew uninstall --force --ignore-dependencies "$f" >/dev/null 2>&1 || true ;; esac
  done
}

# Refuses a keg that links to undeclared formulae or to libraries that are missing.
linkage_ok() {
  local out
  out=$(brew linkage "$1" 2>&1 || true)
  if grep -qE '^(Undeclared dependencies with linkage|Missing libraries):' <<< "$out"; then
    echo "$out" | sed -n '/^Undeclared dependencies with linkage:/,/^$/p;/^Missing libraries:/,/^$/p'
    return 1
  fi
}

ensure_installed() {
  local name=$1 ver official
  ver=$(plan_line "$name" | cut -d'|' -f2)
  official=$(plan_line "$name" | cut -d'|' -f3)
  installed_current "$name" "$ver" && return 0
  if [ "$official" = 1 ]; then
    brew install --overwrite "$name"
  elif ours_current "$name" "$ver"; then
    install_ours "$name"
  else
    return 1
  fi
}

estimate() {
  local secs
  secs=$(row "$1" "$ESTIMATES" | cut -d'|' -f2)
  [ -n "$secs" ] || secs=$(row "$1" "$MANIFEST" | cut -d'|' -f6)
  echo "${secs:-$DEFAULT_ESTIMATE}"
}

kill_tree() {
  local pid=$1 child
  for child in $(pgrep -P "$pid" || true); do kill_tree "$child"; done
  kill -TERM "$pid" 2>/dev/null || true
}

# Runs a command until HARD_LIMIT; returns 124 if it had to be killed.
with_deadline() {
  local pid rc=0
  "$@" & pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if [ $(( $(date +%s) - START )) -ge "$HARD_LIMIT" ]; then
      kill_tree "$pid"; wait "$pid" 2>/dev/null || true
      return 124
    fi
    sleep 15
  done
  wait "$pid" || rc=$?
  return "$rc"
}

save_estimate() {
  { awk -F'|' -v n="$1" '$1 != n' "$ESTIMATES"; echo "$1|$2"; } > "$WORK/e.tmp"
  mv "$WORK/e.tmp" "$ESTIMATES"
  retry gh release upload "$TAG" -R "$REPO" "$ESTIMATES" --clobber || true
}

# Called from an if, where set -e is off, so every step checks its own status.
publish() {
  local name=$1 ver=$2 secs=$3 file="" sum asset old f
  (cd "$WORK/out" && rm -f ./*.bottle.* && brew bottle --json --no-rebuild "$name" >/dev/null) || return 1
  for f in "$WORK"/out/*.bottle.tar.gz; do [ -f "$f" ] && file=${f##*/}; break; done
  [ -n "$file" ] || return 1
  sum=$(shasum -a 256 "$WORK/out/$file" | awk '{print $1}') || return 1
  asset=${file//@/-at-}
  if [ "$asset" != "$file" ]; then mv "$WORK/out/$file" "$WORK/out/$asset" || return 1; fi
  old=$(row "$name" "$MANIFEST" | cut -d'|' -f3)
  retry gh release upload "$TAG" -R "$REPO" "$WORK/out/$asset" --clobber || return 1
  ASSETS="$ASSETS"$'\n'"$asset"
  # Rewrite the manifest in plan order so dependencies always precede dependents.
  { awk -F'|' -v n="$name" '$1 != n' "$MANIFEST"; echo "$name|$ver|$asset|$file|$sum|$secs"; } > "$WORK/m.unsorted" || return 1
  : > "$MANIFEST"
  while IFS='|' read -r n _; do row "$n" "$WORK/m.unsorted" >> "$MANIFEST"; done < "$WORK/plan.txt"
  retry gh release upload "$TAG" -R "$REPO" "$MANIFEST" --clobber || return 1
  if [ -n "$old" ] && [ "$old" != "$asset" ]; then
    retry gh release delete-asset "$TAG" "$old" -R "$REPO" -y || true
  fi
}

BUILT="" FAILED="" DEFERRED="" TOO_LONG="" STARTED=""
for name in $TODO; do
  line=$(plan_line "$name")
  ver=$(echo "$line" | cut -d'|' -f2)
  deps=$(echo "$line" | cut -d'|' -f4)

  # A build already cut off by a whole job's time limit can never finish on this
  # runner; skipping it keeps it from blocking everything else in every run.
  # Delete estimates.txt from the release to try again.
  est=$(estimate "$name")
  if [ "$est" -gt "$BUDGET" ]; then
    TOO_LONG="$TOO_LONG $name"
    summary "- $name: needs more than one job (~$(( est / 3600 )) h), skipped"
    continue
  fi
  # A formula that cannot finish in the remaining time waits for a fresh run; the
  # first formula of a run always starts, so long builds get a full job.
  elapsed=$(( $(date +%s) - START ))
  if [ -n "$STARTED" ] && [ $(( elapsed + est * 5 / 4 )) -gt "$BUDGET" ]; then
    DEFERRED="$DEFERRED $name"; continue
  fi

  # Install deps in plan order: pouring a dependent first makes brew build its
  # missing dependencies from source (openssl@4 under libngtcp2).
  ordered=""
  while IFS='|' read -r n _; do
    case " $deps " in *" $n "*) ordered="$ordered $n" ;; esac
  done < "$WORK/plan.txt"
  clean_env "$ordered"
  missing="" waiting="" blocked=""
  for d in $ordered; do
    ensure_installed "$d" && continue
    case " $DEFERRED " in *" $d "*) waiting="$waiting $d"; continue ;; esac
    case " $TOO_LONG " in *" $d "*) blocked="$blocked $d"; continue ;; esac
    missing="$missing $d"
  done
  if [ -n "$blocked" ]; then
    TOO_LONG="$TOO_LONG $name"
    summary "- $name: skipped, depends on formulae too long to build here:$blocked"
    continue
  fi
  if [ -n "$missing" ]; then
    summary "- $name: skipped, dependencies not available:$missing"
    FAILED="$FAILED $name"; continue
  fi
  if [ -n "$waiting" ]; then
    DEFERRED="$DEFERRED $name"; continue
  fi

  brew uninstall --force --ignore-dependencies "$name" >/dev/null 2>&1 || true
  STARTED=1
  t0=$(date +%s)
  rc=0
  with_deadline brew install --build-bottle "$name" || rc=$?
  secs=$(( $(date +%s) - t0 ))
  if [ "$rc" -eq 0 ] && ! linkage_ok "$name"; then
    FAILED="$FAILED $name"
    summary "- $name $ver: FAILED, bad linkage (not published)"
  elif [ "$rc" -eq 0 ] && publish "$name" "$ver" "$secs"; then
    BUILT="$BUILT $name"
    summary "- $name $ver: built in $(( secs / 60 )) min"
  elif [ "$rc" -eq 124 ]; then
    save_estimate "$name" $(( secs * 2 ))
    brew uninstall --force --ignore-dependencies "$name" >/dev/null 2>&1 || true
    DEFERRED="$DEFERRED $name"
    summary "- $name $ver: still building after $(( secs / 60 )) min, stopped at the job time limit"
  else
    FAILED="$FAILED $name"
    summary "- $name $ver: FAILED"
  fi
done

# Drop bottles that no longer belong to any formula in the manifest.
keep=$(cut -d'|' -f3 "$MANIFEST")
for asset in $(gh release view "$TAG" -R "$REPO" --json assets -q '.assets[].name'); do
  case "$asset" in manifest.txt|estimates.txt) continue ;; esac
  grep -qxF "$asset" <<< "$keep" || retry gh release delete-asset "$TAG" "$asset" -R "$REPO" -y || true
done

summary ""
summary "Built:${BUILT:- none}"
summary "Failed:${FAILED:- none}"
summary "Deferred to next run:${DEFERRED:- none}"
summary "Too long for a GitHub job:${TOO_LONG:- none}"

# Chain only on progress, so a formula too long for a whole job doesn't loop forever.
if [ -n "$DEFERRED" ] && [ -n "$BUILT" ] && [ -n "${GITHUB_WORKFLOW_REF:-}" ]; then
  gh workflow run build.yml -R "$REPO" --ref "${GITHUB_REF_NAME:-main}"
  summary "Queued another run for the deferred formulae."
elif [ -n "$DEFERRED" ]; then
  summary "No formula finished in this run; deferred ones need more than one job's time."
fi
[ -z "$FAILED" ]
