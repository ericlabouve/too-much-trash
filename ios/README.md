# iPhone app

Local recordings expire 24 hours after a verified upload receipt, or become eligible for a final sync attempt 72 hours after recording. Cleanup runs on launch, foreground return and periodic foreground checks. The final attempt checks for a backend receipt before sending and preserves recordings and staging while a transfer is active. A verified upload starts the 24-hour window. An unsuccessful final attempt permits local deletion. Cleanup waits if the recording’s account is inactive or the server asks the app to retry later. Old receipts without confirmation times get a one-time 24-hour grace period after upgrade. Launch also clears abandoned recordings that have been untouched for 72 hours. If iOS suspends the app, cleanup resumes when it next runs in the foreground. On the Dashboard, touch and hold a video card and choose Delete to remove a local recording after confirmation while sync is idle. This removes the video and sensor files from the phone. Backend originals remain available.

When a development login connects to a backend that supports deletion, touch and hold a synced video card and choose **Delete here and backend**. After confirmation, the app keeps its local copy until it receives the backend’s matching deletion receipt.

New users enter the two-word invite directly on registration, with no redundant Login/Continue button. Returning credentials are validated by the backend before automatically opening capture. Failed saved-credential validation offers Retry connection. An already-validated active session can continue recording through temporary network loss. Session identity is the installation at its original server origin and persists across relaunch and camera/dashboard navigation. The app disables the idle timer across all screens while it is active.

After authorization, the app uses an ARKit rear-camera session. The intended episode spans three seconds before a press, the hold, and three seconds after release; consecutive presses create separate, potentially overlapping episodes. Camera and motion access may be requested. Requires iOS 17.2 or later. On 2026-11-01 the user reported that the physical volume button showed a recording cue and an episode uploaded on an iPhone 15 Pro; timing, stream completeness, and repeatability still require validation. Apple documents capture-button events for apps actively using an AVCaptureSession; compatibility with an ARKit-only session is not guaranteed. The onscreen hold control is diagnostic, not a substitute for the mounted harness. Capture-event callbacks have no hardware-edge timestamp, so recorded button times are callback times with unmeasured latency.

Legacy video-only MOV originals and new episode folders live in Application Support/PrivateCaptures, outside Photos and the Files browser. Each new episode contains a video-only 960 × 720 MP4, timestamped IMU and pose JSONL files, and a manifest with calibration, clock, tracking and gap metadata. The live preview and ARKit tracking use native camera frames. The manifest maps native camera pixels to the encoded frame, including any padding. Origin+installation subfolders, backup exclusion and protection available after first device unlock keep session data private while allowing admitted background transfers. Upgrade moves legacy Documents/Captures intact when safe; conflicting locations or corrupt manifests are preserved and block unsafe overwrites. Unowned originals are never silently reassigned to a new installation.

The camera has a Dashboard button, a transparent double-ring record control, and no admin/upload menu or instruction footer. Dashboard has Back to camera, aggregate sync progress/status, two-column inline video players with native scrubbing/fullscreen controls and per-video sync indicators, and End Session. Its Admin dropdown is in the header beside End Session. Synced means the backend accepted the original and committed its receipt, not that processing finished or succeeded. Backend previews are not validated research labels.

Sync starts automatically after queueing completed recordings, connectivity recovery, foreground/relaunch and periodic checks. File-backed background URLSession transfers allow ordinary suspension subject to iOS scheduling; force-quitting pauses delivery until reopening. When the server advertises `resumable_episode_contract_version:1`, episodes use independently acknowledged chunks. New transfers can negotiate 4 MiB chunks and keep up to four chunks in flight. When two episodes are ready, each gets two of those slots. Each acknowledgement opens a slot for the next missing chunk. Older servers and existing 1 MiB transfers use the original layout. After interruption, the app asks which chunks are retained and retries only missing chunks. Chunks are retried whole, not by byte offset. Server staging expires after seven days without activity, after which upload restarts from the retained phone originals. Older episode servers use the original whole-request upload. Both paths currently have a 200 MiB aggregate episode limit; oversized episodes remain locally blocked for attention. The persisted capture UUID supplies Idempotency-Key; by-client receipt lookup, UUID echo, original byte size and the digest of all four files are checked before persisting Synced. Exact retries cannot duplicate accepted captures or charge quota twice. Automatic uploads require authenticated media_contract_version:1, and episodes also require episode_contract_version:1. Retry backoff/Retry-After preserve local originals. iPhone background/relaunch and network-interruption behavior still requires physical validation.

