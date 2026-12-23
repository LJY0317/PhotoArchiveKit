#!/usr/bin/env bash
set -euo pipefail

cli="$(swift build --show-bin-path)/photoarchive"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
root="$fixture/synthetic-private-folder"
catalog="$fixture/catalog.sqlite"
mkdir "$root" "$root/existing-review"

require_field() {
  local key="$1" expected="$2" actual
  actual=$(plutil -extract "$key" raw -o - -)
  if [[ "$actual" != "$expected" ]]; then
    printf 'Expected %s=%s, got %s\n' "$key" "$expected" "$actual" >&2
    exit 1
  fi
}

require_no_private_path() {
  if grep -Fq 'synthetic-private-folder' "$@"; then
    printf 'Agent output exposed the synthetic private path\n' >&2
    exit 1
  fi
}

require_no_match() {
  local pattern="$1"
  shift
  if grep -Eq "$pattern" "$@"; then
    printf 'Unexpected pattern in agent output: %s\n' "$pattern" >&2
    exit 1
  fi
}

require_failure() {
  local exit_code=0
  "$cli" "$@" > "$fixture/stdout" 2> "$fixture/stderr" || exit_code=$?
  if [[ "$exit_code" != 1 || -s "$fixture/stdout" || ! -s "$fixture/stderr" ]]; then
    printf 'Expected a CLI error on stderr with exit status 1\n' >&2
    exit 1
  fi
}

"$cli" --help > "$fixture/help"
grep -F 'photoarchive root --help' "$fixture/help" >/dev/null
"$cli" root --help > "$fixture/root-help"
for action in list add role enable disable remove inspect init; do
  "$cli" root "$action" --help | cmp -s "$fixture/root-help" -
done

"$cli" root inspect --json "$root" | require_field status absent
"$cli" root init --agent-json "$root" | require_field status wouldCreate
test ! -e "$root/.photoarchive-root"
"$cli" root init --apply --agent-json "$root" | require_field status created
"$cli" root init --apply --json "$root" | require_field status present
"$cli" root inspect --agent-json "$root" | require_field schemaVersion 1

"$cli" root add --agent-json --catalog "$catalog" "$root" > "$fixture/add.json"
require_no_private_path "$fixture/add.json"
root_id=$(plutil -extract rootID raw -o - "$fixture/add.json")
"$cli" root list --agent-json --catalog "$catalog" | require_field 0.rootID "$root_id"
"$cli" root disable --agent-json --catalog "$catalog" "$root_id" | require_field state inactive
"$cli" root enable --json --catalog "$catalog" "$root_id" | require_field state active
"$cli" root role --agent-json --catalog "$catalog" "$root_id" archive | require_field usageRole archive

require_failure duplicate-review --refresh --no-progress --catalog "$catalog" \
  --archive "$root" --output "$root/existing-review" --agent-json
grep -Fxq 'error: Duplicate review output already exists.' "$fixture/stderr"
require_no_private_path "$fixture/stdout" "$fixture/stderr"
require_failure duplicate-review --refresh --no-progress --catalog "$catalog" \
  --archive "$root" --output "$root/existing-review" --json
grep -Fq 'synthetic-private-folder' "$fixture/stderr"

require_failure root list --invalid="$root" --agent-json
require_no_private_path "$fixture/stdout" "$fixture/stderr"
require_failure root add --catalog "$catalog" "$root/missing" --agent-json
require_no_private_path "$fixture/stdout" "$fixture/stderr"
mkdir "$root/malformed-marker"
printf '%s\n' 'invalid marker' > "$root/malformed-marker/.photoarchive-root"
require_failure root inspect "$root/malformed-marker" --agent-json
require_no_private_path "$fixture/stdout" "$fixture/stderr"
require_failure root disable --json --agent-json --catalog "$catalog" "$root_id"
"$cli" root list --agent-json --catalog "$catalog" | require_field 0.state active
"$cli" root remove --agent-json --catalog "$catalog" "$root_id" | require_field mediaFilesModified false


