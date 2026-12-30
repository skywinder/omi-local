# Live claim review for Omi Next

Optional source module for iPhone and Apple Watch. It is outside the generated app and its normal build inputs. The only input is a window of recognized text. There is no audio, network client, server setting, model download, file storage or analytics.

## What a comparison means

Select a model to start a session. The default is off. Alerts and sharing quotes with the current watch are independent, initially off choices. Changing the model or closing the feed clears the session. The interface defaults to English and also supports Russian.

- **Local number comparison** uses a deterministic rule. Two statements must have a single different decimal number in the same wording and units. It works without an LLM. It can miss paraphrases and cannot tell whether a value legitimately changed.
- **Apple on-device model** needs iOS 26+, a [ready system model](https://developer.apple.com/documentation/foundationmodels/systemlanguagemodel) and a [supported input language](https://developer.apple.com/documentation/foundationmodels/supporting-languages-and-locales-with-foundation-models). Interface language and model support are separate. There is no cloud fallback. The model gets a fresh session with no tools. Its constrained answer can only propose an earlier source index and two literal differences.
- Both use up to six earlier finalized lines and optionally up to four reviewed on-device excerpts supplied by the host as ClaimQuote values with a source title and locator. The default reference list is empty. With no earlier source there is nothing to compare. Never supply unreviewed model output as a reference.
- The evidence check rejects invalid, missing, repeated or misattributed spans and requires chronological live quotes. The UI shows both statements and their origin. A possible discrepancy is a reason to check the context. Neither the speech recognizer nor either model establishes truth. Questions and uncertainty markers are filtered conservatively but language understanding is imperfect.

## Session contract

Use a fresh ClaimReviewSession per library binding or call configure(nil) before unbinding. Send a replacement window of up to 16 rows in transcript order, each with a stable integer key, text, relative start in milliseconds and an explicit final boolean. Each snapshot carries the current feed token and an increasing revision. Drop drafts, translations, speaker metadata and saved history at the producer. A correction or withdrawal removes obsolete cards and corresponding alerts. Late model results must still match their input and source.

The session retains only the current window, up to six cards for at most ten minutes and a bounded in-memory repeat filter. Repeating a comparison in either order suppresses another alert for ten minutes. Different alerts are spaced by at least 30 seconds. Review processing is serial, with cancellation requested after eight seconds. Never await it from capture or journal work.

## Synthetic check

From the repository root on macOS with Xcode and pytest available, run

~~~sh
python3 -m pytest -q -p no:cacheprovider scripts/dev-harness/tests/test_next_claim_review.py
~~~

The existing transport-unit harness runs this test on macOS. It compiles a small host executable, injects a model and notification sink and uses synthetic text and controlled races. It never opens a real model, asks for notification permission or starts a simulated or physical device.