End Session requires a destructive confirmation. Unsynced or untracked recordings trigger an explicit permanent-loss warning, available ETA and Keep uploading / End & Delete choices. The app journals End intent in Keychain, cancels/waits for owned uploads, requests idempotent self-revocation with its strong refresh proof, and checks the returned installation UUID/revoked flag. Only after matching server acknowledgement does it delete current-session originals/staging/queue and remove credentials, returning to registration. Already-accepted backend originals remain. Failed End retains remaining files/credentials and offers retry; a revocation-confirmed journal resumes cleanup after crashes without auto-login. Other sessions' files are not erased. Deleting the app removes its private local data; offloading retains it. Explicit exports outside the app cannot be cleaned up by the app.

Registration requires two BIP-39 English invite words. Type into the two readable boxes or paste the full phrase into either box to fill both. A space after the first typed word advances focus; pasting never auto-submits. More than two pasted words are retained for correction, not silently discarded. Large accessibility text stacks the boxes. The backend validates the word list and accepts capitalization and repeated whitespace; client parsing preserves case. There is no older-code entry or device-name field. One **Register** button submits without an installation name, allowing the backend's existing default label; errors remain visible after failed attempts, without a redundant introductory status. Keep live invite words out of screenshots and logs. Two words are an explicitly accepted private-pilot guessability tradeoff, not a replacement for strong installation credentials.

## Access and private admin behavior

Older opaque invite codes are no longer accepted for enrollment. Existing installations and their credentials are unchanged; no records are deleted or revoked by this format change.

Access/refresh credentials are persisted in origin-scoped Keychain items using `WhenUnlockedThisDeviceOnly`, without iCloud synchronization. Background uploads also give their authenticated requests to the system-managed URLSession transfer service. No shared secret, App Attest, native passkey registration, or credential logging is used. Only non-secret server origins are stored in preferences. Credential-bearing requests refuse redirects and use normal system TLS validation. Collector and optional private admin settings accept HTTPS root origins only, with no embedded username/password, path, query, or fragment; the two origins must differ, including by port when sharing a hostname.

Registration calls `POST /api/v1/auth/enroll`, saves the returned per-installation credentials, then validates `GET /api/v1/auth/me`. It never automatically retries enrollment. A lost enrollment response or failed Keychain write may mean the single-use invite was consumed: keep the entered invite in the form and ask the administrator for help if retry is rejected. The server alone validates and consumes invites.

Expired access refreshes through `POST /api/v1/auth/token`. An `access_invalid` response gets one refresh retry; `access_revoked` never refreshes, and `refresh_invalid` requires administrator help or a new invite. Network/5xx failures offer retry without deleting credentials or captures. Rate limits respect `Retry-After`. Clock estimates are advisory; the backend decides credential validity.

Production collectors do not need Tailscale. **Admin login** and **Server addresses**
appear only after a private HTTPS endpoint returns the exact approved admin
service/version identity. The app checks its configured/retained origins plus
the known production and development app nodes concurrently, so a stale saved
collector address cannot by itself hide a reachable admin menu. This never
changes the capture server, credentials or queue owner. Public health and HTTP
localhost discovery cannot grant admin controls. Foreground probes repeat every
three seconds after each check; suspension hides the menu, and login revalidates
the private endpoint. On the camera screen, open Dashboard to access Admin.
Tailnet reachability reveals controls; the browser still requires admin sign-in.

The settings sheet lists reachable Too Much Trash app servers. It requests the
curated `/api/v1/admin/servers` catalog from a verified private HTTPS admin, accepts
only bounded compatible same-tailnet HTTPS app-node records, and separately checks
each node's admin identity. This is an app-server directory, not arbitrary tailnet
peer enumeration or a Tailscale credential embedded in the client. Catalog failure
keeps valid admin access and known-node choices available; manual addresses remain
editable. Refresh checks again. Selecting a row only fills the fields; Save makes
the explicit switch, preserving other origins' sessions and videos. The catalog
requires the corresponding backend Caddy deployment and is blocked on public
collector listeners.

