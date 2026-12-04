# mac-dev-up-bottles

Homebrew bottles for **macOS 15 (Sequoia) on Intel (x86_64)**, built by GitHub Actions.

Homebrew moved Intel Macs to [Tier 3](https://docs.brew.sh/Support-Tiers): new bottles are no
longer built for them, so every upgrade becomes a local source build. This repository builds
those bottles on GitHub's `macos-15-intel` runners instead, and
[mac-dev-up](https://github.com/luismiguelopes/mac-dev-up) installs them before running
`brew upgrade`.

## How it works

1. `formulae.txt` lists the formulae to keep bottled (dependencies are resolved automatically).
2. `plan.rb` computes the full closure, including build dependencies, in dependency order.
3. `build.sh` builds every formula without an official bottle and without an up-to-date bottle
   here (`brew install --build-bottle` + `brew bottle`), then uploads it to the `sequoia`
   release together with `manifest.txt`:

   ```
   name|version|asset|bottle_file|sha256|build_seconds
   ```

4. The workflow runs daily, plus Sunday 12:00 UTC to be fresh for a weekly mac-dev-up run (adjust it to your `SCHEDULE`). A run stops starting new builds after ~5.5 h and queues another
   run for whatever is left, so the first full build spreads over several runs.

## Using it

In `~/.mac-dev-up.conf`:

```ini
BOTTLE_REPO = luismiguelopes/mac-dev-up-bottles
```

The brew module downloads the bottle for each outdated formula that has one, checks its
SHA-256 against the manifest, and installs it; anything left over goes through the normal
`brew upgrade`.

## Lifetime

Useful until GitHub retires the `macos-15-intel` image (fall 2027), which roughly coincides
with Homebrew dropping Intel support altogether.