diag_catalog="$fixture/diagnostics.sqlite"
missing_catalog="$fixture/missing-catalog.sqlite"
"$cli" doctor --agent-json --catalog "$missing_catalog" > "$fixture/doctor.json"
require_no_private_path "$fixture/doctor.json"
require_field scanDiagnostics.catalogState missing < "$fixture/doctor.json"
test ! -e "$missing_catalog"
require_failure doctor --agent-json --invalid="$root"
require_no_private_path "$fixture/stdout" "$fixture/stderr"

printf '%s' 'synthetic invalid photo' > "$root/synthetic-private-media.jpg"
"$cli" scan --agent-json --summary --no-progress --catalog "$diag_catalog" "$root" > "$fixture/summary.json"
require_field command scan < "$fixture/summary.json"
require_field summary.resourceCount 1 < "$fixture/summary.json"
require_field reasonCounts.metadata_probe_failed 1 < "$fixture/summary.json"
require_no_private_path "$fixture/summary.json"
require_no_match 'synthetic-private-media[.]jpg' "$fixture/summary.json"
require_no_match '"(resources|livePhotos|exactDuplicateGroups|sessionID)"' "$fixture/summary.json"

"$cli" doctor --agent-json --catalog "$diag_catalog" > "$fixture/doctor.json"
require_field scanDiagnostics.catalogState observed < "$fixture/doctor.json"
require_field scanDiagnostics.latest.summary.resourceCount 1 < "$fixture/doctor.json"
require_field scanDiagnostics.candidates.0.code metadata_probe_failed < "$fixture/doctor.json"
require_field scanDiagnostics.candidates.0.alsoObservedInPreviousComparableScan false < "$fixture/doctor.json"
require_no_private_path "$fixture/doctor.json"
require_no_match 'synthetic-private-media|diagnostics[.]sqlite|"scope"|"sessionID"' "$fixture/doctor.json"
if plutil -extract scanDiagnostics.previousComparable json -o - "$fixture/doctor.json" >/dev/null 2>&1; then
  echo 'First observation must not have a comparison' >&2; exit 1
fi

"$cli" plan --agent-json --summary --no-progress --catalog "$diag_catalog" "$root" > "$fixture/plan-summary.json"
require_field command plan < "$fixture/plan-summary.json"
require_no_match '"items"' "$fixture/plan-summary.json"
"$cli" doctor --agent-json --catalog "$diag_catalog" > "$fixture/doctor.json"
require_field scanDiagnostics.previousComparable.summary.resourceCount 1 < "$fixture/doctor.json"
require_field scanDiagnostics.delta.resourceCount 0 < "$fixture/doctor.json"
require_field scanDiagnostics.candidates.0.alsoObservedInPreviousComparableScan true < "$fixture/doctor.json"

"$cli" scan --fresh --agent-json --summary --no-progress --catalog "$diag_catalog" "$root" >/dev/null
"$cli" doctor --agent-json --catalog "$diag_catalog" > "$fixture/doctor.json"
require_field scanDiagnostics.latest.metadataCacheEnabled false < "$fixture/doctor.json"
if plutil -extract scanDiagnostics.previousComparable json -o - "$fixture/doctor.json" >/dev/null 2>&1; then
  echo 'Fresh and cached scans must not be compared' >&2; exit 1
fi

"$cli" organize-plan --agent-json --summary --no-progress --catalog "$diag_catalog" "$root" > "$fixture/organize-summary.json"
require_field command organize-plan < "$fixture/organize-summary.json"
require_no_match '"items"' "$fixture/organize-summary.json"
mkdir "$fixture/archive-destination"
"$cli" root init --apply --agent-json "$fixture/archive-destination" >/dev/null
"$cli" archive-plan --agent-json --summary --no-progress --catalog "$diag_catalog" --to "$fixture/archive-destination" --output "$fixture/plan.json" "$root" > "$fixture/archive-summary.json"
require_field command archive-plan < "$fixture/archive-summary.json"
plutil -extract durationMilliseconds raw -o - "$fixture/archive-summary.json" >/dev/null
plutil -extract peakProcessRSSMiB raw -o - "$fixture/archive-summary.json" >/dev/null
test -s "$fixture/plan.json"
require_no_match '"items"' "$fixture/archive-summary.json"
require_failure scan --summary --catalog "$diag_catalog" "$root"
require_failure quarantine --summary --agent-json --catalog "$diag_catalog" "$root"