The capture screen supports portrait and landscape orientations. Episode windows stop at 30 seconds including pre- and post-roll; a truncated hold or post-roll is marked incomplete. During recording, finalized video-segment sizes and written sensor bytes trigger an earlier safe shared cutoff before the 80,000,000-byte bundle budget is exceeded. Whole-segment charging and a packaging reserve make the cutoff conservative; detection waits for segment finalization, and overflow is retained privately. Passthrough export preserves encoded frames, and a final exact bundle-size guard prevents publishing oversized output. If export cannot satisfy the limit, partial source data remains on the phone and needs attention. Backgrounding or a camera interruption preserves available data as incomplete; crash recovery remains to be validated. The sensor overlay appears only for backend-verified development installations and is not part of exported video. No inference or labeling runs on the phone. ARKit poses are estimates and can be limited or unavailable. Until clock alignment and coverage are validated on actual hardware, episode manifests mark recordings incomplete/unverified.

## Development

The approved production collector origin is
`https://too-much-trash.mongoose-bonito.ts.net` on standard HTTPS 443, shared
with the website. Its private admin origin remains the same hostname on port
8443. The client supports this pair through its existing HTTPS configuration;
the API paths are appended to the collector root. Fresh installations now default
to production. Existing saved configuration wins; changing environments requires
an explicit choice and separate origin-scoped enrollment.

The laptop runs one development stack. Simulator can use `http://localhost:8082`
or `https://too-much-trash-eric-dev.mongoose-bonito.ts.net:10000` for capture.
Admin uses `https://too-much-trash-eric-dev.mongoose-bonito.ts.net:8443` with
either collector route; its cookies require HTTPS. Device/Release collector
access always uses HTTPS. The server picker offers reachable development and
production choices plus the Simulator's explicit localhost toggle, requiring
Save before switching. The app no longer automatically falls back to localhost
when Tailscale is unreachable; it retains the selected collector. Local HTTP
reachability alone does not grant admin controls. Laptop development data and
Mac mini production data remain separate.

Local mode permits HTTP only for localhost in Debug Simulator. A private HTTPS
admin can be paired with that HTTP collector. Legacy localhost admin settings
remain readable, but cannot establish the designated HTTPS admin identity.
Physical/Release builds retain normal TLS and have no localhost ATS exception.
Credentials and queued files remain origin-scoped even when two routes reach the
same backend: selecting a new origin requires its own enrollment and never adopts
old credentials/videos. Switching does not End Session; returning to an old
origin can reuse its credentials after validation. Retired development volumes
and credentials are preserved by the backend and were not migrated into the
remaining stack. Authn/authz redesign remains separate.

Use the backend documentation for the development app node, routing and Compose runtime. Regular enrollment requires an invitation; development enrollment uses its separate scoped key.
Preserve existing Simulator Keychain/queues and saved origins during updates.

Install XcodeGen (`brew install xcodegen`), run `xcodegen generate` in this directory, and open `TooMuchTrash.xcodeproj` from the same checkout. Edit `project.yml` for project configuration; generated Xcode projects are ignored by Git.

Run the `TooMuchTrash` scheme. Unit tests cover capture hold/release races, Keychain roundtrip and isolation, onboarding validation, revoked/invalid/offline/refresh/enrollment failures, strict admin identity checks, safe HTTPS origins, multipart upload contract, queue durability and identity isolation. UI tests check registration, camera/dashboard navigation, nondestructive End confirmation, admin controls and relaunch. No mock authorization bypass is built into the app. A simulator has no usable rear capture camera, so recording and hardware events require an iPhone. `NativeSessionIntegrationTests` is opt-in: it requires explicitly approved private invite.json/sample.mov fixtures in the app's temporary native-session-fixture directory, a unique Keychain namespace, and isolated private queue. Ordinary runs skip it when fixtures are absent; never provision live user credentials for it.

Real Keychain tests require Xcode's normal simulator ad hoc signing; an entirely unsigned simulator app cannot access Keychain. This uses no paid membership or developer certificate and does not sign or distribute an iPhone build. Example simulator test flags: `CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-`. Hardware compilation can use `CODE_SIGNING_ALLOWED=NO` until device signing is explicitly configured.

## iPhone validation

Use Xcode's paired wireless device deployment when available, configure administrator-provided URLs, and register with a live invite. Verify the physical trigger with the phone mounted in the harness:

