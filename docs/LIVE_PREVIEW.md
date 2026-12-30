# Experimental live preview on Mac

Live STT is also configurable under **Settings → Live STT** in the library.
See [supported providers and applying settings](PROVIDERS.md#live-stt).
After the first UI save, the registry controls the active profile;
the earlier `live-stt.json` remains a copy of the original settings.

## Monitoring in the web library

Open `http://127.0.0.1:20001` on the Mac and select **Live**.
The screen shows the actual audio source, received audio duration, live text,
both STT states, and events. If the frame counter does not change for more than
five seconds, a stream-paused message appears. Server transmission of live text
does not prove that the iPhone displayed it.

**Events** is a bounded observation log held in the library process's memory.
It begins when the monitor is first opened; timestamps indicate observation time.
It contains no words, keys, addresses, or recording identifiers.
After Stop, the draft disappears. Once final STT finishes, the completed transcript
is available in the left-hand list under **Recording**.
Clicking a phrase plays the corresponding audio segment.

Technical logs are in `.local/dev-harness/ngrok/logs/`:
`live-stt.log` contains live STT events and timing;
`stt-worker.log` covers final processing and import;
`backend.log` covers connections, received frames, and sent segments.
Read recognized text in the interface, not in logs.

While the tab is visible, the library gets snapshots from its own `/api/runtime`
every second. Only its server reads the key from private `.env`.
The backend supplies a separate `/v1/local/preview` endpoint with the existing
key check and additional rejection of proxy or remote access. Text stays in memory
until the session ends; `/v1/local/status` still returns text-free diagnostics.
Updates resume automatically when returning to the page. Final-STT checks have a
separate timeout and do not hide available live text.

After updating this feature, stop recording and update the backend and library
processes. Refreshing the page alone does not change server-side Python code.

## Live preview flow

The web monitor lists connected inputs until it observes frame progress. Once a stream advances, the audio source header names the receiving devices. Each stream retains its own waiting or error indicator.

The app receives complete `local_transcript_snapshot` messages over `/v4/listen`:
`preview_id`, an increasing `revision`, and a `segments` array. A new snapshot
atomically replaces that live session's lines, including corrections and deletions.
Next and the backend both need the finish handshake for late results. A paired
outbox stream advertises `supports_finish: true` in the `local_live_preview`
ready status. After the last audio frame Next sends `local_preview_finish` as a
JSON control type and keeps reading. The backend sends EOF to the provider,
forwards corrections and sends the `finished` status after `ready_to_stop`.
Next allows up to three seconds for pending negotiation and 15 seconds for
the requested final result. Confirmed rows persist across streams. If a provider
only sends drafts, Next can keep the last one visible until new text arrives.
This never acknowledges an audio part. Filtered pauses send text keepalives
without forwarding quiet audio. With no positive silence cutoff, Next releases
the preview connection after one minute of quiet.
In Next, open the recording card for the phone or CV1. For [Apple Watch](APPLE_WATCH.md#live-text-and-translation),
tap **Live** on its own row and confirm the destination. An active iPhone viewer
requests new samples from the watch's current WAV. It never forwards a backlog
from before consent. The watch sends one message at a time, drops excess lag
and ends the stream when the viewer leaves. A pause closes the live input.
The watch retains the original recording through gaps and reconnects.

CV1 sends Opus; the backend decodes it to little-endian PCM16, mono, 16 kHz.
The phone microphone and watch send PCM16. A copy of the PCM goes over local WebSocket
`/asr`. Next delivers the archive through the separate durable outbox. Legacy
clients use the listen handler for WAV capture. Live text remains in memory and
the independently selected final STT engine processes completed WAVs.
Available engines include Core ML Parakeet TDT v3 INT8 through FluidAudio and
WhisperLiveKit/MLX; provider selection is described below.
The following parameters apply to Parakeet. New tokens from each window are
appended to accumulated text, and the app receives the updated complete draft.
Low confidence in a new window does not erase earlier phrases.
This text does not replace the final transcript.

## Preparation and startup

On a new Mac, run `./start.command`. It prepares and starts live transcription
alongside the backend and final transcription. Requirements: Apple Silicon,
macOS 14+, Xcode with Swift 6.0+, and free disk space. Prerequisites for both
models are checked first; a failure stops startup with a reason.
Existing verified files are reused.

For separate preparation: `bash scripts/install-local-live.sh`.
To check prepared files without building or downloading:
`bash scripts/install-local-live.sh --check`.
Files are stored in `.local/parakeet-live/`; the manifest and `Package.resolved`
pin the build and models. Installation verifies real Start/PCM/Stop behavior on
synthetic speech with networking denied. To check running live and final STT:
`./start.command --check`.

The `live-preview` service belongs to the same instance as the backend.
Repeated startup preserves a ready service; `bash scripts/local-mac.sh down`
stops it with the other services. The backend receives its address automatically.
After changing settings for a running backend, finish recording/processing,
run `down`, and run `start.command` again.

## Worker

The installer uses FluidAudio v0.15.6 at a pinned commit, the local
`FluidInference/parakeet-tdt-0.6b-v3-coreml` model, and `ParakeetWorker.swift`.
It uses the INT8 encoder, `cpuAndNeuralEngine`, and automatic language detection
without a hint. Standard `SlidingWindowAsrManager.default` processes windows
sequentially: 11 seconds of new audio, 2 seconds of left context, and 2 seconds
of right context. Batch parameters `parallelChunkConcurrency` and `melChunkContext`
are not used in this path. Models load once from verified local files; each new
session gets separate state. There are no network downloads, and the OS sandbox
policy denies the worker network access. Swap usage is not a stopping criterion.

For a separate manually managed process, from `scripts/`:

```bash
"$BACKEND_PYTHON" -m local_live_preview.serve_parakeet \
  --worker "$PARAKEET_WORKER" \
  --model-dir "$PARAKEET_MODEL_DIR" \
  --inference-lock ../.local/dev-harness/ngrok/services/local-transcripts/.lock \
  --port 18090
```

The variables point to the existing backend Python, compiled worker, and
`parakeet-tdt-0.6b-v3` model directory. Prepared components are reused;
WLK code and its model remain available for an explicit switch back.
The lock file must belong to the same local backend instance that performs final
transcription. Wait for `model_ready`; `http://127.0.0.1:18090/health` contains
only technical metrics.

Managed Parakeet and WhisperLiveKit health report `busy` while their shared
inference slot is occupied, including by final transcription. The iPhone and
Mac status show **busy** in that case; a loaded model alone does not mean a new
live session can start. Audio recording and final transcription remain separate.
If a recording starts while the slot is occupied, live preview is unavailable
for that recording; wait for final processing to finish before starting the next
recording to use Live. The current stream does not retry busy admission.

For that external process, save
`{"enabled":true,"url":"ws://127.0.0.1:18090/asr"}` in
`.local/dev-harness/ngrok/live-preview.json`. Only a loopback `/asr` endpoint is
allowed. The launcher checks readiness but does not install or restart the external
process. Use `{"enabled":true}` for normal managed operation or
`{"enabled":false}` to disable explicitly. Settings apply after Stop/`down`/startup.
The earlier `OMI_LOCAL_LIVE_PREVIEW_URL` variable is retained as an external URL
during initial setup. If using `live-stt.json` below, set `provider: "external"`
for a manual process; that file takes precedence over `live-preview.json`.

## Checking on iPhone

The current recording card and transcript header show the source: **Omi** or
**Microphone · iPhone**. This label belongs to the active recording;
Bluetooth connection alone does not change the source. The label disappears after Stop.

Start recording with a single press of the physical CV1 button, then tap the
recording card in the app. Speak for 30–60 seconds, including a pause.
The first text is expected after about 13 seconds, with updates about every
11 seconds. Check that new phrases are added and earlier ones remain.
Press the CV1 button again, then verify the WAV and final text in the library.

For a separate iPhone-microphone check, keep the Mac connection and disable
Transcribe Later. The original bottom **+** button starts the microphone and
opens the recording screen; a long press opens the menu.
Switching to the phone microphone finishes the Omi recording while preserving
Bluetooth. An explicit Omi start switches the input back; reconnection alone does not.
Next can record from the phone microphone without a network connection and
send the queued parts to the paired library when the connection returns.

On Stop, Next and an updated paired backend can drain the last Live results
before closing `/v4/listen`. Older clients and servers can close the socket
before those results arrive. The next recording starts with empty recognition
context. Without a live diarizer, speaker labels are unavailable.
WhisperLiveKit preserves phrase boundaries and preliminary timestamps;
Parakeet sends one combined draft without phrase timestamps. Unconfirmed text is
marked `is_draft`; its timing and speaker are not presented as established results.
Earlier tokens are retained without later revision. This is experimental windowed
output, not word-by-word updates; human quality evaluation is still required.

Only one recording is recognized at a time. If live or final transcription is busy,
preview is unavailable for a new connection, while WAV storage continues.
After `/asr` fails, it is not reconnected within that recording; the app reports
unavailable transcription while the WAV continues to be saved.
The adapter attempts to recover the worker for the next recording; loading, busy,
and permanently unavailable states are distinct. Startup errors produce a safe
`startup_failed` event in the `live-preview` log without audio or text.
Transport-buffer and final-drain limits protect recording from a stuck preview;
they are not recognition-quality criteria. Live logs contain neither audio nor text.

## Selecting a live provider

Select final STT and live STT independently. Save private
`.local/dev-harness/ngrok/live-stt.json`:

```json
{
  "enabled": true,
  "provider": "external",
  "url": "ws://127.0.0.1:18090/asr"
}
```

This file takes precedence over `live-preview.json`: startup and readiness checks
use the selected provider, without installing another Parakeet instance.
`enabled: false` keeps live disabled. Without `live-stt.json`, the previous
`live-preview.json` settings apply.

Any local server implementing the existing contract is supported: binary PCM16,
mono, 16 kHz; an empty binary frame ends the stream. The server first sends
`{"type":"config","useAudioWorklet":true,"diarization":true,"stt_provider":"my-local-stt"}`,
then complete snapshots such as
`{"lines":[{"text":"confirmed text","speaker":0,"start":0.0,"end":1.5}],"buffer_transcription":"draft"}`,
and finally `{"type":"ready_to_stop"}`. `/health` returns `ready` and `active`.
`diarization: true` is valid only if the server actually distinguishes voices;
without it, or with `false`, numeric placeholder speakers are treated as unknown.
Line times may be seconds or `H:MM:SS.cc`. `speaker: -2` means silence.
`buffer_diarization` and `buffer_transcription` appear as a separate unknown draft;
a snapshot may correct or remove earlier lines. Actual translations can be supplied
as `translations: [{"lang":"en","text":"..."}]`; otherwise no translation is created
by the server. The URL allows only `127.0.0.1` and `/asr`.

The shared Bastion WhisperLiveKit deployment also supports the opt-in
`/asr/omi` path on an external Live STT profile. That path emits recognized
words as timed lines immediately, using an unknown speaker until diarization
can attribute them. Its `omi_preview_span` array gives the draft's start and
end in audio seconds or is empty when the draft clears. Preview contains up to
two seconds of the current ASR hypothesis. The audio buffer still controls
inference cadence, and the speaker limit still controls diarization.

Relay-side translation (see `docs/PROVIDERS.md`, *Live translation*) is layered on
top of this contract without changing it for the provider. The phone sends
`{"type":"translation","language":"de"}` (an empty language turns it off) as a text
frame on `/v4/listen`. For two-way translation it sends
`{"type":"translation","language":"es","other_language":"ru"}`. The model detects
the source independently per line: Spanish goes to Russian and Russian goes to
Spanish; a source outside the pair goes to `language`. Missing `other_language`
keeps the one-way protocol. Invalid or identical language codes disable the pair.
The backend forwards the normalized frame to the loopback relay
before the first PCM frame and whenever it changes, and only when
`OMI_LOCAL_LIVE_PROVIDER_RELAY=1` — a directly connected WLK server still receives
nothing but PCM16 and the EOF frame. The relay never forwards the control frame
upstream. It answers with `{"type":"translation_status","status":"ready|unconfigured|failed"}`
once per state, which the backend delivers to the phone as
`service_status` with `provider: "local_live_translation"`, and it re-sends the
latest snapshot with `translations` filled in when a batch completes.

### Live transcription settings

On a paired phone, `GET /v1/local/processing/live-tuning` reads the selected
Live provider's saved settings and revision. A supporting server advertises
`supports_live_updates`. The current app posts that revision with
`settings` and `changed_fields`, using the same relay update as the web.
An older request with only `revision` and `max_speakers` still saves the
speaker limit for new streams. Resolve conflicts and uncertain writes by
reading settings before retrying.

An external provider advertises the `live_tuning` capability at version 1 in
its health response and stream configuration. At stream startup the relay sends
the saved settings, waits for a matching acknowledgment within its deadline,
then forwards PCM. The phone receives the outcome as `service_status` from
`local_live_tuning`. Older providers keep the existing stream message order.

Prepare a separate Mac environment after installing the backend:

```bash
uv venv --python backend/.venv/bin/python .local/live-stt/venv
uv pip install --python .local/live-stt/venv/bin/python -r scripts/dev-harness/requirements-live-stt-macos.txt
```

Download the model separately: place `config.json` and `weights.npz` from the
Hugging Face revision below into `.local/live-stt/model/`.
Python and model paths in the configuration must be absolute.

For managed WhisperLiveKit, set `provider: "whisperlivekit"` and add `python`,
`model_dir`, `chunk_seconds: 2`, and `language` (`ru`, `en`, or `auto`).
This uses the existing MLX/LocalAgreement adapter: WhisperLiveKit 0.2.26,
mlx-whisper 0.4.3, MLX 0.32.2, model `mlx-community/whisper-large-v3-turbo-q4`,
revision `660c343bbf4e52ac257f0b7d952e5388e6f93bef`.
The weights' SHA-256 is pinned in `scripts/local_live_preview/serve.py`.
Processing uses overlapping windows. `chunk_seconds` sets the minimum inference
interval (1–10 seconds, default 4), not guaranteed latency.
Start with 2 seconds for short updates. After loading local models, the adapter
denies network connections.

`bash scripts/local-mac.sh apply-stt` starts the configured STT services and applies
live settings to the stack-owned backend. It verifies that recording has finished
before restarting. Normal `up` starts the services automatically.
`enabled: false` disables live for new connections after `apply-stt`.
No iPhone reinstallation is needed. Logs contain only technical counters;
physical CV1/iPhone behavior and speech quality are checked separately from server readiness.

## Check Live text against speech

Set `OMI_LOCAL_LIVE_SPEECH_GUARD` to `off` (default), `shadow`, or
`enforce` before starting the server. This applies to new sessions through the
loopback provider relay, including the standalone WhisperLiveKit provider.
Shadow mode counts candidate changes while forwarding the provider text.
Enforce mode checks timed lines against the PCM received by that session before
showing or translating them. During verified quiet, it can retain a previously
shown cumulative draft while suppressing appended text. Capture, the provider
PCM stream, and the existing conversation silence boundary use their ordinary
paths.

Compare false text and time to first text on the same inputs before enabling
enforcement. Exercise Stop, reconnect, and translation on a device. A provider
with untimed text can be checked only against recent speech activity.

## Speakers during recording

Independent local pyannote can run over managed WhisperLiveKit or a compatible
external `/asr`. Extend the existing `live-stt.json`, preserving its `url` and other fields:

```json
{
  "diarization": {
    "enabled": true,
    "python": "/absolute/path/to/.local/diarization/venv/bin/python",
    "port": 18091,
    "model": "pyannote/speaker-diarization-3.1",
    "device": "mps",
    "threads": 4,
    "interval_seconds": 15
  }
}
```

Install dependencies into the separate prepared environment with
`uv pip install --python .local/diarization/venv/bin/python -r scripts/dev-harness/requirements-live-diarization-macos.txt`.
Prepare models beforehand following [LOCAL_STT.md](LOCAL_STT.md).
Community-1 is also supported when its complete cache is available.
`apply-stt` starts the diarizer on a separate loopback port and routes the backend
through it to the original ASR. The diarizer loads its model once; text continues
arriving independently of speaker detection. `/health` reports readiness and
activity; `live-diarization.log` contains only technical events.

After at least 15 seconds of new audio, speaker boundaries are recalculated over
the accumulated recording. Voices are matched to earlier turns by interval overlap;
visible numbers are assigned when the first actual utterance appears.
Noise clusters before speech do not consume speaker numbers. Only one calculation
runs at a time; latency grows with recording length, without accumulating a queue
of calculations. WhisperLiveKit word timestamps allow phrases to be split between
voices. An external ASR may supply
`words: [{"word":" word", "start":0.0, "end":0.5}]`; their complete text must match
the line's `text`. Without word timestamps, the label applies to the entire phrase.

The iPhone displays standard colored Speaker 1, Speaker 2, and later cards,
the ASR name, and actual phrase boundaries. Earlier cards may be refined.
Until a voice is determined, it shows **Unknown**; unfinished drafts do not receive
invented timestamps. Translations appear only when supplied by the provider.
If diarization fails, speakers become unknown while text and recording continue.
After four hours, diarization for that session is disabled while ASR continues;
temporary PCM is removed when the session closes. This is a resource limit,
not a verified operating duration.

Recorded verification on September 10, 2026: synthetic CV1 Opus sent through ngrok
produced its first live text after 3.6 seconds, nine updates, and a 19.04-second WAV
without decoding errors. Argmax automatically imported the final text (six segments).
This verified the software path; physical CV1 recording after switching providers
and long-session reliability remain unverified.


### Live diarization status

The Mac library's **Live** view and the expanded **Local Mac** status card on
iPhone show live speaker-label status separately from transcription and audio.
The phone row is labeled **Instant speaker labels** (localized in the app).

- **Off**: the selected stream explicitly disables diarization.
- **Service/model ready**: a bounded health check confirms readiness, not inference.
- **Service busy / waiting for data**: the service is occupied or this session has
  negotiated diarization but has not produced usable labels yet.
- **Labels received / N processed**: N confirmed segments in this session's
  latest snapshot contain labels from a provider that negotiated diarization.
  This count is computed by the paired server from active sessions owned by
  the caller.
- **Cannot identify speakers / diarization error**: the stream degraded or failed.
  Previous labels are not counted as current success; audio and ASR have separate status.
- **Unknown**: the server or provider does not report this capability.

The shared WLK overlay exposes `/health` and `/asr/health` with model readiness,
diarization availability, session capacity, active and busy flags, and tuning
capabilities. Updating these endpoints requires applying the WLK overlay on the
worker. For workers advertising multiple slots, explicit `busy` indicates whether
another session can start.
The relay checks only the selected provider's health endpoint, with bounded time
and response size, no redirects, and no speech transmission. Remote credentials
remain in the relay and are not passed to an independent local diarization proxy.
A provider without the health extension can still report capability in the next
recording's handshake. Older phone/server versions remain usable.

These are statuses of the live stream, not the separate **Diarization** provider
for completed recordings. Labels are anonymous within a recording and do not prove
speaker identity or diarization accuracy. A healthy service alone never marks a
recording as successfully diarized.

### Recognizing enrolled voices in Next

Once you enroll your voice or a named contact on the paired server, Live can
identify confirmed, timestamped lines. This works with both a local ASR and a
remote WhisperLiveKit server. The backend takes the same decoded PCM used for
preview and the harness sends voice analysis only to the compatible diarization
provider selected for those profiles. A name can appear even if the ASR supplies
no speaker numbers. Unfinished text, mixed voices and uncertain matches keep
their original speaker display.

The matcher checks up to 24 seconds of recent audio at six-second intervals.
Names may appear or disappear as the model hears more speech. A busy matcher
skips ahead to recent audio while recording and transcription continue.
Silence cuts and reconnects start a new matching context. Deleting a voice
profile clears current live identifications for that paired owner.

Next follows revisions that extend an existing speaker turn. After a confirmed
silence cut, Live hides turns that ended at or before the cut and keeps a turn
that spans it. Without word timestamps, that turn can include the end of the
previous conversation. The final archive still uses the saved audio boundary.
Pending words appear in a separate tinted bubble until the recognizer confirms
or revises them. The web monitor retains speaker and draft rows in its
100,000-character display window.

When the recognizer withdraws its last wording before providing a replacement,
the paired client and web monitor show the previous turn (up to 2,048 characters)
in a separate unconfirmed bubble. It is scoped to the current live session and
kept in memory. The next changed wording or a conversation reset clears it.
Confirmed rows, translations and the final archive use their own authoritative text.