# All mutations below concern disposable synthetic diagnostics, never media or real catalogs.
sqlite3 "$diag_catalog" "UPDATE scan_observations SET observed_at=0"
"$cli" catalog export --output "$fixture/snapshot.jsonl" --catalog "$diag_catalog" >/dev/null
test -s "$fixture/snapshot.jsonl"
sqlite3 "$diag_catalog" "PRAGMA wal_checkpoint" >/dev/null
"$cli" doctor --agent-json --catalog "$diag_catalog" | require_field scanDiagnostics.catalogState not_observed
"$cli" scan --agent-json --summary --no-progress --catalog "$diag_catalog" "$root" >/dev/null
test "$(sqlite3 "$diag_catalog" 'SELECT count(*) FROM scan_observations')" = 1
sqlite3 "$diag_catalog" "
WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<70)
INSERT INTO scan_sessions(id, started_at, completed_at, status, root_count)
SELECT printf('synthetic-observation-%03d',i),0,0,'complete',1 FROM n;
INSERT INTO scan_observations(session_id, observed_at, scope, payload)
SELECT s.id, o.observed_at-1, o.scope, o.payload
FROM scan_sessions s CROSS JOIN scan_observations o WHERE s.id LIKE 'synthetic-observation-%';"
"$cli" scan --agent-json --summary --no-progress --catalog "$diag_catalog" "$root" >/dev/null
test "$(sqlite3 "$diag_catalog" 'SELECT count(*) FROM scan_observations')" = 64
test "$(sqlite3 "$diag_catalog" "SELECT count(*) FROM scan_sessions WHERE id LIKE 'synthetic-observation-%'")" = 70

sqlite3 "$diag_catalog" "INSERT INTO scan_sessions(id, started_at, completed_at, status, root_count)
VALUES ('synthetic-failed-session', strftime('%s','now')+1, strftime('%s','now')+1, 'failed', 1)"
"$cli" doctor --agent-json --catalog "$diag_catalog" > "$fixture/doctor.json"
require_field scanDiagnostics.latestRecordedSessionStatus failed < "$fixture/doctor.json"
require_field scanDiagnostics.candidates.1.code latest_scan_not_completed < "$fixture/doctor.json"

# An injected local-only key cannot cross the agent output boundary.
sqlite3 "$diag_catalog" "UPDATE scan_observations SET payload=CAST(replace(CAST(payload AS TEXT),'metadata_probe_failed','synthetic-private-folder') AS BLOB)"
"$cli" doctor --agent-json --catalog "$diag_catalog" > "$fixture/doctor.json"
require_field scanDiagnostics.catalogState unavailable < "$fixture/doctor.json"
require_no_private_path "$fixture/doctor.json"
sqlite3 "$diag_catalog" 'DROP TABLE scan_observations'
"$cli" doctor --agent-json --catalog "$diag_catalog" | require_field scanDiagnostics.catalogState not_observed
test "$(sqlite3 "$diag_catalog" "SELECT count(*) FROM sqlite_master WHERE name='scan_observations'")" = 0

"$cli" similar --agent-json --no-progress --catalog "$fixture/similar.sqlite" "$root" > "$fixture/similar.json"
require_field filesModified false < "$fixture/similar.json"
require_no_private_path "$fixture/similar.json"
require_failure similar --summary --catalog "$fixture/similar.sqlite" "$root"

printf 'CLI privacy, root, aggregate diagnostics and retention checks passed.\n'