- The rear preview appears immediately after permission is granted.
- Holding the harness-actuated volume button starts an episode; releasing it starts the three-second post-roll. Confirm both events are detected reliably in the ARKit preview. This is a release requirement, not yet validated.
- A quick press/release does not leave recording running.
- A second press during post-roll creates a separate overlapping episode.
- The onscreen hold button exercises the same episode logic for diagnostics only; it cannot replace the harness trigger.
- Backgrounding or locking during recording ends it; foregrounding restores the preview.
- Review the saved clip on Dashboard and check playback, fullscreen controls, portrait orientation, and duration.
- Denying camera permission shows an Open Settings action and disables recording.
- Relaunch validates saved credentials without requiring another invite.
- Disconnecting the network offers retry and retains credentials and queued videos.
- Revoking the installation blocks access and requires administrator help/new invite.
- Record offline, reconnect and verify automatic upload, per-video Synced, aggregate progress and relaunch durability.
- On a test installation, verify End Session's unsynced warning and scoped cleanup after backend acknowledgement.
- Without tailnet connectivity, Admin login stays hidden. With authorized connectivity, it opens only the private browser portal.

Simulator checks and injected API contract tests do not establish live backend integration, deployment exposure, physical capture, or hardware button behavior. No signing/distribution or live Funnel activation is performed by this implementation.

### Private HTTPS integration checkpoint — 2026-10-10

The Simulator app accepted the private pilot's configurable collector/admin HTTPS origins. Its native private-admin identity probe passed using normal TLS, revealed **Admin login**, and handed off to Safari, where the private admin gate rendered without a certificate warning. No admin sign-in was attempted. With an approved short-lived, low-quota invite, a temporary native XCTest passed real `AccountSession.register`, `LiveCollectorAPI`, Keychain storage, and fresh-session `/me` validation. Normal app relaunch reached capture using saved credentials; after backend revocation, another relaunch showed rejected/revoked access and did not open capture. The temporary harness and Simulator invite file were removed; credentials were not printed. Live app upload and physical camera/button behavior remain unverified. The private pilot requires authorized tailnet connectivity on test devices; Funnel remains disabled. A future server migration must use explicit configuration and preserve existing queues' origin/installation ownership.

### Local native session checkpoint — 2026-10-12

The approved native Simulator test passed real enrollment/Keychain, automatic file-backed background upload, deliberately lost acknowledgement recovery through by-client lookup without retransmission, an explicit keyed duplicate returning the same media ID, and End Session revocation/local cleanup including an unfinished unsynced file. Backend audit confirmed one quota charge, retained byte-identical original and untouched operator installation. Private secret/video fixtures were removed. This is a temporary test identity, not a separate product concept. Real cellular outages, OS suspension scheduling, camera capture and physical buttons remain iPhone validation.

Segment joins preserve exact container discrepancies and accepted source-frame timestamps. A sub-frame join with continuous source cadence is reported separately from a missing-frame gap; unknown cadence remains unverified. This classification does not establish cross-sensor clock alignment.


### Apple Watch companion

The paired Watch displays the iPhone's cumulative recorded-clip score, sync progress, last-known quota and connectivity. The score counts recorded attempts, not verified pickups, and is seeded from clips still in the installation's local queue when this feature is first enabled; older recordings already cleaned up cannot be reconstructed. Normal retention does not reduce it. The Watch can request a sync or confirm deletion of the latest locally available clip; development sessions can also request backend deletion where supported. The iPhone validates the clip identity again before deleting, and must be reachable for actions. Quota is refreshed from the backend periodically; stale state is timestamped. Foreground Watch alerts indicate quota thresholds of 10% and 0%; background notification delivery is not implemented. Development sessions show unlimited quota.

Validation status (2026-11-11): signed iPhone and Watch builds succeeded; the Watch app installed on a physical Apple Watch SE running watchOS 10.6.2, and the user confirmed the dashboard opens. Live score updates, upload progress, connection changes, quota thresholds, Sync now, and both Undo deletion paths still require end-to-end validation. The verified setup and USB deployment procedure is maintained in `.agents/skills/iphone-agent/references/watch-deployment.md`.

### Cleanup walks

