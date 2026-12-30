# Recording delivery and recovery

[Apple Watch dictation](APPLE_WATCH.md) has a separate file inbox. The watch
seals the WAV first. The iPhone confirms custody only after checking its size,
format, sample range and SHA-256 and publishing the file with its manifest.
When the user opts into server delivery, the iPhone reads one minute at a time
from that WAV. It advances the saved cursor only after matching each immutable
v3 part receipt and the final finish receipt. The server publishes one unsplit
recording. Removing a confirmed local copy is manual on both devices.
Servers advertising `local_watch_live_version=1` also accept a transient
`apple_watch` outbox preview. Only mono 16 kHz PCM16 is valid. Gaps or an
interrupted preview cannot create a second WAV, split the recording, advance
the file cursor or acknowledge delivery.
The streaming journal below describes phone and CV1 capture.

The updated local iPhone application keeps a private audio outbox on the phone.
For CV1 Opus and phone-microphone PCM16, each packet delivered to Flutter is
appended and flushed to a local journal before it is sent to live transcription.
A disconnected live socket does not discard this journal.
During startup, a bounded raw BLE buffer receives packets while codec
validation completes. Those packets enter the journal after validation,
before opening live preview. Termination during this initial validation can lose
the RAM-only startup buffer; it is not a durable recording yet.

Omi Local Next shows delivery failures in the audio counter and in the mobile
settings. Open the counter to see the pending part count, the detected reason
and the retry action. The queue distinguishes unfinished parts, speech drafts
and uploads waiting for a receipt. Each matched receipt releases space before
the next upload. If a legacy and a current draft share an ID, the journal keeps
both on the phone for recovery and blocks that ID. Other uploads continue.
The journal keeps a part after a connection failure or
a mismatched receipt. Reopening the queue after a storage access failure uses
the same 15-second retry interval, including when no parts could be counted.

