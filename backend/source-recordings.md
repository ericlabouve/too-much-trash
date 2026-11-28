# Full sources and squeeze references

Contract 1 adds source-only squeeze capture to full recordings. Authenticated
`GET /api/v1/auth/me` advertises `squeeze_reference_contract_version: 1`.
Older clients/sources remain readable; a new client against an older server keeps
standalone squeeze exports. This does not enable the segmentation pipeline.

## Capture and identities

A cleanup walk, a Full Session Recording, and a squeeze each have a distinct UUID.
The installation ID scopes every join. Several full recordings can belong to one
walk. Stopping full recording does not stop the walk.

While full capture is active, each press creates a stable squeeze UUID and each
release closes its requested `[press - 3, release + 3]` interval. Overlapping
squeezes remain separate views of the same raw source. The phone stores one MP4
part stream and one set of sensor journals; it does not export/upload another
bundle for each squeeze. Outside full mode, existing 30-second/80-MiB standalone
capture remains unchanged. Full sources and their reference intervals do not have
that standalone cutoff. Full capture includes the available three-second rolling
history; stop waits for outstanding post-roll. Presses after stop is requested use
the standalone path. An interruption can truncate actual coverage.

The immutable `tmt-continuous-session-v1` manifest adds:

- `reference_contract_version: 1`, `squeeze_entries`, `requested_start`,
  `requested_stop`, actual source `start`/`end`, `stream_coverage`.
- Each squeeze: `id`, `recording_id`, optional `cleanup_session_id`, `source`,
  epoch `created_at`, uptime `press`, nullable `release`, requested `start`/`end`,
  nullable `reason`. Duplicate press callbacks reuse the held ID. Cancellation,
  stop while held, and recovery retain a null release and explicit reason.
- Raw `references.jsonl` rows keep `kind`, `phase`, `source`, `callback_uptime`,
  and `squeeze_id` where an event is associated. Stop/cancel/recovery are not
  measured physical release edges. A late unmatched callback may lack an ID.
- `reference_coverage` and `event_coverage` explicitly describe observed callbacks,
  **not verified negative ground truth**. No callback does not establish no grasp.

An unfinished recording is recovered only from committed parts/journals and
owner-local reference metadata. Recovery flags missing tails and preserves IDs;
a source receipt confirms a squeeze only if the finalized source contains it.
Finalized source bytes are never rewritten to reflect local display changes.

## Timing and camera geometry

All native timestamps use uptime seconds. IMU JSONL retains each sensor's native
`timestamp`, stream and values. Pose JSONL retains `timestamp`, `callbackUptime`,
camera-to-world matrix, quaternion, intrinsics, native image dimensions and
tracking state/reason. Existing JSON field casing is preserved. Intrinsics refer
to native camera pixels; each video part's `geometry` describes scaling/padding to
encoded pixels. There is no audio. Predictions/diagnostics remain independent
raw logs, not squeeze labels or a declaration of event coverage.

For new parts, `frame_timestamps[i]` is the accepted input frame's uptime and
`frame_pts[i]` is its actual MP4 presentation timestamp in seconds, ordered by
presentation. Browser `video.currentTime`/`requestVideoFrameCallback.mediaTime`
mapping still needs explicit edit-list testing; do not assume an unverified
browser timeline equals raw MP4 PTS. `frame_clock_mapping: encoded_pts_to_input_uptime_v1` requires
matching counts and finite increasing PTS. The camera encoder disables frame
reordering. Consumers must use this map, not assume `PTS == uptime - part.first`;
MP4 track/edit-list offsets can differ. Unavailable maps are explicitly unverified.

`native_clock_alignment: unverified` remains intentional: a common clock does not
measure camera exposure, sensor pipeline latency, or mechanical-button callback
delay. No calibration defaults or automatic negative labels are introduced.
Requested windows, available frames, per-stream coverage, gaps and tracking
failures must remain distinguishable. Recovered journals can extend beyond the
last surviving video frame. Do not invent frames or sensor samples.

## Archive reads and receipts

The existing `/continuous/{UUID}/transfer` begin/chunk/finish protocol remains
immutable and SHA-bound. One completed source causes one upload/storage charge;
its squeeze views share that verified receipt. Watch clip counts still count
squeeze UUIDs, not source files. A full-source upload failure cannot mark its
views synced. The 24h-confirmed/72h-final-attempt phone retention policy and
protection for active/OS-owned transfers apply to sources and derived caches.

Installation bearer endpoints:

