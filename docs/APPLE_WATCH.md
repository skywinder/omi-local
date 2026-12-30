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
4. Open **Apple Watch** on iPhone from the card on the server selection
   screen, the conversations menu, or recording settings. Tap the recording
   to play it or choose **Share WAV**. Use Files, AirDrop or any compatible
   destination in the system share sheet.

With VoiceOver, swipe up or down on **Playback position** to seek. The player
reads elapsed and total time together. After **Transcript ready**, the same
detail page offers **Share WAV**, **Share TXT** and **Share audio and text**.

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
  A watch recording keeps all pauses and appears as one Apple Watch recording
  in the archive. Live preview is available for phone and CV1 inputs only.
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
  or refresh the iPhone inbox. A missing or incorrect server receipt leaves
  the next part queued. On relaunch, the watch attempts to recover complete
  PCM samples from interrupted WAV drafts. Unreadable drafts are retained.
- Mono 16 kHz PCM16 uses about 115 MB/hour on each device. A recording is
  limited to 12 hours and can stop sooner for battery, storage or audio
  interruptions. Start recording in the foreground. Confirm screen-off
  operation on your watch before relying on it for a long session.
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

Apple requires [physical devices for the file delivery callback](https://developer.apple.com/documentation/watchconnectivity/wcsessiondelegate/session%28_%3Adidreceive%3A%29).
Simulator navigation, file fixtures and server tests cover different parts
of this workflow.
