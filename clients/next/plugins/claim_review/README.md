# Live claim review for Omi Next

Optional iPhone and Apple Watch sources. The main app does **not** include this plugin. It needs only already recognized text. No changes to recording, delivery receipts, translation, server settings or entitlements are required.

## Using the plugin after integration

On iPhone open **Conversations → More options → Claim review** after the Live input is ready.

1. Select a model to compare new Live statements. The default is **Off**. The interface uses the Next language on iPhone and the watch language on Apple Watch, with English as the fallback and Russian supported.
2. Review both exact quotes, highlighted differences and relative timestamps in **Recent comparisons**. A local reference shows its title and locator. A discrepancy is a reason to check the context. Neither the recognizer nor the model establishes which statement is true.
3. Optionally enable **Notifications**. Only this switch requests system permission. [Apple routes a single iPhone local notification](https://developer.apple.com/documentation/watchos-apps/taking-advantage-of-notification-forwarding) to the active phone or watch. For watch alerts check [Mirror my iPhone](https://support.apple.com/en-us/108369). The app does not schedule a second watch alert. The banner contains generic text and a random review handle.
4. Optionally enable **Show quotes on Apple Watch** for the current pairing. Choose **Compare statements** on a new alert. The [foreground action](https://developer.apple.com/documentation/watchos-apps/adding-actions-to-notifications-on-watchos) opens on the selected device. On the watch it requests that one comparison via [an interactive message](https://developer.apple.com/documentation/watchconnectivity/wcsession/sendmessage%28_%3Areplyhandler%3Aerrorhandler%3A%29). If the phone is unreachable, try again. With sharing off, use Recent comparisons on the phone.

Settings and text live in memory. Changing the model, closing the binding, switching libraries or restarting the app clears the session and its opt-ins. Revoking watch access blocks further requests. An already displayed watch copy clears when the view closes or becomes inactive, or after 60 seconds. Old alerts can open an unavailable state after expiry or restart. There is no APNs service, external lookup, model download or on-disk transcript cache.

## What qualifies

- **Local number comparison** is a deterministic rule for English and Russian. It requires one different decimal number in otherwise matching wording and units. It works without an LLM. It can miss paraphrases and cannot tell whether a value legitimately changed.
- **Apple on-device model** requires iOS 26+, a [ready system model](https://developer.apple.com/documentation/foundationmodels/systemlanguagemodel) and a [supported input language](https://developer.apple.com/documentation/foundationmodels/supporting-languages-and-locales-with-foundation-models). Interface language and model support are separate. There is no fallback. A fresh session with no tools receives untrusted statements as data. It can only propose a source index and literal contrasting words.
- Both compare against up to six earlier finalized statements. An integrator can also pass up to four reviewed on-device excerpts to `ClaimReviewSession(sink:references:)` as `ClaimQuote(text: …, source: .reference("Title · edition · section"))`. The default is empty. Never treat generated model output as an independent source. A stand-alone assertion without a source produces no alert.
- The host checks chronology, source membership, exact words, different values or shared wording and validity after asynchronous processing. Invalid or unsupported results are discarded. Question and uncertainty filters are heuristic. Each quote is limited to 768 UTF-8 bytes. Model work is serial and cancellation is requested after eight seconds.

## Connecting the sources

[The optional patch](integration.patch) targets the Next host with Watch Live and is **unapplied**. For an integration branch containing this directory, check it first from the repository root.

```sh
git apply --check clients/next/plugins/claim_review/integration.patch
```

To opt a build into the plugin, apply the patch without `--check` before the usual [Next preparation](../../README.md#prepare-and-verify). If the host has moved on, merge only these hooks.

| Host | Hook |
| --- | --- |
| `prepare.py` and `ios_prepare.py` | Copy the Dart adapter and test into the generated local_next folders. Include Shared + Phone Swift in Runner and Shared + Watch Swift in OmiWatch. Keep tests out of the binaries. |
| `local_next_app.dart` | Add the menu entry, give `NextClaimReview.settings` the current `_inputs?.preview` and language, then close on input or library change and disposal. |
| `ios/AppDelegate.swift` | Register `org.omilocal.next/claim-review` on the existing engine. Route review taps through the existing reminder delegate. Preserve unrelated categories and handlers. |
| `ios/NextWatch.swift` | In the existing WCSession delegate, offer reply-bearing messages to `ClaimReviewPhone.handleWatchMessage`. Return only if handled, otherwise continue processing Live audio in the same delegate method. |
| `watch/OmiWatch.swift` | Install the notification handler and attach `ClaimWatchSheet`. If another notification delegate exists, forward review actions there. Keep the existing WCSession delegate. |

The adapter listens to `NextLivePreview.lines` only after opt-in. It ignores pre-existing rows, drafts, saved text, translations, speaker data and retired streams. A new Watch Live source can use this same preview, or send the same [bounded snapshot](Phone/ClaimSnapshot.swift) directly. Supply a fresh feed token per opt-in, increasing revisions and up to 16 rows in transcript order. Each has a stable session-local integer key, original text, relative start in milliseconds and an explicit final boolean. Send an empty window to withdraw everything. Never wait for review from capture or journal code.

Corrections, withdrawals and eviction from the window invalidate corresponding cards and alerts. The phone holds at most six cards for up to ten minutes. A 64-entry repeat filter suppresses matching pairs in either order for ten minutes. Alerts are spaced by at least 30 seconds. The integration adds no background execution entitlement. Timeliness depends on Live, app execution and system notification settings.

## Verification

On macOS with Xcode and pytest, run

```sh
python3 -m pytest -q -p no:cacheprovider scripts/dev-harness/tests/test_next_claim_review.py
```

The existing transport-unit harness runs this test. It exercises synthetic statements, controlled races, system notification objects and a mock watch exchange, and applies the patch to a temporary host. It type-checks the plugin and Watch app against installed SDKs. Put the pinned Flutter on PATH with its iOS engine cached to also check the combined iPhone Watch delegate. No permissions, device, network, or real inference are used. After integration, the normal Next checks also pick up `test/local_next/claim_review_test.dart`.

Device acceptance is outstanding. Verify real model quality and language support, notification permission denial, foreground presentation, locked-phone forwarding, action routing, disconnected retry, expiry and pairing changes on a separately authorized test build.