The Watch opens on a dedicated green circular leaf button labeled “Press to start cleanup walk.” Pressing runs a three-second 3–2–1 countdown before requesting workout startup; successful startup opens the dashboard. Leaving the screen or backgrounding cancels a pending countdown. The Actions page lists Sync now, Undo last, then Stop cleanup walk; stopping requires confirmation and returns to the leaf screen. Starting requires permission to save workouts in Health; ending finishes the workout and saves it locally in Health. These are explicit user actions, independent of recording individual clips. The user should end the walk when cleanup is finished; closing the iPhone app does not end it automatically. Workout records are not included in our backend uploads.

The Watch declares HealthKit and `workout-processing` to support its dashboard during an actual walking workout. This requires newly provisioned HealthKit-enabled device signing profiles for the Watch target. On 2026-11-13, the signed device build passed with HealthKit enabled using the existing free Personal Team. The updated companion and Watch apps were installed in place through the verified USB relay. The Watch display name is TooMuchTrash and its icon reuses the dashboard’s smiling leaf. Physical workout permissions, start/end behavior, saving, and wrist-wake persistence remain unverified.

## R59 alpha and full recordings

The camera runs the pinned `jaw-r59-independent-motion-alpha1` detector in shadow
mode at 15 Hz. Final events briefly flash SQUEEZE or RELEASE. Manual volume-button
recording remains authoritative and unchanged; UI overlays never enter video.
Raw accelerometer (including gravity) and gyro samples retain native axes/rates.
The hardware-statistics overlay is intentionally removed from the camera UI.

The native C++ wrappers compile the audited sources in `ml/experiments/jaw-trigger/alpha/runtime`.
Weights stay private. Before building an alpha-enabled app, run:

```sh
python3 ios/scripts/stage_jaw_alpha.py /absolute/private/alpha-package
xcodegen generate --spec ios/project.yml
```

The staging script verifies the package against the tracked selection and copies
only its three model JSONs into ignored `ios/AlphaPrivate/runtime/`. A checkout
without these assets still builds; the detector reports unavailable and manual
capture/full recording remain usable. Never bundle conformance clips or test data.

**Start Full Session Recording** explicitly starts continuous capture and creates a
cleanup walk only if none is active. Opening the camera never starts it. Confirming
**Stop Full Session Recording** finalizes only that recording; the cleanup walk
remains active, and another full recording can join it. Cancel keeps recording.
Dashboard remains accessible during full recording and includes a confirmed Stop
control. Opening it keeps foreground video/sensor capture running; iOS background
or interruption still ends camera capture automatically. With a backend advertising
`squeeze_reference_contract_version: 1`, volume holds create stable squeeze views
of the full source, without duplicate video/sensor exports or uploads. Outside
full capture (or with an older server) they create ordinary pre/hold/post-roll
episodes. See [the source/reference contract](../backend/source-recordings.md). Full sessions preserve consecutive 960×720 MP4
parts (no audio), IMU, poses/intrinsics, manual reference callbacks, independent
model predictions, diagnostics and `session.json`. Native monotonic timestamps
map parts and streams; file boundaries do not reset the model. There is no total
30-second/80-MB episode cutoff for full sessions. Backgrounding/interruption ends
the camera session, preserving available data; recording cannot continue in iOS
background camera suspension.

Finished full recordings upload automatically over a separate resumable contract.
A matching recording ID, bundle SHA-256, byte count and completion receipt are
required before recording a local upload acknowledgement. Background chunk tasks
use the existing disk-backed URLSession. Pending parts survive restart; interrupted
manifests are explicitly flagged as recovered, with possible missing unclosed tails.
Confirmed copies expire after 24h; pending finalized sessions get a final resumable
attempt at 72h before clearing. Active recordings and OS-owned transfers are
protected. Unsupported servers retain the full recording pending a backend update.

Physical iPhone checks on 2026-11-27 matched all six private conformance fixtures
(705 frames, identical events, maximum score error 1.4e-17). A short live check
produced complete 960×720/no-audio video and raw streams, with inference p95 about
5.8 ms and sensor age about 10 ms. Direct NV12-luma conversion preserves full view
and native landscape orientation; it differs from the recorded-media PyAV resize
by about 1.7/255 mean pixel error in the checked scene. This is preprocessing and
implementation evidence, **not** measured field event accuracy or long-run thermal
validation. The 61 reserved test clips remain untouched.

## Camera configuration and cleanup context

Dashboard **Admin → Camera view** contains persistent local controls for frozen
model predictions and the Full recording button. The model picker shows the
frozen name, date and predicted events; R59 is currently the only shipped model.
Disabling predictions stops the detector. Disabling the Full recording button
hides the control without removing an active recording's Stop action. The page
is reserved for additional camera options. Admin reachability gates this page;
settings persist when the network is disconnected.