- `GET /api/v1/continuous?offset=0&limit=100` (`tmt-recording-index-v1`).
- `GET /api/v1/continuous/{id}/metadata` (`tmt-recording-archive-v1`): immutable
  original manifest, file sizes/SHA-256s, bundle digest and current squeeze states.
  `exclusion_state_sha256` hashes the ID-ordered `{id, excluded, revision}` list
  using sorted-key compact JSON. Re-read metadata after copying: the same token
  means that exclusion set is unchanged; materializing a cache does not change it.
  This is not a lock on future exclusions or an atomic media-download transaction.
- `GET /api/v1/continuous/{id}/files/{name}`: raw bytes, Content-Length,
  `X-Content-SHA256`; verify both before promoting an archive copy.
- `GET /api/v1/squeezes`: source-bound entries including exclusions.
- `GET /api/v1/squeezes/{id}/files/{name}`: on-demand derived interchange bundle.

Private admin-cookie endpoints expose cross-installation reads without requiring
reviewers to depend on S3 paths:

- `GET /api/v1/admin/recordings`, `/cleanup-sessions`, `/squeezes`,
  `/recording-deletions`, with `offset`, bounded `limit`, `next_offset`.
- `GET /api/v1/admin/recordings/{installation}/{recording}` and
  `.../files/{name}`.
- `GET /api/v1/admin/squeezes/{installation}/{squeeze}/files/{name}` also reads
  preserved clips after a parent source is deleted.

Admin routes require the private admin proxy gate and authenticated admin cookie;
collector listeners deny them. Listings use ID ordering and offset pagination,
not a transactional snapshot/change feed. Reconcile full scans if records change
while scanning. Exclusions expose revision and updated time; clients should
re-read state before promoting a dataset. This is not an audit history API.

## Deletion and dataset meaning

Local squeeze Delete hides its row/cache only. Developer **Delete here and
backend** calls owner-scoped `DELETE /api/v1/squeezes/{id}`; the exact-ID response
acknowledges `excluded: true`, `exclusion_revision: 1`. Retries/reimports cannot
resurrect that view. Source media and raw callbacks stay intact. Deletion/exclusion
is neither a negative example nor permission to label that time range no-event.

Explicit parent deletion preserves each retained child before removing source
media. Local deletion exports independent bundles; an unsynced parent additionally
promotes them to the ordinary upload queue, retaining IDs. If preservation or
ordinary-upload bounds fail, keep the source and show failure. Backend deletion
runs bounded asynchronous preservation: DELETE returns 202 `preserving: true`
until a matching 200 `deleted: true`. Failed preservation returns 409
`source_preservation_failed` and retains the source. Restart resumes pending work.
Legacy parts without verified frame maps are retained on preservation failure.

Backend derived bundles (`tmt-derived-squeeze-v1`) contain video, filtered raw
IMU/poses, source UUID/digest, requested/actual coverage and exact output
`video_frame_map` (`pts` to `uptime`). They are caches/interchange artifacts, not
canonical research media; FFmpeg re-encodes selected frames at CRF18 and joins
parts. Native timing gaps may be compressed in preview video, so use the frame map.
Files are checksum-verified before the parent is deleted. Local materialized
bundles use passthrough video, the same explicit map, original part metadata and
`continuous_raw_timestamp_v1` JSONL; their compatibility upload manifest has
`schema_version: 1` and `complete: false` (not calibrated/ground truth).

The Data Reviewer owns final dataset directory layout, extraction policy,
additional labels and train/validation/test assignment. Preserve source digests,
owner/walk/source/squeeze IDs, exclusions, missing coverage and split provenance.
These changes do not rewrite existing datasets or reserved/golden sets.

## Direct cable import

Run on the Mac with local Docker access:

```sh
uv run --no-project python backend/api/tools/import_usb_episodes.py --device <UDID> \
  --origin <exact-origin> --installation <development-installation-ID>
```

`python3` in place of `uv run --no-project python` is equivalent.

The importer requires a trusted, unlocked, **wired** device and active development
installation. It copies app data read-only into temporary host storage, then imports
pending ordinary episodes, finalized continuous bundles, cleanup documents and
backend-exclusion tombstones. In-progress full recordings are skipped. Symlink/path,
size, manifest, owner and exact-origin checks apply. Local-only hidden views are
not sent as server exclusions. Native transfer handlers resume accepted chunks,
validate checksums and return the same receipts as Wi-Fi; repeat imports are safe.
Older walk revisions cannot overwrite newer server revisions.

The helper never edits/deletes phone files, writes phone receipts or changes the
queue. Reopening the app on its configured development network performs the normal
receipt-first reconciliation; USB alone does not deliver an acknowledgement back
to the app. Temporary disk space must accommodate the copied phone container and
one staged source. Physical cable verification is separate from synthetic resume
and snapshot-safety tests; do not erase valuable recordings to test this path.
