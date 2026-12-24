# PhotoArchiveKit

[![CI](https://github.com/LJY0317/PhotoArchiveKit/actions/workflows/ci.yml/badge.svg)](https://github.com/LJY0317/PhotoArchiveKit/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

PhotoArchiveKit is a local-first macOS toolkit for safely reconciling iPhone, Mac, Google Photos, and external-drive photo copies while preserving Live Photos as complete logical assets.

The project is intentionally small and session-based. It does not run a background daemon, own media through an opaque storage format, or treat a cloud provider as the permanent source of truth.

## Core promises

1. **Agent-private by design.** The local process may read media and compute metadata/hashes, but normal AI-agent workflows use `--agent-json`, which omits media bytes, previews, filenames, paths, exact byte sizes, capture timestamps, raw hashes, Live Photo identifiers, GPS, and other file-level private details.
2. **Live Photos are logical units.** A validated still + paired video is treated as one asset for copy, move, rename, quarantine, archive, deletion, and provider projection.
3. **Media stays ordinary and recoverable.** Files remain normal photo and video files on the filesystem. SQLite stores relationships, provenance, collections, root roles, and operation state that folders alone cannot express.
4. **Exact duplicate is not perceptual similarity.** Byte-identical redundancy can become an automatic candidate after local verification. For versions of one photo or video the app can suggest those that have nothing the better one lacks. Different shots are only shown for comparison, and a person confirms every move.
5. **Mutation is explicit and reversible.** Scan/plan paths are read-only by default. Cleanup uses Trash or an explicitly configured quarantine; permanent deletion is not implemented.

## Current status

Implemented today:

- multi-root recursive scanning with local SQLite catalog;
- embedded-identifier Live Photo pairing plus strict QuickTime `still-image-time` validation;
- stable opaque logical/resource/duplicate IDs;
- current-state exact duplicate grouping and cross-root archive coverage;
- simple comparison-location purposes: default, long-term archive, or read-only; source/import provenance is tracked internally;
- deterministic preferred-representation planning with Live Photo safety gates;
- broad format support: HEIC, JPEG, PNG, TIFF, GIF, WebP, AVIF, JPEG XL, camera RAW (CR2/CR3/NEF/ARW/RAF/DNG and more), MOV, MP4, 3GP, AVI, MKV, WebM, MTS/M2TS, MPEG, WMV and other types macOS knows as images or movies;
- a report of files left out of a scan, by extension, and of skipped Apple photo libraries;
- similar photo and video finding with Apple's on-device Vision framework;
- detection of files whose bytes changed although the modification date did not;
- Google Takeout sidecar matching for numbered, edited, truncated and `supplemental-metadata` names;
- native SwiftUI app and Finder-oriented review workspace;
- reversible duplicate cleanup to macOS Trash or app-managed quarantine;
- verified `restore-quarantine`;
- deterministic camera-name organization and verified empty-directory cleanup;
- stable `.photoarchive-root` identity for root relocation and mutation boundaries;
- user-managed HDD archive indexing without reorganizing the user's folders;
- Mac-local incremental metadata/hash cache plus removable-root portable hash inventory;
- portable catalog JSONL export/restore;
- immutable archive plans and resumable verified archive copies;
- agent-safe JSON reports that exclude file-level private details;
- structured foreground scan progress without a resident watcher.

Not complete or intentionally deferred:

- permanent deletion;
- automatic/background synchronization or filesystem watching;
- automatic selection among different shots, such as a burst;
- cloud upload or synchronization;
- always-on filesystem monitoring;
- general gallery/search/OCR/face-recognition features.

## Recommended workflow

PhotoArchiveKit separates local observation, human decisions, and mutation.

1. Register or scan the roots that should participate: Mac library, Takeout/import folders, external archive roots, or read-only references.
2. Use `scan`, `archive-coverage`, and `plan` to understand current state without modifying media.
3. Review exact duplicates and similar media in the native app or generated local review workspace.
4. Apply only reviewed/automatic exact cleanup through a reversible destination.
5. If an external HDD is manually organized in Finder, run `archive-index` afterward so the catalog reflects its current hierarchy.
6. For programmatic archive copies, create an immutable `archive-plan`, preflight it with `archive-copy`, then use `--apply` only after the current root/byte checks pass.

An unavailable drive is never interpreted as evidence that its media was deleted.

## Build

Requirements:

- macOS 27 or later
- Xcode 27 or later to build
- no required third-party executable
- optional: `ffmpeg`/`ffprobe`, only to read dates and frames from containers macOS cannot open (such as MKV)

```bash
swift build
swift run photoarchive doctor
swift run photoarchive-selftest
```

Launch the native review app:

```bash
scripts/run-app.sh
```

## Basic scanning

```bash
swift run photoarchive scan --inbox "~/Photo Inbox"
```

Multiple roots can be scanned together:

```bash
swift run photoarchive scan \
  --local "~/Pictures" \
  --takeout "~/Pictures/Takeout" \
  --archive "/Volumes/Photo Archive/Photos"
```

Registered nested roots belong to the most specific root, preventing a nested Takeout/import tree from being counted again through its parent.

For human-local diagnostics:

```bash
swift run photoarchive scan --json --inbox "~/Photo Inbox"
```

For AI-agent workflows:

```bash
swift run photoarchive scan --agent-json --inbox "~/Photo Inbox"
```

`--json` may contain local paths and filenames. `--agent-json` is the privacy-minimized interface. Failures exit with status 1 and print a path-free diagnostic to stderr.

### Aggregate evidence and improvement candidates

Use compact output when individual opaque item IDs are unnecessary:

```bash
swift run photoarchive scan --agent-json --summary --no-progress --inbox "~/Photo Inbox"
swift run photoarchive plan --agent-json --summary --no-progress --inbox "~/Photo Inbox"
swift run photoarchive doctor --agent-json
```

`--summary` also works with `organize-plan` and `archive-plan` (their normal arguments and local-private artifact behavior are unchanged). It returns counts by warning/reason, total elapsed time, and process peak RSS in MiB, without per-item arrays. Keep the original `--agent-json` output for decisions requiring opaque IDs.

Ordinary foreground scans (including GUI scans) best-effort record only bounded aggregate evidence in the existing catalog: counts, metadata/hash reuse, coarse phase durations, and recognized warning codes. No media paths, names, hashes, identifiers, timestamps of capture, or warning text enter this evidence. On new successful scans it retains at most 64 observations from the last 90 days, each at most 16 KiB of payload, without deleting scan history or recovery data. No daemon, telemetry, or AI service is involved.

`doctor --agent-json [--catalog PATH]` reads existing evidence without creating/migrating the catalog or scanning media. It reports tool availability, recorded session status, the latest successful observation, and the previous observation for matching roots, roles, scan options and OS/cache version. Deltas are descriptive, not proof of unchanged media or a regression; fresh and cached scans are not compared. Repeated actionable warnings and unfinished recorded sessions become deduplicated investigation candidates, not automatic fixes or cleanup decisions. A recorded running session is not proof of a live process. Missing, expired, or unreadable evidence is reported explicitly. These diagnostics never substitute for fresh mutation preconditions.

## Root registry and purposes

The native app exposes only three purposes: **Default** for normal comparison and cleanup, **Long-term Archive** when that location's copy should be preferred for retention, and **Read-only** when files may be compared but never moved or deleted. Provider/import provenance such as Google Takeout is detected and kept internally rather than requested from the user.

Examples:

```bash
swift run photoarchive root --help
swift run photoarchive root add "~/Pictures" --agent-json
swift run photoarchive root list --agent-json
swift run photoarchive root init --apply "/Volumes/My HDD/My Photos"
```

Changing a purpose changes policy only; it does not itself move or delete media. Every root action supports `--json` and `--agent-json`. Marker inspection and initialization return a status (`absent`, `present`, `wouldCreate`, or `created`) and the schema version when a marker exists.

## Exact duplicate review and cleanup

Generate a read-only preferred-representation plan:

```bash
swift run photoarchive plan \
  --local "~/Pictures" \
  --takeout "~/Pictures/Takeout"
```

In the app, **똑같은 파일** shows byte-identical groups. One action selects every suggested copy; nothing moves until the summary is confirmed, and at least one item of each group always stays. Each card says why its item is suggested to stay and stresses what differs; **자세한 정보 보기** unfolds the rest on every card of the group, row by row. **폴더 관리** adds, excludes, removes and sets the purpose of folders. **파일 상태** lists possibly damaged files and files left out of the scan.

Launch or refresh the GUI with `scripts/run-app.sh`. It rebuilds the single local `.build/PhotoArchiveKit.app`, closes an older running review process, and opens the newly built app instead of keeping versioned app copies.

The Finder-oriented review workspace is also available:

```bash
swift run photoarchive duplicate-review \
  --output "~/Desktop/PhotoArchiveKit-Duplicate-Review" \
  --candidate-root "~/Pictures"
```

Preview reversible cleanup:

```bash
swift run photoarchive quarantine \
  --local "~/Pictures" \
  --takeout "~/Pictures/Takeout"
```

Only after reviewing the dry run should `--apply` be used. Before a candidate moves, PhotoArchiveKit re-checks current root/path boundaries, regular-file state, expected size, exact bytes, keeper evidence, and complete Live Photo resource sets.

The default destination is macOS Trash. A custom app-managed quarantine can be configured when a restore manifest is preferred:

```bash
swift run photoarchive settings deletion-destination trash
swift run photoarchive settings deletion-destination quarantine "/path/to/quarantine"
```

Restore is also dry-run by default and freshly verifies quarantined bytes:

```bash
swift run photoarchive restore-quarantine --agent-json "/path/to/session/manifest.json"
# add --apply only after the preflight succeeds
```

Cleanup may remove only the source parent chain made empty by that same operation, stopping before the registered root and preserving package/symlink/unknown-content boundaries.

## Similar photos and videos

```bash
swift run photoarchive similar "~/Pictures"
swift run photoarchive similar --agent-json --summary
```

Results come in three kinds. `same_content` is one picture or video saved at another size, quality or format. `same_footage` is one video in versions of different length or editing. `same_moment` is a burst, retake or edited version: similar according to Vision and captured within minutes. `--sensitivity strict|standard|broad` widens or narrows the last kind. Features are cached in the catalog, so later runs only read new files. The app's settings show the size of this cache and can clear it.

Videos are compared along their whole length: small pictures taken every half second (less often in videos over 20 minutes) are lined up by how the scene changes, so a trimmed copy is placed on the video it came from. For each group the app marks the version to keep, judged in this order: no scene missing, sound, resolution, HDR, frame rate, and original date and camera details. Only versions that lose on none of these are suggested for removal; the others say what they alone have, such as a scene, a better picture or a caption. Not checked: whether the sound itself was replaced, and changes too small to show in a 12×12 picture, such as a tiny watermark.

Versions of one photo follow the same idea. The app suggests removing a smaller or more compressed copy, unless it alone has something: Live Photo motion, a capture date, camera details, a RAW file, or a visible edit such as a caption. When a HEIC and a JPEG are equally large, nothing tells which was the original, so the choice is left to a person. A very small edit, such as a corner date stamp, can go unnoticed.

Similarity never becomes cleanup authority. The command is read-only. The app moves only items a person selected, keeps at least one per group, treats a Live Photo as one item, leaves archive and read-only folders alone, and re-verifies each file right before moving it. Heavily cropped pictures and videos, and videos played at another speed, are not matched.

## Organization

PhotoArchiveKit can propose deterministic camera-name cleanup without touching custom filenames:

```bash
swift run photoarchive organize-plan --agent-json --local "~/Pictures"
```

`organize --apply` requires a stable root marker. Validated Live Photo still/video resources move atomically under one destination basename, and catalog commit failure rolls filesystem moves back.

For clean singleton leaf folders, `--singleton-leaf-only` can narrow the scope. `cleanup-empty-dirs` is limited to source directories proven by a completed organization manifest and does not sweep unrelated empty folders.

Completed organization-operation manifests under the app-owned `Application Support/PhotoArchiveKit/operations` directory are maintained only after an explicit organization apply; there is no background cleanup watcher. Terminal operation directories are bounded to 90 days, 64 directories, and 256 MiB. A directory with a pending manifest, malformed state, or any unexpected recovery evidence is preserved rather than guessed safe to delete. Custom quarantine, archive-destination metadata remain owned by their separate recovery contracts and are not part of this maintenance path.

## User-managed HDD archives

PhotoArchiveKit does not require its own generated folder layout. Existing hand-organized HDD trees can remain exactly as they are.

Initialize the photo root once, then index it:

```bash
swift run photoarchive root init --apply "/Volumes/My HDD/My Photos"
swift run photoarchive archive-index --agent-json "/Volumes/My HDD/My Photos"
```

The default index updates the Mac-local SQLite catalog without moving/re-writing media. `archive-index --apply` additionally writes a hidden root-scoped `.photoarchive/inventory-v1.jsonl` containing relative structure and integrity/cache evidence. That inventory is **local-private** and not safe to send to an AI agent.

`archive-index --fresh` bypasses local and portable caches and re-reads media bytes when a full integrity audit is desired. If a file's bytes differ from the recorded hash while its modification date is unchanged, the file is reported as possibly damaged, the finding stays until the content returns, and the portable inventory is not rewritten over it. After checking such files, `--accept-changes` trusts their current content.

Current cross-root coverage can be recomputed explicitly:

```bash
swift run photoarchive archive-coverage --agent-json \
  --local "~/Pictures" \
  --takeout "~/Pictures/Takeout" \
  --archive "/Volumes/My HDD/My Photos"
```

Coverage reports exact resource preservation and Live Photo counterpart completeness separately. File-level exact overlap alone does not authorize cleanup.

## Portable catalog recovery

The authoritative working catalog stays on the Mac, normally at:

```text
~/Library/Application Support/PhotoArchiveKit/catalog.sqlite3
```

It is private local state and may contain paths and raw local integrity values.

Its size follows the files that exist. After a scan has read a folder completely, comparison results of missing files are removed at once, and records of files not seen for 90 days are removed unless they hold a content hash, which restoring a quarantined file relies on. Folders that are disconnected, only partly readable, or empty are left alone.

Export a portable semantic snapshot:

```bash
swift run photoarchive catalog export \
  --output "/path/to/photoarchive-catalog.jsonl"
```

Restore validates first and refuses to overwrite an existing catalog:

```bash
swift run photoarchive catalog restore \
  --to "/path/to/restored-catalog.sqlite3" \
  --bind-root ROOT_ID="/path/to/current/root" \
  "/path/to/photoarchive-catalog.jsonl"
# add --apply only after the dry run succeeds
```

The JSONL snapshot deliberately omits reproducible raw caches such as exact hashes and absolute machine paths, but it still contains relative paths/filenames and collection semantics needed for recovery. It is therefore **local-private, not agent-safe/share-safe**.

## Immutable archive copy

Create a local-private immutable archive plan:

```bash
swift run photoarchive archive-plan \
  --to "/Volumes/Photo Archive" \
  --output "~/Library/Application Support/PhotoArchiveKit/archive-plan.json" \
  --agent-json \
  --local "~/Pictures" \
  --takeout "~/Pictures/Takeout"
```

The persisted plan contains local replay preconditions such as source/destination identity and expected exact bytes, so the plan file itself is not agent-safe.

Preflight it again at the copy boundary:

```bash
swift run photoarchive archive-copy --agent-json \
  "~/Library/Application Support/PhotoArchiveKit/archive-plan.json"
```

Only after successful preflight:

```bash
swift run photoarchive archive-copy --apply --agent-json \
  "~/Library/Application Support/PhotoArchiveKit/archive-plan.json"
```

AUTO items are copied through hidden staging, fully hashed before and after finalization, and complete Live Photo resources are handled as one item. Re-running an interrupted operation reuses already verified staging/final files. Source media is never moved or deleted by `archive-copy`.

Large real-HDD archive applications should still be expanded in bounded logical-item batches rather than treating an old plan as permanent authority.

## Ingest observations

A disposable five-path fixture showed:

| Path | Observed result |
| --- | --- |
| macOS Image Capture | complete archival HEIC + MOV resources |
| iPhone AirDrop with **All Photos Data** | byte-identical to Image Capture for tested resources |
| ordinary Photos AirDrop | still images preserved, tested Live Photo motion resources absent |
| Google Photos web download | tested resources byte-identical to Image Capture, sometimes with different extension |
| Google Photos iOS app AirDrop | transformed standalone JPG/MP4 rather than archival Live Photo resource pairs |

These are observations from the tested fixture, not permanent guarantees about future Apple/Google behavior. Image Capture is the current baseline ingest path when preserving the original Live Photo resources matters.

## Privacy and security boundary

PhotoArchiveKit makes no network request. Similarity analysis runs on this Mac.

Never publish or attach personal media, catalog databases, provider exports/sidecars, credentials, raw hashes, Live Photo identifiers, GPS, private paths, or unsanitized diagnostic output to an issue or support request. Prefer a synthetic reproduction.

High-priority security bugs include:

- path traversal outside configured roots;
- unintended symlink following;
- unavailable roots interpreted as deletion;
- an incomplete Live Photo being recorded as complete, or an ambiguous one-sided deletion being expanded to its counterpart;
- stale-plan mutation after source bytes change;
- partial commit/corruption after interruption;
- private file-level data leaking through the agent-safe interface;
- command injection through optional subprocess adapters.

If GitHub private vulnerability reporting is enabled, use **Security → Report a vulnerability**. Otherwise open only a minimal public issue without sensitive details and request a private contact path.

## Optional interoperability

The required core does not bundle third-party executables. Optional adapters may use software the user installs and licenses separately:

- ExifTool — broad metadata diagnostics;
- `ffmpeg`/`ffprobe` — dates and frames of video containers macOS cannot open;
- osxphotos — possible Apple Photos query/export interoperability when it is preferable to custom code.

External tools never own PhotoArchiveKit's semantic truth, Live Photo logical-item completeness, keeper policy, or mutation authority.

## Development

The developer-only helper uses the existing tests and Python 3 from the development environment:

```bash
python3 scripts/maintainer.py status
python3 scripts/maintainer.py verify --check cli
python3 scripts/maintainer.py verify --full --resume
```

`status` reports Git changes, matching prior test receipts, remaining checks, and failed checks. By default selection uses changes relative to HEAD; use `--base REF` for committed changes. `verify` selects relevant existing checks and `--full` includes the required baseline (build, synthetic self-test, CLI privacy, public tree, diff and helper tests). During iteration, use `--check NAME` to run a specific check. `--resume` reuses only passed checks with identical public source contents, toolchain/environment and an unexpired per-check receipt; failed/skipped checks are not passes. The single local-only `.build/verification.json` holds bounded results (32 KiB, 90-day expiry), not raw test logs. Manual real-library/HDD/GUI verification remains separate.

To try the app without personal media, generate a sample library and point the app at a separate catalog:

```bash
swift run photoarchive-selftest --sample-library /tmp/photoarchive-sample
PHOTOARCHIVE_CATALOG=/tmp/photoarchive-sample/catalog.sqlite3 swift run photoarchive-review
```

GitHub does not host macOS 27 runners yet, so CI only runs the repository checks. Run the full verification locally before merging.

Keep changes small, preserve existing user data, and prefer synthetic/public fixtures over personal media.

Git history is the change log; this repository does not maintain a duplicate hand-written changelog or detailed roadmap document.

## License

PhotoArchiveKit is licensed under the [MIT License](LICENSE).