Dashboard **Menu → Cleanup session** is available to ordinary and development
sessions. Start/stop a cleanup walk, name it, describe the event, mark its location,
and configure walking-route recording. Watch and phone share stable session IDs;
Watch start/stop commands are queued durably and de-duplicated, including a stop
that arrives before its start. Phone start/stop also publishes the walk state to
the Watch. HealthKit metrics remain on the Watch/in Health. Starting camera capture
still requires the phone camera screen to be foregrounded.

New phone walks open a form with Mark current location and Record walking route
preselected; either can be disabled before Start. Permission is requested when
starting with either selected, or later using Mark current location/enabling route. When-in-use permission plus explicit active-route background
updates supports walking with the phone screen off; force-quit/relaunch can leave
gaps. On relaunch, open Cleanup session to resume a previously enabled route.
Accuracy, timestamps and interruption notes accompany the stored points. Metadata
is durably saved per collector/installation, revision-synced to the backend, and
linked from pickup/full-recording manifests for later dataset labeling. Unsaved
text must be committed with Save details. Stopping a walk stops route collection.

The account action is labeled **Sign out**, distinct from **Stop cleanup walk**.
Sign-out bounds its waits for upload cancellation, server acknowledgement and
background-task enumeration. A timeout preserves local data and its recovery
journal and offers Retry sign-out. Late network replies cannot resume deletion.
Cleanup details and route preferences are visible before the first walk starts;
the starting location is requested when the walk begins.

### Full Session Recording dashboard

Dashboard lists **Full Session Recordings** as rows, with duration, upload status
and related clip count. Open a row to see its **Session Squeeze Event Recordings**.
New squeeze manifests store `full_session_recording_id` at trigger press, separately
from `cleanup_session_id`. Historical manifests are never rewritten; old associations
use matching walk IDs and press timestamps within the recording interval.

Long-press a full recording for local Delete. Synced developer recordings also
support **Delete here and backend** when the server advertises support. Keep local
files until the authenticated backend acknowledges the exact recording ID. Protect
active/finalizing journals, uploads and OS-owned transfers. Both deletion choices
preserve sibling squeeze clips and cleanup-walk metadata. Normal 24h/72h retention
still applies; after a full recording expires locally, its clips remain in the
separate squeeze-recordings list until their own retention deadline.


Starting a Full Session Recording without an active walk opens the cleanup form.
Cancel starts neither a walk nor a recording. Start walk & full recording saves the
name/description/location choices, dismisses the form, then starts capture when the
camera is ready. An existing walk is reused directly; stopping full capture leaves
it active. Full recordings are grouped under their walk, newest first.

The compact cleanup form shows a cloud in the upper left: pulsing while metadata
is pending/syncing, red after a failed sync and blue after acknowledgement. Draft
walks show a neutral cloud. The description initially takes one line, expanding to
three; there is no inline Details synced label. A route point is one timestamped GPS
sample; an empty active route now says Waiting for the first GPS location.

Tombstone-backed DELETE requests retry once after transient network failure using
a fresh foreground connection pool, retaining the same identity and credentials.
Other requests (especially invite enrollment) do not gain this retry. Failed deletion
preserves the local recording and reports a network code separately from server or
response errors. Debug inspection can check health GET and deletion-route OPTIONS
without modifying recordings; never use a user's real recording as a test delete.


Marked locations display a cached city/area name from Apple reverse geocoding
(MapKit on iOS26+, Core Location fallback on supported earlier versions). Country-only/state-only results and failed or offline lookups use the GPS
coordinates as the display fallback. A readable label must include a city or
neighborhood; old unverified cached labels are ignored and can be looked up again.
Lookup is bounded, throttled and performed for marked points, never for each route
sample. Labels are an owner-scoped local display cache in cleanup-place-names.json;
the original coordinates, accuracy and timestamps remain the backend research data.
Late results cannot rename another owner or a newly marked point.

New Watch-started walks also request initial location marking and route collection.
The paired phone needs granted location access and foreground activation to begin
or resume its When In Use location service. Stopping full recording leaves the walk
and its route active; stopping the walk ends route capture. Phone forms keep the
location options preselected while preserving existing walks' saved choices.
