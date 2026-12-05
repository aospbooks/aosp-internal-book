# AOSP Manifest Snapshots

Point-in-time, pinned `repo manifest` captures for the AOSP source tree documented in this book. Each snapshot records every `<project>` at its commit SHA so releases can be diffed offline.

## Directory Layout

```
manifest-snapshots/
  <branch>/                            # e.g., android17-qpr2-release/
    <YYYY-MM-DD>/
      manifest.xml                     # pinned manifest from `repo manifest -r`
      metadata.json                    # timestamp, branch, repo version, optional label/notes
  _compare/                            # comparison reports (cross-branch capable)
    <oldrev>-to-<newrev>/              # one dir per comparison
      report.md                        # navigator: summary, groups, skipped
      changes.txt                      # per-repo commit diff (Git LFS)
      added-removed.txt                # added/removed projects, full history (Git LFS)
  ignore-globs.txt                     # path globs skipped during diffs
  README.md                            # this file
```

`manifest-snapshots/_history/` is gitignored and never committed because full per-repo commit dumps are ~350–400 MB each. `_compare/**/changes.txt` and `added-removed.txt` are tracked with Git LFS via `.gitattributes`.

## Tracked Snapshots and Comparisons

| Artifact | Path | Purpose |
|---|---|---|
| Snapshot (`android17-release`) | `android17-release/2026-06-19/` | Pinned Android 17 r1 manifest baseline (`1,084` projects) |
| Snapshot (`android17-qpr2-release`) | `android17-qpr2-release/2026-12-05/` | Pinned Android 17 QPR2 manifest baseline (`1,086` projects) |
| Compare (`16 r4 -> 17`) | `_compare/android-16.0.0_r4-to-android17-release/` | Commit & project delta between Android 16 r4 and Android 17 |
| Compare (`17 -> 17 QPR2`) | `_compare/android17-release-to-android17-qpr2-release/` | Commit & project delta between Android 17 and Android 17 QPR2 |

## Taking a Snapshot

```bash
python3 tools/manifest_snapshot.py snap --aosp-root /path/to/aosp
```

The tool locates `.repo/manifests/default.xml` (via `--aosp-root`, `AOSP_ROOT`, or parent directory walk) and runs `repo manifest -r` into `manifest-snapshots/<branch>/<YYYY-MM-DD>/`. Use `--label`, `--notes`, `--no-prompt`, or `--force` to run non-interactively.

## Comparing Releases

Compare two pinned snapshots directly using local `.repo/projects/<path>.git/` history:

```bash
python3 tools/manifest_snapshot.py compare \
    manifest-snapshots/android17-release/2026-06-19 \
    manifest-snapshots/android17-qpr2-release/2026-12-05 \
    --aosp-root /path/to/aosp
```

If an older release's local git objects were later garbage-collected or re-synced, generate temporary local history dumps with `history` (into gitignored `manifest-snapshots/_history/`) and run `compare-history`:

```bash
python3 tools/manifest_snapshot.py history --aosp-root /path/to/aosp
python3 tools/manifest_snapshot.py compare-history \
    --history-a manifest-snapshots/_history/<old>.history.txt \
    --snapshot-b manifest-snapshots/<newbranch>/<YYYY-MM-DD> \
    --history-b manifest-snapshots/_history/<new>.history.txt
```

- **Shallow and ignored projects:** Shallow clones (`clone-depth` or `.git/shallow`) and patterns in `manifest-snapshots/ignore-globs.txt` are skipped and listed under **Unclassifiable** / **Skipped**. Pass `--no-skip-shallow` or `--ignore-glob` to customize.

## Read-Only Guarantee

All `tools/manifest_snapshot.py` subcommands are strictly read-only against the AOSP tree (only invoking `repo manifest -r` and read-only `git log`), as asserted by `tools/test_manifest_snapshot.py`.
