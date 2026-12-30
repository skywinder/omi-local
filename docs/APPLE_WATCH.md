# Apple Watch dictation in Omi Next

Record on the watch without carrying an iPhone. The watch keeps a playable WAV.
The paired iPhone receives a separate copy and can send it to your Omi Local
server. The server provides the final transcript after recording ends.

<p>
  <img src="screenshots/next-watch-recorder.png" width="162" alt="Watch recorder in English">
  <img src="screenshots/next-watch-recorder-ru.png" width="162" alt="Watch recorder in Russian">
  <img src="screenshots/next-watch-history-ru.png" width="162" alt="Recording history with per-file delivery status">
  <img src="screenshots/next-watch-transcript-ru.png" width="162" alt="Playback and transcript preview">
</p>

The 40 mm simulator screenshots use sample recordings. The watch follows its
system language. The iPhone app has its own interface language setting.

## First recording

1. [Build and install Omi Next](../clients/next/README.md#prepare-and-verify)
   on iPhone with the companion for watchOS 10 or later. If needed, open the
   Watch app on iPhone and install Omi Next under Available Apps.
2. On the watch, tap **Record** and allow the microphone. Check the timer and
   input meter. Pause and resume as needed. Tap **Stop** to save.
3. Tap the latest recording or open **History**. The watch can play the
   recording locally. **Waiting for iPhone** means the watch still needs a
   receipt. Keep the original until you see **On iPhone**.
4. On iPhone, tap the **Apple Watch** row next to the recording controls.
   You can also open it from Devices, the server selection screen, the
   conversations menu or recording settings. Tap the recording
   to play it or choose **Share WAV**. Use Files, AirDrop or any compatible
   destination in the system share sheet.

With VoiceOver, swipe up or down on **Playback position** to seek. The player
reads elapsed and total time together. After **Transcript ready**, the same
detail page offers **Share WAV**, **Share TXT** and **Share audio and text**.

## See and control the watch from iPhone

<img src="screenshots/next-watch-phone-sources.png" width="390" alt="Recording sources including Apple Watch, record time, battery and Live">

Open Omi Next on both devices. The Apple Watch row shows the current state,
recorded duration and battery when the watch replies. Tap it for storage,
transfer counts and recording controls. **Record on watch** asks for confirmation
on the watch before opening the microphone. Pause, resume and stop apply only to
the recording shown. If the watch stops responding, controls lock and the inbox
labels cached statistics with the time of their last update.

If iPhone shows **Waiting for Apple Watch**, open Omi Next on both devices
and refresh the watch inbox. This retries the connection and keeps existing
recordings available. Pairing instructions appear only after iOS confirms
that there is no paired watch.

## Live text and translation

<p>
  <img src="screenshots/next-watch-phone-status.png" width="235" alt="Watch controls, storage, battery and transfer settings">
  <img src="screenshots/next-watch-phone-live-ru.png" width="235" alt="Live English captions with Russian translation and recording controls">
  <img src="screenshots/next-watch-live-ru.png" width="171" alt="Live indicator on the 49 mm watch">
</p>

These Flutter screens and the 49 mm simulator show sample audio, device
statistics, speaker labels and translations. Actual results depend on the
paired server and the connection between the devices.

1. Update the phone, watch and paired server. Enable [Live STT](PROVIDERS.md#live-stt)
   on the server. Keep **Send to iPhone** on before starting the recording.
2. Start recording. In Omi Next on iPhone, tap **Live** in the Apple Watch row
   or **Live text** in the watch inbox. Check the server name before confirming.
   This sends new audio to that server while Live is open. The automatic upload
   setting for completed files is independent.
3. Use the language button in Live to choose a target language. For a
   conversation in two languages, enable **Two-way translation** and select
   both languages. The original stays above each translation. The recording
   controls stay at the bottom. Returning to the library or leaving the app
   ends the preview. The watch keeps recording until you stop it.

[Live translation](PROVIDERS.md#live-translation) runs on the paired server's
provider relay. Check **Processing → Translation** before using it. By default
it uses the active summary model, which can be a remote provider. Choose a
local text model for local processing. A direct speech recognizer alone only
provides captions.

The server must advertise `local_watch_live_version=1`. Open **Apple Watch**
and refresh after an update. If Live is missing, check the message under
the watch controls. [Interactive messages](https://developer.apple.com/documentation/watchconnectivity/wcsession/isreachable)
need a reachable counterpart. Preview can have gaps when the watch sleeps or
the connection is slow. Open Live again if needed. It skips old audio and
does not store a second recording. The complete WAV is delivered after Stop
and final transcription is separate. Watch-only recordings never stream.

## Choose where new recordings go

| Setting | Default | Effect |
| --- | --- | --- |
| Watch → Settings → Send to iPhone | On | Queue each new recording after Stop. Turn off for watch-only capture and use **History → Send to iPhone** for individual recordings. |
| iPhone → Apple Watch → Send new recordings automatically | Off | Choose a verified, compatible server for new arrivals. Previous local files stay on the phone until you choose **Send to** for each one. |
| iPhone → Apple Watch → Show text on watch | On | Return up to 4,000 characters and 16,000 UTF-8 bytes of a finished transcript to the originating watch. Turn off to keep future text on iPhone and server. Copies already received remain on the watch. |

For everyday dictation, enable both transfers. The watch can queue recordings
while away from the phone. WatchConnectivity schedules delivery. Open Omi Next
on iPhone after reconnecting to let uploads and transcript checks run. The
iPhone can receive files in the background, but forwarding and fetching text
depend on the app running and the original server being selected. Switching
servers leaves queued files bound to their original pairing. Turn off automatic
delivery and finish pending uploads before replacing that pairing.

Both manual and automatic delivery require a server that has confirmed
support for watch recordings. After a server upgrade, pull down to refresh
the iPhone inbox. If you switch servers, the recording shows which pairing to
select to finish an upload or check for text.

## Transcription, export and recovery

- Update the paired server and enable [final transcription](LOCAL_STT.md).
  The profile must advertise `local_watch_recording_version=1`, grouped
  delivery and audio delivery v2. Existing provider and language settings apply.
  Natural silence stays in the WAV. Tapping **Pause** stops recording until
  **Resume**. The archive keeps the whole session as one Apple Watch recording.
- **On server** means all audio and the finish request have matching durable
  receipts. Processing can still be pending or fail. Open the recording in
  the archive to check processing. Use **Check for text** on the watch to
  request an updated receipt. The complete returned transcript stays in the
  iPhone inbox and can be shared as TXT or together with the WAV.
- The share sheet uses matching filenames such as `Watch-2026-12-26T09-35-12Z.wav`
  and `.txt`. The filename uses UTC. Screens use local time. The text is a
  snapshot of the first verified published result received by this iPhone.
  Later edits and additional results are available in the server archive.
- A transfer error keeps the original. Use **Retry transfer** on the watch
  or refresh the iPhone inbox. If an **On iPhone** recording is missing or
  damaged before server delivery, **Retry transfer** sends the original again
  and disables watch removal until the phone confirms that attempt or the
  server confirms storage. Earlier phone replies cannot unlock removal.
  Repairing the WAV
  keeps the existing server assignment and upload progress.
  A missing or incorrect server receipt leaves
  the next part queued. On relaunch, the watch attempts to recover complete
  PCM samples from interrupted WAV drafts. Unreadable drafts are retained.
- Mono 16 kHz PCM16 uses about 115 MB/hour on each device. A recording is
  limited to 12 hours and can stop sooner for battery, storage or audio
  interruptions. Start recording in the foreground. Confirm screen-off
  operation on your watch before relying on it for a long session.
- New recording details on the watch show the starting and ending charge
  when reported, and recorded time with the display dimmed or the app inactive.
  Paused time is excluded. This measures app state, not wrist position.
- Both apps use private Application Support storage under `WatchRecordings`
  excluded from backup. **Remove from watch** requires an iPhone receipt.
  **Remove iPhone copy** requires server receipts and removes both the local
  WAV and TXT. Neither action deletes the server archive. Export important
  files before uninstalling, unpairing or deleting any copies.

## Physical acceptance

Use a short nonprivate dictation first. Start with the phone out of range,
lower your wrist, pause, resume and stop. Play it from History. Reconnect,
confirm the duration and WAV on iPhone, then interrupt a server upload and
reopen the app. Confirm a single archive recording, matching text on both
devices and readable WAV and TXT exports. Check watch-only recording and
disabled text return separately. Repeat on battery for the intended length.
Compare an unplugged run with Live closed to an equally long run with Live
and translation open. Check the first, middle and last spoken markers in
the WAV, including the interval with the wrist lowered. Confirm that the
same recording continues after leaving Live and only one archive item appears.

Apple requires [physical devices for the file delivery callback](https://developer.apple.com/documentation/watchconnectivity/wcsessiondelegate/session%28_%3Adidreceive%3A%29).
Simulator navigation, file fixtures and server tests cover different parts
of this workflow.