The phone seals an immutable part after at most five minutes of audio or when
you stop recording. Parts preserve their recording identity, source, start time
and order. PCM duration comes from sample count; Opus duration comes from its
packet TOC and frame count ([RFC 6716](https://www.rfc-editor.org/info/rfc6716/)).
Network bursts and changes to the phone clock do not extend the audio limit.
The server library receives one recording per part, as in the existing
five-minute capture workflow. Live preview remains available while recording;
archiving a part is a separate operation.

When the server cannot be reached, live transcription pauses while the phone
journal continues. Received draft words remain visible through socket changes
within the same recording, with new draft timestamps offset by captured audio
time. Corrections and retractions affect only their originating draft. Starting
a new recording clears this transient text. After reconnection, the server
processes the uploaded prefix into a saved recording and final transcript,
including audio captured during the outage. Live drafts themselves are RAM-only;
the persisted audio is the recovery source after an app restart.

Opus parts carry a bounded suffix of at least 80 ms of preceding packets, as
recommended for independent decoding in [RFC 7845 section 4.6](https://www.rfc-editor.org/rfc/rfc7845.html#section-4.6).
The server decodes this context first and discards its samples before writing
the new WAV. Context does not extend the five-minute audio limit, duplicate
playback samples, or inflate recording duration. It counts toward storage and
request limits; the phone retains at most 32 context packets. PCM has no context.
Speech-filtered Opus clips start a new recording at part zero. They may carry
the same bounded decoder context, which is excluded from the published WAV.

## What the status means

In Next, open the gear on the conversations screen. **CV1 → phone** shows
unread bytes in a compact row. Tap it to view a snapshot with free space, clock
state, overwrite counter and transfer capabilities. The clock flag describes that sample;
it cannot establish when previously buffered audio was recorded. Both mobile
platforms read the storage status characteristic while the CV1 is idle.
An absent, uninitialized or incompatible response leaves the amount unknown.
For a recognized ring, Next also requests INFO (0x10) on the idle link. Its
counter reports unread 444-byte packets already overwritten in this ring's
history. The count does not establish how many conversations were lost. At 1%
free or less the settings screen warns about further overwrite. The 31-byte
reply identifies the legacy transfer contract. For a complete v1 reply Next
recognizes the advertised receiver-acknowledged mode only with a nonzero ring
identity, receiver acknowledgement and idempotent advance. Capability discovery
does not negotiate that mode or read audio.
Use the refresh icon to request a new measurement. **Clear CV1 storage**
is available for an idle, recognized ring with unread audio. The confirmation
names the pendant and its measured unread size. The command is bound to that
Bluetooth connection. Next sends it once and reports success only after the
firmware acknowledges it and fresh status and INFO both report an empty ring.
After an interruption, refresh before deciding whether to try again. The
command clears unread audio on the CV1. Phone parts and server recordings
remain available independently.

Next checks unread storage on an automatic CV1 connection before starting live notifications
when the firmware supports receiver acknowledgements. Legacy firmware uses manual import.
Its on-device speech mode writes new audio to private drafts. Each draft keeps its filter
policy across restarts. The phone promotes confirmed speech intervals to the receipt-checked
queue with stable IDs and their original times. The filter is on by default when no choice
has been saved, including after an upgrade. Next omits audio classified as silence.
A fully quiet draft is discarded locally without a server receipt. A false negative
can lose speech. Next queues uncertain drafts whole, including drafts held by older builds. If the detector fails, the draft stays on the phone for retry. Unfiltered recordings and older queued parts use their
original delivery contract. See [phone speech settings](../clients/next/README.md#detect-speech-on-this-phone).

**Phone → server** counts the journal of this app installation, including
its open part. The original Local app and Next each have their own journal.

CV1 firmware 3.0.21 returns four little-endian words for unread bytes, unread
444-byte packets, free bytes and RTC validity. Reading that status leaves audio
on the pendant. Its audio download protocol advances the ring cursor after BLE
transmission completes, before a phone can acknowledge a durable journal write.
On iOS and Android, **Import oldest CV1 audio** offers one fragment, a series
of up to 32 fragments, or **Sync entire CV1**. Full sync queues each series and
continues to the initial archive boundary. After loss of Bluetooth it queues
the complete records already received, then waits for the same CV1 to reconnect.
Repeated sequences are verified against the last saved record hashes before the
next audio is queued. Each Bluetooth request carries up to 32 legacy records.
Stop finishes the current fragment or cancels the wait before ending the run. Repeated records at a window boundary
are compared by sequence and content before being removed from the incoming stream. The phone retains the complete records, separates intervals at
clock discontinuities and queues them with their original timestamps. If processing
fails, the raw fragment stays bound to that server and can be retried offline.
An interruption during the Bluetooth transfer can lose audio on legacy firmware.
On firmware advertising the v1 ring identity, receiver acknowledgement and idempotent advance,
Next binds the read to that ring. Only a complete read with a successful phone journal flush
can send an advance for that exact window. Interrupted reads retain the received records.
The next connection checks the original ring and verifies any repeated records by hash.
See the [CV1 3.0.23 transfer commands](https://github.com/BasedHardware/omi/blob/Omi_CV1_v3.0.23/omi/firmware/omi/src/lib/core/storage.c) and the [CV1 3.0.21 storage implementation](https://github.com/BasedHardware/omi/blob/Omi_CV1_v3.0.21/omi/firmware/omi/src/lib/core/storage.c).

The Local Mac card includes the number and size of parts retained on the phone.
Its header names the authenticated saved server (for example, `Demo server`), not the
currently edited draft. During a network outage it shows recording on the phone,
offline state and pending parts. Expanding details preserves that summary.
Authentication or local storage failure remains an explicit error; unavailable
live recognition does not mean that the phone journal stopped.
**Pending** means phone storage, including the current recording part.
**Syncing** means delivery is in progress. **Sync failed** leaves the original
phone audio available for another attempt. Refresh retries delivery.
Parts disappear from the phone outbox only after the server acknowledges the
same part identity and SHA-256 after saving its WAV and metadata.

The live recording screen provides **Stop** even before any transcript appears
and while input is interrupted. It closes the selected input and seals its phone
journal without waiting for the server. Its timer shows total elapsed session
time, including silence, mute and input interruptions. The capture label still
indicates whether audio is arriving or the input is paused. The timer keeps
running through preview reconnects and part checkpoints, and resets for a new
recording. Saved audio duration and transcript playback timestamps continue to
use captured samples; they do not include gaps in incoming audio. A local
**Process Now** action seals the current part for
delivery while capture can continue; it does not invoke the cloud conversation
workflow or clear an active live draft.

Delivery retries every fifteen seconds while the application can execute, and
on pairing changes and application startup. Restored server reachability, a
successful Wi-Fi/cellular route change, and foreground return seal the current
flushed prefix for immediate delivery; they do not wait for five minutes or stop
the input. Subsequent packets continue in the next part of the same recording.
An upload already in progress picks up newly sealed parts in its next pass,
without waiting for another retry tick. Ordinary health polls do not seal parts
or replace healthy sockets. Stopping recording seals the part without waiting
for the network. Quota or filesystem failure stops acquisition
and shows a storage error; pending audio is retained. The default phone outbox
limit is 512 MiB, with at most 4 MiB of packets awaiting local writes.

## Server and app updates

An existing saved pairing is enough to start journaling without a network,
including after restarting the app. Phone-microphone capture begins before
waiting for server capability or the live socket; opening words are journaled
while those requests run. This does not automatically select an unpaired preset.
The app verifies the server's authenticated delivery capability before sending
version-two parts or entering the preview-only protocol. An old server produces
an update-required message and receives neither protocol. Pairing and pending
audio remain on the phone until a compatible server can acknowledge them.
Network socket loss changes transcription readiness, not microphone capture;
reconnecting does not stop or restart the recording input.
This also applies to a failed live-translation control message. The phone retains
its audio and resends the saved translation language pair on the next preview.
A transient live-ASR failure also retires its preview even when the WebSocket
is still open. The app retries through its 15-second reconnect loop while
continuing to journal audio. Disabled or invalid provider settings do not trigger
that retry. Live text resumes from new audio; retained audio remains available
for final processing independently of live preview.
Turning Bluetooth off clears the cached device link even if no separate device
disconnect event arrives. Turning it back on retries previously connected devices
that were not manually disconnected, then restores notification subscriptions.
When reconnection starts a new recording, it also replaces the previous live
preview, even if its WebSocket stayed connected. New audio is journaled while
the replacement connects; old preview messages cannot overwrite the new text.
The phone journal covers audio already received by the phone. Audio spoken while
Bluetooth is absent requires recovery from the wearable's own storage; a connected
status alone does not prove that this interval was recovered.
See [wearable recovery](WEARABLE_RECOVERY.md) for the firmware 3.0.21 boundaries
and implementation plan. Its ring READ operation automatically advances the
device cursor; it must not be treated as a non-destructive diagnostic read.
Older apps continue to use the original server-side WAV capture path.

New protected recordings use journal protocol version 2 and require authenticated
server capability 2. Version 1 servers cannot receive these parts: the phone checks
capability before sending audio. The updated server still accepts version 1 parts
without pre-roll; recovery and retry preserve their original identity and checksum.

Each retained part is bound to a hash of its original paired origin and app key. It is never
sent to a newly selected server. Returning to that server permits retry; a part
for another server does not block parts belonging to the selected server.
The journal contains no access key. Credentials remain in Keychain.
Changing the app key also changes this binding: old pending parts stay on the
phone and require deliberate recovery using their original pairing. They are
never silently transferred to a replacement server using new credentials.

The paired-only `POST /v1/local/audio/parts` route authenticates before reading
audio, limits requests to 16 MiB, admits at most two simultaneous bodies, and
rejects unsupported source/codec combinations. It stages WAV and metadata
outside the library watch tree, then atomically publishes and syncs the complete
directory before acknowledging. A repeated identical part returns the same
receipt. Reusing its identity with different bytes returns conflict and cannot
overwrite the original. Interrupted staging never appears as a completed WAV.
For new parts the saved end time is the capture start plus the decoded sample
duration. An upload after an outage therefore retains the original recording
time. Opus decoder context from a preceding part contributes no extra duration.

The server accepts version-three grouped parts through the same endpoint.
Grouped clients supply a recording ID, consecutive indexes, sample positions,
and an explicit finish marker. The server stores out-of-order parts but advances
only along a continuous sample range. With a configured silence threshold it
publishes a conversation after the corresponding silent interval and retains
onset context for the next conversation. With splitting disabled it retains all
captured samples through finish, including silence. Matching receipts remain
available after original staged parts are retired. Next offers **Stop after silence**
with grouped delivery on a compatible paired server. The setting
applies to the next capture and is remembered for that pairing. The journal
retains version-two delivery in the one-recording-per-part mode.

With silence-based grouping, Next seals a part after at most 15 seconds of
captured audio. The paired server can publish a closed conversation while
the phone continues capturing. After a silence cut is durably published,
the grouped delivery receipt includes its recording-relative
`conversation_boundary_sample` at 16 kHz. Next applies it only after checking
the exact part ID and hash and only to the matching recording. The active transcript
keeps text after that point. During silence the view can still show up to
80 lines from the last cut as a separate preview until new text arrives.
The saved audio button opens the group's archive alias
(`UUIDv5(recording_id, "waiting-for-parts")`). Capture
and the timer continue on the original clock. Live timecodes include packet
gaps, with receipt matching and filtering still using the audio sample clock.
Reconnects and delayed transcript snapshots respect the confirmed cut.
Older receipts keep the continuous Live view.

Paired preview sockets that send both `X-Omi-Local-Recording-Group`
and `X-Omi-Local-Group-Silence` receive per-session speech activity and a
`flush_part` hint on a speech-to-silence transition. The hint can seal a
phone part early. It is independent of the durable receipt. On those sockets
Live starts the next preview at the resumed speech. Next also sends
`X-Omi-Local-Group-Stop: 1` for timed Stop so current servers retain the
last transcript. The matching live hint stops the owning input and runs the
normal local seal and upload path even when Live STT is disabled. With
**Keep listening after silence**, Next uses the grouped receipt to advance
Live instead. A connected CV1 that has sent audio can finish locally when it
stops sending complete packets for the configured interval. Muting and BLE
disconnects suspend that timer.

The finish marker becomes ready after Stop,
or on restart after recoverable parts have been sealed. A malformed group
part keeps its finish marker pending for recovery. A same-codec CV1 reconnect
keeps the group and resets Opus decoder context.

## Recovery boundaries

On application startup, a valid unfinished journal is sealed for retry. An
incomplete final packet is trimmed; all complete packet records remain. An
invalid header or packet length leaves the original journal untouched for
investigation. Never delete pending files to resolve a connection error.

The guarantee starts with packets delivered to Flutter and successfully flushed
to phone storage. It does not prove uninterrupted BLE capture while iOS suspends
or terminates the app, physical device endurance, or a working background upload
budget. A process or power failure during a local write can leave a partial last
packet. Hardware testing must measure these boundaries separately.

The delivery tests cover persisted-before-send ordering, offline Start after
pairing restore, route and foreground recovery, checkpoints during an in-flight
upload, microphone continuity across socket failure, retained draft words,
lost acknowledgements, restart replay, incomplete journals, quota bounds,
checksum conflicts, request authentication/limits, and the legacy client capture path. Physical iPhone/CV1
recording and sustained interruption recovery still require fresh evidence.

The web library shows **Waiting for upload** while a group is missing parts. The card shows its source and duration. Playback becomes available on the completed recording. If opening a completed recording fails, use **Retry** on its card. Grouped recordings with identical audio retain their own transcripts when opened or deleted.
