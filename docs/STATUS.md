# Status — as of 9 October 2026

Where the project stands, what's left, and the non-obvious things already solved.

---

## Running the tests

    cd backend && npm test          # 173 tests — sign-in, the monthly allowance, error translation, condition normalisation and fallbacks, eBay title fitting, market-fit ranking, provider backoff and chain
    cd ios && xcodebuild test -project EasyListing.xcodeproj -scheme EasyListing \
      -destination 'platform=iOS Simulator,name=iPhone 17 Pro'   # 35 tests; if the name is ambiguous, pass id=<UDID> from `xcrun simctl list devices`

`npm run deploy` (from `backend/`) runs typecheck and tests before deploying.

---

## Working end to end

- **Listing generation.** Photos + optional notes → complete field sets for eBay, Vinted, Gumtree and FB Marketplace. Verified against the live backend. Output respects each platform's own vocabulary (eBay's "Used", Vinted's "Very good" scale, FB's "Used - like new") and inserts `[CHECK: ...]` placeholders rather than inventing details it can't see.
- **iOS app.** Installed and running on a physical iPhone 17 Pro. Camera and library import, history via SwiftData, per-platform tap-to-copy cards, deep links into the other marketplaces' apps.
- **eBay OAuth.** Connects, stores tokens in the Keychain, refreshes them.
- **Approved-account sign-in.** ✅ Apple and Google both verified working on 12 Oct 2026, with build 12 installed: the app opens only for an approved account, and generation and eBay posting are both refused server-side otherwise.
- **eBay listing, end to end.** ✅ **Working again as of 12 Oct 2026** — two listings published live from build 11, which is the first confirmation that the condition fix (eBay 2004, see the gotchas table) actually holds against a real publish. The chain: inventory item → category → category-valid condition → required item specifics → business policies → merchant location → offer → publish. Before that it had been broken since **27 Aug 2026**: one listing went out that day (an Apple Watch Sport Band), then every attempt until 9 Oct failed on the condition field.
- **Editing generated fields.** Every field is editable in-app before posting; eBay's condition uses a picker of valid enums. Edits feed the eBay payload, so what's on screen is what gets listed — **with one deliberate exception**: the Condition field shows eBay's human label ("Used") while the payload carries the enum (`USED_EXCELLENT`), because eBay's API only accepts the enum. `editedEbayDraft` overrides the enum only when the field's text resolves to one; the backend's `normaliseCondition()` maps the label otherwise. See the 2004 row in the gotchas table before changing either.
- **Readable errors.** eBay's numeric failures are translated into what went wrong and what to do (`lib/ebayErrors.ts`). The raw payload is kept out of the alert and attached to an "Email support" action instead.
- **Landing page** (`backend/app/page.tsx`, 10 Nov 2026). `/` used to read "Easy Listing API", which is what anyone following a promo link landed on. It now pitches the app and links to the App Store (id `6805925066`, constants in `lib/appStore.ts`). The root layout sets `itunes.appId`, so Safari on iPhone shows the native install banner on every page. Screenshots in `public/screens/` are the ones published on the App Store; replace them together if the store's change.
- **Rating prompt** (`ReviewPrompt.swift`, 10 Nov 2026). Asks via `requestReview` when a listing goes live on eBay, or on returning to the item list with 3+ finished items, at most once per app version. It deliberately does not ask on the first copy tap (that marks a listing `copiedOver`, but the seller is mid-paste) or on launch. Apple decides whether the sheet actually appears, and caps it at three a year, so "not shown" in a dev build is expected rather than a bug.

## Generation runs as a background job

Since 28 Sep 2026 the app doesn't wait on an HTTP request for its listings.

- `POST /api/generate/start` → `{ jobId }` immediately (202), work continues under `waitUntil`.
- `GET /api/generate/status/<jobId>` → `pending` | `ready` (with `result`) | `failed` (with `error`/`fix`).
- `POST /api/generate` is **unchanged and still live**, because builds already on phones call it. Both share `lib/generate.ts`.

Why: the old shape made the phone hold a connection open for as long as the provider took, and connections past ~60s were being cut. The seller saw *"The network connection was lost"* — and lost their photos with it, since the item was only created on success.

**The item is now saved with its photos before generation starts.** A failure leaves an item in the list marked failed, with a Retry that needs nothing from the seller. Closing the app is safe too: the job id is on the item, and `GenerationCoordinator.resumePendingWork()` picks it back up on next launch. A **local notification** fires when a job finishes while the app isn't in the foreground — local, so there's no APNs key, no device tokens on the server, and no change to what the privacy policy claims.

Job state lives in Vercel Blob under `jobs/<uuid>.json`. It's written `access: 'public'` because the attached store is public — it has to be, since eBay fetches listing photos from it by URL — and a second private store would mean a second token next to `BLOB_READ_WRITE_TOKEN`, with a real chance of clobbering the one the photo upload needs. The trade is acceptable *for this content specifically*: a job holds a draft of a listing the seller is about to publish publicly, under a random UUID, with no credentials and nothing about the seller. Put anything genuinely private in its own store instead.

**The job path and the synchronous route get different budgets, and it matters.** `generateListings` takes `budgetMs`/`perCallTimeoutMs`; the job route passes 240s/90s, the synchronous route keeps the short defaults (50s/35s). Those short numbers exist for one reason — the synchronous route holds a connection open, and connections past ~60s were being cut. A job holds nothing, so its only real ceiling is `maxDuration`.

Inheriting the short budget broke the paid fallback in a way that looked like the provider's fault: the chain correctly fell through to `claude-sonnet-5`, which then hit the 35s per-call cap and reported `TimeoutError`. That cap had been measured against Gemini Flash (14–25s); Sonnet with four images and a full four-platform response takes longer. Verified after the change: a complete result in 104s, having gone through two out-of-quota models and an overloaded third first. **Any per-call timeout here is a measurement, not a preference — re-measure it when the model or the schema changes.**

**Job state is read over the CDN, never through the Blob SDK.** This cost a real outage on 28 Sep: `readJob` used `get(..., { useCache: false })` so a finished job could never be served as stale "pending", but that made every poll a Blob *API* call, and the API rate-limits. With the app polling every three seconds the reads began returning `403 Forbidden`; the app treats a failed poll as "not finished yet" and kept waiting, so it sat on a spinner **while a completed listing was already sitting in the store**. Freshness now comes from `cacheControlMaxAge: 0` on the write instead, and reads are a plain `fetch` of the public URL at `BLOB_PUBLIC_HOST`.

The CDN rate-limits too, just far later — hammered back to back, about a third of reads 403'd, while the app's own three-second cadence never did. `readJob` retries three times over ~750ms, which took a 30-poll burst from 19/30 succeeding to 30/30. If the Blob store is ever replaced, `BLOB_PUBLIC_HOST` must be updated or every poll 404s.

Known housekeeping: job blobs are never deleted. They're small JSON, but they accumulate.

Verified live end to end on 28 Sep: start → 202 with a job id, four `pending` polls, then a terminal state carrying the seller-facing `error`/`fix`. The terminal state was a *failure*, because the free tier was exhausted — so the plumbing is proven and a successful payload through the job path still hasn't been seen.

## Sign-in, and who may use the app

Added 10 Oct 2026, **and verified working on 12 Oct** — signing in through the
app returns a session, the allow-listed account shows as able to post, and two
listings have since gone live through it, so the admit path is confirmed as well
as the refusal path.
**Sign in with Apple** (native) and **Google** (the backend's
web flow, so no Google SDK in the app and the client secret stays server-side —
same shape as the eBay sign-in). Both end at `/api/auth/session`, which verifies
the provider's identity token against that provider's published keys and mints
the app's own session JWT.

Why a session of our own: an Apple identity token lasts about ten minutes and
Google's about an hour, and neither can be refreshed without putting the
sign-in sheet back in front of the seller. The session lasts 60 days.

**The allow-list is enforced server-side on every eBay write**, in
`authoriseEbayPost()`, not merely used to hide a button. Hiding the button is a
courtesy; the endpoint is public, and publishing spends the seller's own eBay
account. `/api/ebay/post` and `/api/ebay/publish` both answer **403** with a
readable message when the caller isn't signed in or isn't on the list.

- `FREE_LISTINGS_PER_MONTH` (10) — the allowance a signed-in account gets each
  calendar month. **This is the limit people actually meet**, so it is the one
  that has to be explainable: "you've used your 10 free listings this month" is
  something a seller can plan around.
- `DAILY_LIMIT_TOTAL` (200) — a **circuit breaker**, not a product rule. Set it
  well above normal use: when it fires, somebody who has done nothing wrong is
  turned away for a reason they can neither see nor fix, so its message is
  worded as ours ("Easy Listing is over capacity right now… this is on our side,
  not yours") rather than as their allowance being spent.
- `UNLIMITED_ACCOUNTS` — accounts with no monthly cap. **Not a gate**: it only
  stops the owner being rate-limited by their own allowance while testing. Falls
  back to the old `ALLOWED_EMAILS` name.
- `AUTH_JWT_SECRET` — signs the session. Rotating it signs everyone out, which is
  the way to revoke every session at once.

**Usage is charged to the provider's `sub`, not the email.** That makes Apple's
"Hide My Email" a non-event: the relay address changes nothing, because nothing
depends on the address. Keying on email would have stranded every seller who
chose that option, with no fix available to them or to us. Sessions minted
before 12 Oct 2026 carry no `sub` and fall back to an email-derived key rather
than being signed out.

**The allow-list is gone (12 Oct 2026), and that was the point.** It gated the
app for about six hours. A list means a stranger who downloads the app installs
something that cannot work, with nothing they can do about it — and it would
have failed App Review 2.1 for exactly that reason. What bounds cost now is the
monthly quota, which has a number attached and so can be explained.

**Both escape hatches are gone too.** `GENERATE_REQUIRE_AUTH` and
`EBAY_POST_REQUIRE_AUTH` existed only to keep pre-sign-in builds working during
the rollout; the code paths are removed, and setting the variables does nothing.
A test asserts that.

**Generation is gated too, as of 12 Oct 2026.** `/api/generate` and
`/api/generate/start` both require a verified session, and the app shows
`SignInGateView` instead of the item list until there is one. That closes the
open-`/api/generate` App Store blocker recorded in
[APP_STORE.md](APP_STORE.md).

This matters more than the eBay gate: the daily caps in `lib/usage.ts` bound how
much an *identified* caller may spend, but the install id they key off is
self-asserted, so anyone who found the endpoint could mint a fresh one per
request. A verified email is the part that can't be invented. Note the asymmetry
— generation spends **our** AI key, whereas an eBay post spends the seller's own
eBay account through their own OAuth token, which is why one list governs both
and the tighter concern is generation.

The app gate is a courtesy, not the control: the backend refuses either way, and
`SignInGateView` exists so the refusal arrives as a sign-in prompt rather than as
an error on the seller's first photo. The screenshot UI test bypasses it, since
it runs on seeded local data with no network call.

**Two traps worth knowing.**

**Apple's "Hide My Email" defeats an email allow-list.** Choosing it hands over
a `@privaterelay.appleid.com` address, which will never match. The seller has to
pick "Share My Email" — and if they already chose otherwise, the only fix is
Settings → Apple Account → Sign in with Apple → remove Easy Listing, then sign
in again. `requireEmail()` says exactly that rather than failing opaquely.

**The Google client must be a "Web application" client, not an iOS one**, because
the code is exchanged by the backend with a client secret. Its authorised
redirect URI has to be `…/api/auth/google/callback`, matched exactly.

Two console steps that are **not** code and have to be done by hand: enable the
**Sign in with Apple** capability on the App ID in the developer portal (without
it, signing produces a profile lacking the entitlement and the build fails), and
create the Google OAuth client.

**Tested, 39 tests across four files.** The allow-list and session round-trip
(`lib/auth.test.ts`), real signature verification against a locally generated
key (`lib/authTokens.test.ts` — wrong audience, wrong issuer, expired, foreign
signing key, Apple's string-valued `email_verified`, missing email, Hide My
Email), the token exchange (`lib/googleOAuth.test.ts`), and the routes
themselves (`app/api/**/route.test.ts`). The route tests assert that an
unauthorised call reaches **no** eBay work at all — no blob upload, no inventory
item, no publish — because a gate that merely changes the response would still
have spent money and created listings. Checked by sabotage: making the empty
allow-list permit everyone, and making the escape hatch skip the list for signed
callers, each fail exactly the tests written for them. What remains unverified is
a real sign-in against Apple and Google, which needs the two console steps above.

Two test-infra traps, both of which cost a round trip:

- **Stubbing `globalThis.fetch` does not intercept a JWKS fetch.** jose's Node
  build reaches for `node:https` directly, so the stub is ignored and the test
  silently queries the real `appleid.apple.com` — which fails as
  `JWKSNoMatchingKey`, looking like a bad key rather than an un-mocked call. Mock
  `createRemoteJWKSet` to a `createLocalJWKSet` instead.
- **`vi.resetModules()` breaks `instanceof`.** `createRemoteJWKSet` caches its
  key set at module scope, so tests must re-import the module to stay
  independent — but each load defines a *different* `AuthError` class, and
  `rejects.toThrow(AuthError)` then fails on the correct error. Assert on the
  message in those tests.

## eBay posting explains itself, and runs in the background

**Unmapped eBay errors get explained by a model** (16 Oct 2026). The table in
`lib/ebayErrors.ts` still wins where it applies — free, instant, known-correct —
but anything it has never seen used to show eBay's own message, which is
frequently wrong about eBay's own error. 25019 claims the title "may contain
improper words"; it has meant a miscategorised accessory once and a charger
mentioned in a watch title once. Neither is what it says.

`explainIfUnmapped()` (`lib/ebayFriendly.ts`) asks a model to read the raw
payload and name the field to change, passing the listing title so it can quote
the offending words back. Two deliberate properties:

- **It cannot produce a second failure.** It runs inside a catch block that is
  already handling one, so both it and `explainEbayError` swallow everything and
  fall back to eBay's wording. A test asserts a throwing provider still returns
  the original error.
- **Short budget** — 12s chain, 8s per call. The seller is already looking at a
  failed spinner; a better message is not worth another wait.

**Posting runs as a background job** (`POST /api/ebay/post/start` → `jobId`,
polled at `/api/ebay/status/<jobId>`), for the same reason generation does: the
chain is inventory item → category → condition policy → aspects → policies →
location → offer → publish, which can run past a minute. Leaving the app
suspended it, the connection died, and the seller had no idea whether the item
had gone live. `POST /api/ebay/post` is unchanged and still live, because builds
already on phones call it.

The job's `ebayResult` carries `published`, so a draft and a live listing are
distinguishable without inspecting `listingId`. Photo upload happens *inside*
the job — a dozen photos is itself slow enough not to make the phone wait.

**iOS side** (`EbayPostCoordinator`, build 15): starts the job, stores
`ebayJobId` on the listing, polls under a background-task assertion, and
notifies on finish. `resumePendingWork` collects anything left running after a
relaunch, alongside the generation one.

Two details worth keeping:

- **A failure is written to the listing, not just shown.** `postError` /
  `postFix` persist, because a post can fail while the app is shut and an alert
  nobody is looking at is lost. The detail view surfaces it on next open.
- **A 404 from the status endpoint clears the job.** Otherwise a listing whose
  job blob had expired would sit on "Posting…" forever. The message tells the
  seller to check eBay first, because publishing can't be undone from the app.

It is a sibling of `GenerationCoordinator`, not a shared generic: the two differ
in what they write back, what the notification says, and what a failure means. A
shared base class would have been mostly `if isEbay`.

## Spend is bounded server-side

`/api/generate` and `/api/generate/start` refuse work past a daily allowance (`lib/usage.ts`), checked **before** generation starts — once a request reaches a paid model it has already cost money, so refusing afterwards would bound nothing.

Two ceilings, and they do different jobs:

- `DAILY_LIMIT_PER_INSTALL` (30) counts against an install id the app sends in `x-install-id`. That id is a random UUID in the Keychain — in the Keychain so a delete-and-reinstall doesn't hand out a fresh allowance, and random so it says nothing about the device or the person. It is **not a secret**: anyone can invent one, or send a new one per request. It shapes honest use; it does not stop abuse.
- `DAILY_LIMIT_TOTAL` (200) is what actually bounds the bill, because it holds however many ids a caller invents.

Requests with no id share one bucket named `unidentified`, which covers builds shipped before the header existed and anything hitting the endpoint with curl. `normaliseInstallId()` strips the id to `[A-Za-z0-9_-]` and 64 chars, because it lands in a blob path and a caller could otherwise choose their own storage layout.

**Usage is one blob per generation, not a counter.** A counter needs read-modify-write, and two requests arriving together would read the same number and write the same increment — the cap would leak under exactly the load it exists to stop. Counting is a prefix list bounded by the cap itself. Blob refuses an empty body, so each marker holds its own timestamp.

Verified live 29 Sep 2026 with the per-install limit temporarily set to 3: three requests accepted, the fourth and fifth refused with "You've used your 3 listings for today", and a different install id still accepted. Limits then restored to 30/200.

**This does not replace a spend limit on the provider key.** Code can be wrong; a ceiling set in the Anthropic console cannot be argued with. Set both — a **$15/month** organisation limit is in place as of 29 Sep 2026.

The two ceilings don't currently agree, deliberately. A generation with four photos and the full response is roughly 3–5p on Sonnet, so `DAILY_LIMIT_TOTAL` of 200 is about £8 of paid calls in a day — enough to exhaust a $15 month in two bad days. That's accepted for now, on the reasoning that the spend limit is a hard stop and the free models serve most traffic anyway, so the realistic failure is the app pausing rather than overspending. If real traffic arrives, lower `DAILY_LIMIT_TOTAL` (60 caps a worst-case day near £2.50) or raise the spend limit — the point is to pick which one gives way first, rather than find out.

**Briefly raised to 1000 on 10 Nov 2026, then put back to 200 the same day.** At 1000 a worst-case day is ~£30–40 of paid calls, which would make the $15 Anthropic spend limit (not this cap) the thing that gives way, failing generation for everyone. With no traffic data yet it was too soon to justify that; revisit once real usage is visible, and raise the spend limit in the same change if this goes up.

Known housekeeping: usage markers are never deleted, like job blobs.

## App Store screenshots

Captured by a UI test, the way fastlane does it — `ios/EasyListingUITests/ScreenshotTests.swift`:

    cd ios && xcodebuild test -project EasyListing.xcodeproj -scheme Screenshots \
      -destination 'platform=iOS Simulator,name=iPhone 17 Pro Max' \
      -resultBundlePath ./build/screenshots.xcresult
    xcrun xcresulttool export attachments --path ./build/screenshots.xcresult --output-path <dir>

iPhone 17 Pro Max gives 1320×2868, which is the 6.9" size Apple asks for. The `Screenshots` scheme is separate from `EasyListing` so a normal `xcodebuild test` doesn't boot a simulator UI.

The app is launched with `-seedScreenshotData` and fills an empty store from `ScreenshotSeed.swift`, so no network call, no paid model and no slice of the daily allowance is spent on pictures. **That file is wrapped in `#if DEBUG`** — verified by building Release and grepping the binary for it: zero matches. The seeded copy is real output from generations on 28–29 Sep, not invented, because a screenshot promising something the app doesn't say is a small lie to everyone who reads it.

Outstanding: the seeded items use flat colour swatches where the photos go, which reads as unfinished. Replacing `ScreenshotSeed.swift`'s `swatch()` with real item photos and re-running is the remaining work.

## Image encoding never runs on the main thread

`APIClient.encodedImages` resizes, JPEG-encodes and base64s every photo, and repeats the whole pass up to four times to fit the 3 MB upload budget. `NewItemView` separately resizes and encodes them again for storage. Both used to run on the main actor.

The symptom wasn't "slow" — it was **duplicate items**. Blocking the main thread means SwiftUI can't repaint, so tapping Generate left the button looking untouched: no spinner, no disabled state. The seller reasonably taps again, and the second tap lands. A `guard !isGenerating` (added in build 6) closes the same-frame race but not this one, because the taps are seconds apart with a frozen UI in between.

Both paths now run under `Task.detached(priority: .userInitiated)`. Keep them there: anything that resizes or encodes photos on the main actor reintroduces a frozen button, and the visible bug will be duplicates rather than slowness.

**`resized(maxDimension:)` means pixels, and must render at scale 1** (fixed 3 Dec 2026). `UIGraphicsImageRenderer(size:)` defaults to the *screen* scale, so on a 3x iPhone every "1600" stored photo was really 4800×3600 and every "1400" eBay upload pass rendered 4200×3150, about 53 MB per bitmap. `encodedImages` also resized every photo inside one `compactMap` with no `autoreleasepool`, and a detached task has no run loop to drain autoreleased bitmaps, so all of them stayed alive until the pass ended, for up to four passes. Symptom: **the app vanished when tapping Post to eBay**. Vercel logs showed `POST /api/ebay/refresh` → 200 and then nothing: `/api/ebay/post/start` never arrived, because the app died while encoding, before the upload. The phone wrote no crash report or JetsamEvent for it, so the cause was inferred from the code and the request trail rather than read from a stack trace. **Confirmed fixed on 4 Dec 2026**: the seller reported posting to eBay working again with 1.0.2 installed, after two crashes on 1.0.1. `ImageResizeTests` pins the pixel size. Photos stored before the fix are still 4800px on disk. They now decode one at a time, which is fine, but they're larger than they need to be.

**The eBay "complete your API migration by June 30, 2027" email does not apply to this app** (checked 3 Dec 2026). It targets the legacy Trading/SOAP APIs and Auth'n'Auth. The backend calls only the modern REST APIs (`sell/inventory/v1`, `sell/account/v1`, `commerce/taxonomy/v1`) with OAuth.

## Camera

Photos are taken with a **custom overlay** on `UIImagePickerController` (`showsCameraControls = false`), not the system controls. The stock camera confirms every shot with "Use Photo" / "Retake" and returns a single image, so photographing one item from four angles meant entering and leaving the camera four times. The overlay is a shutter that keeps shooting, a running count, and a Done button.

Two details the next reader shouldn't undo:

- **The delegate deliberately does not dismiss** after a camera capture. Staying put is the whole feature. It still dismisses for the library fallback, which returns one image.
- **`point(inside:)` is overridden** so the overlay only catches taps on its own controls; everything else must fall through to the live preview, or focus and zoom stop working.

Camera shots are copied to the camera roll with `UIImageWriteToSavedPhotosAlbum`, which needs `NSPhotoLibraryAddUsageDescription` — without that key the app crashes on the first save rather than showing a prompt. Library picks aren't re-saved; they're already there. The point is the copy-paste flow: Vinted, Gumtree and Facebook have no API, so the photos must be uploadable from the phone's own library later.

## Verified live

**The whole chain worked end to end on 28 Sep 2026**, through the background job, with the recommendation: `start` → job id → polls → `ready`, carrying a full four-platform listing and a `marketFit` ranking. For a pair of kids' barefoot shoes it put **Vinted first at £7–10** ("parents actively hunt for budget-friendly barefoot and school shoes with low postage costs"), eBay second at £8–12 noting fees and postage eat a low-value item, then Facebook and Gumtree at £5–8. The ranking reads like someone who has actually sold things, and eBay being ranked *below* a lower headline price is the fees-and-postage reasoning working rather than a bug.

Notably it succeeded on `gemini-3.5-flash-lite`'s **third retry** after two "high demand" refusals — the backoff in `lib/backoff.ts` earning its place, on a request that would have failed outright before it existed.

## Superseded notes

- **Marketplace recommendation (`marketFit`).** Ranks all four platforms by what the item should fetch, with a GBP range and a one-line reason each, plus a `bestPlatform` and a summary. Backend: `marketFitSchema` in `lib/schema.ts`, tidied by `normaliseMarketFit()` (`lib/marketFit.ts`, 10 tests). iOS: `MarketFitView` card above the platform picker, a ★ on the recommended tab, and the detail screen now opens on the recommended platform instead of always eBay. Built and compiling (simulator build green), but **no live generation has returned a `marketFit` payload yet** — every attempt on 28 Sep hit the free tier being out of quota on two models and overloaded on the third. The shape is covered by unit tests; the model's actual output is not yet eyeballed.

  The estimates are the model's read of the photos, not sold-price data, and the UI says so. Making them real means the eBay sold-listings work in "Ideas not yet built" below.

## Not finished

- **`Post to eBay` publishes immediately.** There's no way to correct a live listing from the app — you'd end it in Seller Hub. Drafts are the safe path.
- **Item specifics are model-chosen.** Required aspects are filled by an AI call at listing time and aren't shown for review before posting. Surfacing them in the app for confirmation would be a sensible next step.
- **Xcode Cloud is set up but unverified.** The workflow exists and `ci_scripts/ci_post_clone.sh` is in place; no build has been confirmed green yet. Note the `.xcodeproj` is now **committed** — Xcode Cloud validates the workflow's project reference before running the post-clone script, so generating it there was too late for the build to start at all. `project.yml` remains the source of truth; run `xcodegen generate` and commit the result after changing it.
- **Provider ceiling.** 60 free generations a day (three models × 20), shared across every install. Fine for one seller; not enough for testers, and nowhere near a public release. `lib/backoff.ts` absorbs capacity blips and the chain routes around a model that's out, but nothing raises the ceiling except a paid key.
- ~~**Long requests sometimes lose the connection.**~~ **Explained 25 Sep 2026.** The drops (measured at 60.41s, 60.37s, 60.37s, and twice at ~120s) were the client giving up while the function sat in a provider call that never returned — see the 300s timeout row in the gotchas table. With a per-call timeout in place, requests now complete in 15–18s and none have dropped. The budget is also capped under a minute now, because requests that ran past ~60s mostly didn't survive to answer.
- **Test coverage is partial.** 208 tests (173 backend, 35 iOS) cover the pure logic — field editing, price parsing, condition fallbacks, error translation. Anything touching eBay or the model is still verified by hand, since it needs live credentials.

---

## Decisions worth remembering

**Only eBay gets API posting.** Vinted, Gumtree and FB Marketplace have no public seller API, and automating them violates their terms and risks account bans. The deliberate design is: generate every field, then a guided copy-paste flow. This was chosen explicitly, not by omission.

**Providers are a fallback chain, cheapest first** — `resolveModelChain()` in `backend/lib/model.ts`, walked by `runWithProviders()` in `lib/provider.ts`. Gemini (free) serves the request; Anthropic (paid) picks up only what the free tier refused — no capacity, or past its 20/day cap. With one key configured the chain has one entry and behaves like the old single-provider path. The Vercel AI Gateway is used only when neither direct key is set; its free tier blocks *every* model, including ones tagged free.

**This reverses the original precedence**, which put Anthropic first for quality. The free tier's limits (below) made "best model first" mean "pay for everything", and the useful arrangement is the opposite: free by default, paid for the overflow. Cost tracks the free tier's failures rather than traffic.

Three details worth keeping:

- **Every provider call needs a hard timeout.** The budget alone can't stop a call that has already started. Anything calling a model directly must pass `abortSignal` or it can run to `maxDuration`.

- **The budget is shared across the chain**, each provider taking an equal slice of what remains and the last taking the rest. A quota rejection costs ~1s and hands almost the whole budget to the fallback; a slow overload can't eat the budget and leave the fallback no room.
- **Only failures the *provider* returned fall through.** A `TypeError` from our own prompt building stops there — the paid key would fail the same way and bill for it.

**Production runs on Gemini's free tier only** since 23 Sep 2026, across three free models since 25 Sep. Verified working end to end — a real request through the live endpoint returned schema-valid fields for all four platforms, with a flaw from the seller notes carried into the condition text. But it is **not reliable enough for anyone but you**: see the provider gotchas below for the 20-per-day cap and the sustained capacity failures. Both keys were configured, so the precedence above meant every generation silently billed to Anthropic; `ANTHROPIC_API_KEY` was removed from the production environment and `gemini-2.5-flash` took over. The code is unchanged — setting the key again reverts it. Two consequences worth remembering: the free tier's quota is **per project, shared by every install**, not per user; and free-tier terms let Google use submitted content to improve its services, which is why `/privacy` names Google and says so. `GENERATION_MODEL` is still `anthropic/claude-sonnet-5` but is only read in the unreachable AI Gateway branch.

---

## Model provider gotchas

| Symptom | Cause | Fix |
|---|---|---|
| `/api/generate` returns 500, log shows `404 NOT_FOUND … no longer available to new users` | Google retires Gemini model ids and 404s them for callers who hadn't used them before. `gemini-2.5-flash` was pinned as the default; Google's own error names the replacement. | Default is now `gemini-3.6-flash` in `lib/model.ts`; `GOOGLE_MODEL` overrides it. Don't pin an old id — read the 404's message, it tells you what to use. |
| `AI_RetryError: Failed after 3 attempts … This model is currently experiencing high demand` | Free-tier Gemini has no capacity guarantee. The AI SDK's own 3 retries happen within seconds, which is too short a window to ride out an overload. | `lib/backoff.ts` — model calls pass `maxRetries: 0` and retry through `withBackoff()` instead, waiting 2s → 6s → 15s → 30s (jittered) inside a budget |
| Every generation 500s after ~90s, log says `high demand` | Not a spike. Free-tier capacity for `gemini-3.6-flash` was unavailable for a sustained run — 0 of 5 requests succeeded, each having exhausted the full retry budget first | Nothing to fix in our code: backoff can't manufacture capacity. This is the argument for the fallback chain below |
| 429 `You exceeded your current quota` after ~20 generations | The free tier allows **20 generations per model, per project, per day** (`GenerateRequestsPerDayPerProjectPerModel-FreeTier`, quotaValue `20`). Per *project*, so every install shares the pool — but per *model*, which is the way out | `GOOGLE_MODELS` lists several free models, each carrying its own 20/day. The route also detects exhaustion and answers in ~1s with "Today's listing generations have run out" instead of retrying for 90s |
| `AI_NoObjectGeneratedError: response did not match schema`, 500 to the app | `generateResultSchema` had `ebayDraft.title: z.string().max(80)`. A title **two characters** over ("…Size EU 26 UK 8.5", 82 chars) failed validation and the entire generation was discarded — a complete, accurate four-platform listing thrown away, with `finishReason: 'stop'` proving the model had finished cleanly | The limit is real but belongs in code, not a validator: `fitEbayTitle()` (`lib/ebayTitle.ts`) trims to 80 at a word boundary, applied in `/api/generate` and in `lib/ebay.ts` where a seller-edited title also passes. The schema no longer rejects on length |
| A schema miss failed the request outright — no retry, no fallthrough | `isProviderFailure()` only recognised `APICallError` and `RetryError`, so `NoObjectGeneratedError` skipped the chain entirely | Included now. A schema miss is sampling luck as much as anything, another model is a fair bet, and on the free chain it costs nothing |
| `Vercel Runtime Timeout Error: Task timed out after 300 seconds`, despite a 45s budget | **The budget was advisory.** `withBackoff` gates whether to *start* another attempt and cannot interrupt one in flight, and `generateText` has no timeout of its own — so a `gemini-3.5-flash` call that never came back held the request until `maxDuration` killed it | `PER_CALL_TIMEOUT_MS` (25s) with a fresh `AbortSignal.timeout()` per attempt, passed into every `generateText` as `abortSignal`. An abort counts as a provider failure, so the next model gets the remaining time |
| `TimeoutError: The operation was aborted due to timeout` on healthy calls, right after a schema change | The per-call timeout is sized from how long generation *actually* takes, and that moves when the response gets bigger. Adding `marketFit` (a ranking, a price range and a reason per platform) pushed generation past the 25s cap that had been comfortable | Raised to 35s, chain budget 45s → 50s. **Re-measure after any schema change that makes the model write appreciably more** — the symptom looks like a provider fault but is self-inflicted |
| A guessed Gemini id 404s: `not found for API version v1beta, or is not supported for generateContent` | Model ids can't be guessed from the version number | A bad id costs nothing — it 404s before generating and the chain falls through — so probing is the cheap way to find valid ids. **Don't re-probe these:** `gemini-3.6-flash-lite`, `gemini-3.6-pro`, `gemini-3.5-pro`, `gemini-3.6-flash-latest`, `gemini-3.5-flash-latest` don't exist, and `gemini-2.5-flash-lite` is retired for new callers. The working set is exactly `gemini-3.6-flash`, `gemini-3.5-flash`, `gemini-3.5-flash-lite` — **60 generations/day, and there is no more free capacity to find.** Keep dead ids out of `GOOGLE_MODELS`: each one costs a wasted round trip on every request |
| A spent daily quota was being retried for the full budget | Google returns the daily cap as a **429 with `isRetryable: true` and a `retryDelay: 32s`**, indistinguishable from a per-minute rate limit by status or message. The quota id that tells them apart is in the *response body*, not the message. | `isExhaustedForTheDay()` looks for `PerDay` in the response body and treats it as terminal; per-minute limits stay retryable |

**The free tier cannot carry this app, and backoff doesn't change that.** Measured over ~15 live requests on 23 Sep 2026: one success, a sustained stretch where 0 of 5 succeeded despite full retry budgets, then the 20/day quota wall. `lib/backoff.ts` is in and does its job — it rides out genuine blips, it fails fast on config errors and on the daily cap, and 17 tests cover it — but no retry policy invents capacity or quota.

So the choice is now clear rather than open:

- **Personal use only, free.** 20 generations/day is plenty for one seller. This is where the project stands today.
- **Anything with testers or users needs a paid key.** 20/day is a *project* pool; five testers listing a few items each exhaust it before lunch.

**The chain now ends in a paid key** (28 Sep 2026). Free models are still tried first, in order, and Anthropic only sees what all three refused:

    gemini-3.6-flash  →  gemini-3.5-flash  →  gemini-3.5-flash-lite  →  claude-sonnet-5 (paid)

Verified live the day it was added, with all three free models unavailable: two out of quota (rejected in about a second each), the third busy through two retries, then `falling back to anthropic:claude-sonnet-5 (paid)` and a complete result — 77-character eBay title, `USED_GOOD`, a sensible ranking. About 50s end to end, which the app no longer feels since it polls a job rather than holding a connection.

Cost tracks *failures of the free tier*, not traffic. Two consequences worth remembering: on a day when the free quota is already spent, every request goes to the paid model, so the day you notice the bill is the day the free tier gave up early; and the log line says `(paid)` explicitly, so `vercel logs` will tell you which requests cost money. Actual spend is in the Anthropic console.

To go back to free-only, remove `ANTHROPIC_API_KEY` and redeploy — `resolveModelChain()` simply stops appending the paid candidate.

**The free part of the chain** (still first in line):

    GOOGLE_MODELS=gemini-3.6-flash,gemini-3.5-flash,gemini-3.5-flash-lite

Because the daily cap is per *model*, that is **60 free generations a day** rather than 20, and a model with no capacity falls through to the next one instead of failing the request. That 60 is the ceiling — six other model ids were probed and none exist, see the gotchas table. Ordered best-first, so quality degrades only once the better models are spent — `gemini-3.5-flash-lite` was checked by hand and produces all four platforms, a valid eBay condition enum, and keeps a flaw mentioned in the seller notes.

The env var reads `Sensitive` in Vercel (that's just `vercel env add`'s default), so its value can't be read back — it's recorded above for that reason.

`GENERATION_MODEL` in the production env still reads `anthropic/claude-sonnet-5`. It's inert — only the no-direct-key gateway branch reads it, and that branch is now unreachable twice over.

**Retry budgets are bounded by the iOS client, not `maxDuration`.** `APIClient.generateListings` gives up after 120s and the eBay call after 180s, so the budgets are 100s and 40s. Raising them means editing `APIClient.swift` and shipping a new TestFlight build first — the server going quiet for longer than the phone will wait just turns a clear error into a timeout.

**eBay tokens live only on the device**, in the iOS Keychain. The server never persists them; the app sends the access token with each request. This is also what the privacy policy claims, so keep it true.

**Photos are budgeted before upload.** Vercel rejects request bodies over 4.5 MB (measured: 4 MB passes, 4.5 MB returns 413). `APIClient.encodedImages` steps resolution and quality down until the encoded set fits in 3 MB.

---

## eBay gotchas already solved

Each of these cost a debugging round trip. They are all fixed, but the reasoning is worth keeping.

| Symptom | Cause | Fix |
|---|---|---|
| Keyset disabled, no RuName anywhere | eBay disables production keysets until you implement their account-deletion webhook | `app/api/ebay/deletion/route.ts` — GET returns `sha256(challengeCode + verificationToken + endpointURL)` |
| `vercel logs` shows nothing but the deletion webhook, and any real failure is already gone | eBay fires one notification per account closure across the whole marketplace — about two a minute — and each one produces a log record. At 50 retrievable records that leaves roughly a **25-minute** window, so the 2004 condition failure could not be read back at all and had to be caught by streaming `vercel logs --follow` while the seller retried. The handler also logged the **whole notification body**, which carries that person's `username`, `userId` and `eiasToken` — third parties' personal data in the request log, against both the route's own comment and `/privacy` | Log only `notification.notificationId` — that fixes the privacy leak, and is all this change can fix. **The log window cannot be reclaimed from application code**: one *request* produces one log record whether or not the handler logs anything (measured 12 Oct — a 403 with no `console.log` at all still occupied a record). Removing the log line entirely would change nothing. Nor does `--status-code` filtering recover old events: a 7-day query for 500s returned nothing, so the 9 Oct failures are simply gone. Catch failures live with `vercel logs --follow`, or set up a log drain if durable history is ever needed |
| `25709 Invalid value for header Accept-Language` | Node's `fetch` sends `accept-language: *` by default, which eBay rejects. We never set the header. | `ebayHeaders()` sets it explicitly from the marketplace |
| `25001 Core Inventory Service internal error` | Transient eBay fault | Retry once after 1.5s |
| `1100 Insufficient permissions` on taxonomy | The Taxonomy API needs eBay's **base** scope, which the seller token doesn't carry | Mint a client-credentials application token instead of re-prompting the seller |
| `20403 User is not eligible for Business Policy` | Account not enrolled in the Business Policies programme | `ensureBusinessPoliciesOptIn()` enrols via the Account API |
| `No <Item.Country>` when publishing | The offer has no merchant location | `ensureInventoryLocation()`, attached as `merchantLocationKey` |
| `25802 Input error` creating a location | The address had only `country`; eBay needs a postcode for UK locations | Set `EBAY_LOCATION_POSTCODE` |
| `25012 Invalid inventory location. Enter a full UK postcode` | A **partial** postcode (outward code only) is rejected at publish time, and `ensureInventoryLocation` reused the bad location instead of correcting it | Use the full postcode; the function now reconciles an existing location's postcode via `update_location_details` |
| `25021 The provided condition id is invalid for the selected primary category id` | The granular used grades (`USED_VERY_GOOD` = 4000, `USED_GOOD`, `USED_ACCEPTABLE`) are **media-only**; most categories accept only `USED_EXCELLENT` ("Used"). The model picked one freely, and the condition was set on the inventory item *before* the category was known. | `createListing` now resolves the category first, then `supportedCondition()` checks `get_item_condition_policies` and degrades to the nearest accepted grade |
| The same 25021 **after** that fix shipped | eBay's filter syntax `categoryIds:{123}` needs the braces **percent-encoded**; unencoded, the lookup 4xx'd and the code silently returned the original condition | Encode as `%7B…%7D`; log lookup failures instead of swallowing them, and degrade media-only grades to `USED_EXCELLENT` when the policy can't be read |
| `25002 The item specific Type is missing` | Categories require their own item specifics (aspects), which vary per category and so can't be generated up front — the category isn't known until listing time | `requiredAspects()` fetches them, `chooseAspectValues()` (in `lib/aspects.ts`) has the model fill them from the listing text, constrained to eBay's allowed values |
| `25019` on a smart watch whose **title mentions a charger** | Same error id, different cause, and the one actually hit on 16 Oct. The item was a Fitbit Charge 6 in the correct Smart Watches category; the title read "…Boxed with Charger". eBay bars mentioning accessories that normally come in the box, because it reads as a miscategorised bundle: *"since smart watches usually come with a charger, don't add 'charger' to your title"* | The generation prompt now tells the model not to mention in-box accessories in an eBay title. The 25019 fix text no longer names a single control either — it says Title, Category **or** item details, because two causes share the id and only eBay's appended guidance tells them apart |
| `25019 Cannot revise listing… may contain improper words` | **Nothing to do with the words.** eBay's `message` and `longMessage` both guess at profanity; the real reason sits in `errors[0].parameters` — here `LP_Miscat_SmartWatch_Accessories`, meaning an Apple Watch *band* had been filed under a smart watch category rather than Smart Watch Accessories. `suggestCategory()` took `categorySuggestions[0]` unconditionally, and eBay's own ranking puts the watch category first for "Apple Watch band" — then rejects it at publish | Two parts. `ebayGuidance()` (`lib/ebayErrors.ts`) pulls the plain-text parameter — skipping the HTML duplicates, the rule name and the numeric id — and appends it to the fix, so the seller is told which category eBay actually wants. `pickCategory()` (`lib/ebayCategory.ts`) then prefers the highest-ranked suggestion under an Accessories branch when the query reads as an accessory, leaving eBay's ranking alone otherwise |
| `2004 Invalid request`, `reason: Could not serialize field [condition]` | **Every post has been sending a display label, not an enum, since 27 Aug 2026.** A generation carries the condition twice: `ebayDraft.condition` is zod-constrained to a real enum, but the *visible* "Condition" field is free text, and `generate.ts`'s prompt lists eBay's fields without naming the enums (unlike Vinted/Gumtree/Facebook, which have their scales spelled out) — so the model writes `"Used"`. `editedEbayDraft` then overwrote the good enum with that label on every post, edited or not. `pickCondition` masked it: an unrecognised value hit `Object.keys(CONDITION_IDS).find(accepts)` and *usually* resolved to something valid, so it only surfaced when the category's condition-policy lookup failed or returned nothing | `normaliseCondition()` (`lib/ebayConditions.ts`) maps human wording from all four platforms' vocabularies to the enum, called at the top of `supportedCondition()` so both the policy-found and policy-missing branches are covered; unrecognisable text throws a seller-actionable error instead of being forwarded. iOS `editedEbayDraft` now only overrides the enum when the field text resolves to one (`EbayDraft.resolvedCondition`), and the picker reads `EbayDraft.conditionEnums` so the two lists can't drift |

**The old `pickCondition` fallback could list a used item as NEW.** `Object.keys(CONDITION_IDS).find(accepts)` walked the enums in declaration order, and `NEW` is first with id `1000`, which most categories allow — so any condition it couldn't map became `NEW`. A for-parts item would have gone live as brand new. Fallbacks are now bounded to the grade's own family (`CONDITION_FAMILIES`) and step to the nearest grade within it; when nothing in the family fits, the original enum is returned so eBay answers 25021, which already translates into something actionable. Mislabelling condition on a live listing is worse than a failed post, so this deliberately prefers failing.

Two eBay-side setup steps that are done and shouldn't need repeating: the seller account is **enrolled in Business Policies**, and **one policy of each type** (postage, payment, returns) exists.

**The one successful publish (27 Aug) predates the bug above.** `cacb2b6`, which introduced `editedEbayDraft`, landed at 14:20 that same day — so the listing went out just before the clobbering was wired in, and nothing published between then and 9 Oct 2026. Treat "it worked once" as evidence about the pre-`cacb2b6` path only.

---

## Environment traps

- **`npm run deploy` is run from `backend/`**, and the script cds to the repo root itself before calling `vercel`. Running it from the repo root fails with `ENOENT: no such file or directory, open '.../package.json'` — there is no package.json there. The earlier note here said "deploy from the repo root", which is true of the `vercel` invocation and wrong as an instruction.
- **Never call bare `vercel deploy` from inside `backend/`.** Vercel's configured root directory is already `backend`, so that creates a stray project named `backend`. This happened twice; both were deleted. This is what the script's `cd ..` is for.
- **Vercel returns `[SENSITIVE]` placeholders** for sensitive env vars, so `vercel env pull` can't be used to test with real credentials locally.
- **Env changes need a redeploy**, and the deploy must be created *after* the change. One redeploy raced an env update and silently used the old value.
- **`vercel project rm` is interactive** and ignores `--yes`. Piping `yes |` into it loops forever — use the REST API to delete a project.

## iOS build notes

- **Signing:** team `7RYYQ8M5X5`, set as `DEVELOPMENT_TEAM` in `ios/project.yml`.
- **Installs fail while the phone is locked** (`kAMDMobileImageMounterDeviceLocked`). Unlock first; disabling auto-lock helps.
- **First launch needs the certificate trusted** at Settings → General → VPN & Device Management.
- **Free personal signing expires after 7 days.** When the app stops opening, rebuild and reinstall — history survives, since SwiftData is on-device.
- **The app icon is generated from `ios/icon.svg`**, so it can be edited as text rather than redrawn. It is a **barcode**: five bold bars on cream, the middle one clay. Five thick bars rather than a realistic seven-plus because at 29px — Spotlight and Settings, where the icon spends most of its life — alternating thin bars merge into a striped smudge. Flat rather than gradient for the same reason: the plum-to-near-black fade it replaced went muddy small. Keep the mark filling roughly 55–60% of the canvas; the first cut of this icon filled 46% and read as small and timid. To rebuild it:

      qlmanage -t -s 1024 -o . icon.svg && mv icon.svg.png icon.png
      sips -s format jpeg -s formatOptions best icon.png --out icon.jpg
      sips -s format png icon.jpg --out EasyListing/Assets.xcassets/AppIcon.appiconset/icon-1024.png

  The JPEG hop is not pointless: the App Store rejects an icon with an alpha channel, `qlmanage` always writes one, and `sips` has no flag to drop it — a JPEG round trip is what actually clears it. Check with `sips -g hasAlpha`; it must read `no`.
- `EasyListing.xcodeproj` is **committed**, not gitignored — Xcode Cloud validates the project reference before it runs the post-clone script, so generating it there is too late. `project.yml` is still the source of truth: run `xcodegen generate` after editing it and commit the result. (This line said "gitignored" until 25 Sep 2026, contradicting the note under "Not finished".)

---

## Ideas not yet built

- Bulk mode: several items in one session.
- Price research: check eBay sold listings for a realistic figure rather than the model's estimate. This is now also what would put real numbers behind `marketFit`'s ranking — at present every range on that card is inferred from the photos. eBay's sold data needs the Marketplace Insights API, which requires separate approval; the other three platforms have no equivalent, so their ranges would stay estimates either way.
- Marking an item as sold, and tracking which platform sold it.
- Tests around `lib/ebay.ts` — the error paths are intricate and all hand-verified so far.

---

## TestFlight distribution

✅ **Working, verified installed.** Enrolled in the Apple Developer Program, app created in App Store Connect (`com.samperrone.easylisting`), API key generated, and the app installed on the iPhone from TestFlight. Replaces the 7-day free-signing expiry with **90-day** over-the-air builds.

**Build 14 uploaded 12 Oct 2026**, verified `VALID`. Per-account monthly
allowance in place of the allow-list — the first build anyone can sign into and
use. **Builds 12 and 13 are superseded**: they expect a `canPostToEbay` field
the session endpoint no longer returns, so their eBay buttons never appear.
**1.0.1 (build 1) uploaded and submitted for review 10 Nov 2026** (state `WAITING_FOR_REVIEW`, auto-release on approval) — the rating prompt, plus background eBay posting from 16 Oct, which build 14 predates. Build numbers restart per marketing version, so export numbered it 1. **Its first archive failed** while Debug builds and every test passed: `ReviewPrompt` referenced `ScreenshotSeed`, which is `#if DEBUG`. Version 1.0.1 was created, build attached and What's New set through the API, but **`ASC_KEY_ID` (`5LGP386KP6`) is refused with 403 "The API key in use does not allow this request" on `POST appStoreVersions`** — it can upload and read builds, not manage versions. `WTZ5R5WGCQ` (same issuer) can. Anything Debug-only must not be named from shared code; run `xcodebuild … -configuration Release build` before `release.sh` whenever a change touches it.

**1.0.2 (build 1) uploaded and submitted for review 3 Dec 2026 as a hotfix**. The seller confirmed the fix on device on 4 Dec. (`WAITING_FOR_REVIEW`, auto-release on approval; version created, build attached and submitted entirely through the API with key `WTZ5R5WGCQ`) for the crash on Post to eBay (photos resized at 3× screen scale; see "Image encoding never runs on the main thread"). 1.0.1 was `READY_FOR_SALE` at the time. Backend unchanged, because the crash happened before any request was sent.

For 1.0: attach build 14 or later to the App Store version. **Build 13 uploaded 12 Oct 2026**, verified `VALID` through the API — the barcode icon (five bold bars on cream, the middle one clay), replacing the plum tag. The icon asset inside the `.ipa` was checked too, not just the source SVG: `AppIcon60x60@2x.png` renders the barcode and reports `hasAlpha: no`. **Build 12 uploaded 12 Oct 2026**, verified `VALID`. Requires an approved sign-in to open the app at all, and sends the session on generation as well as on eBay writes — the build that let `GENERATE_REQUIRE_AUTH` be removed. **Build 11 uploaded 10 Oct 2026**, verified `VALID` through the API rather than trusted from altool's output. Carries the eBay condition fix *and* Apple/Google sign-in with the eBay allow-list. **Builds 9 and 10 are both `VALID` too** — the two uploads on 29 Sep that reported failure did register after all, which is why export numbered this one 11. **Build 8 uploaded 29 Sep 2026** (`5e5aa0e7-0950-488c-b67c-8dbe8461efcf`) — plum icon. **Build 7** (`d7683c8a-a9be-4911-beff-fd5c4264ca0a`) — sends `x-install-id`, so each install counts against its own daily allowance rather than the shared bucket; attach build 8 or later to the App Store version, never 6 or earlier. **Build 6** (`c1bf23ed-2ffd-4300-b8cc-0961fc31c9ec`) — burst camera capture, camera-roll saving, and a guard against one tap creating two items. **Build 5** (`ba9a5ac9-8831-4a0e-a72c-c4c8ddcdf468`) — fixes build 4's placeholder title, which doubled as a progress message and so stuck at "Writing listings…" on any item whose job failed. **Build 4** (`fd50b368-4a7d-4b74-8c43-a125459abd9d`) — background generation, save-before-generate with Retry, and local notifications. **Build 3** (`cf365bc6-666a-4f8c-9387-af1f6408508d`) — the coral icon and the "Where to sell" ranking card. **Build 2** (25 Sep, `e5cae045-19c9-454f-b850-992cf73b0b03`) was byte-identical to build 1: no iOS file changed between them, so it shipped nothing. Check `git diff <last-build>..HEAD -- ios/` before uploading; backend changes reach existing installs on deploy and need no build at all.

Note for testing build 3: the recommendation card only appears on items generated **after** the `marketFit` backend change, because the ranking is stored per item at generation time. Existing history shows the old behaviour.

Two steps that are easy to miss, both of which cost time here: a tester has to be **added to an internal group** (creating the group isn't enough — the group's Invites column reads `–` until someone is in it), and a newly-added tester takes **a few minutes to appear** in the TestFlight app. Use an **Internal** group; external ones need Beta App Review first.

To ship a new build: `cd ios && ./release.sh` — export assigns the build number (see below), so there's nothing to bump for a build. For a new **App Store version**, bump `MARKETING_VERSION` in `ios/project.yml` (1.0.1 since 10 Nov 2026, for the rating prompt). Until then `Info.plist` held a literal `1.0`, so `MARKETING_VERSION` was ignored exactly the way `CURRENT_PROJECT_VERSION` is; it now reads `$(MARKETING_VERSION)`. (needs `ASC_KEY_ID` and `ASC_ISSUER_ID` exported; the `.p8` lives in `~/.appstoreconnect/private_keys/`).

**`UPLOAD SUCCEEDED with no errors` is not proof the build arrived.** On 29 Sep 2026 two consecutive build 9 uploads printed that line and exited 0, while the log also carried `CHANGE UPLOAD STATE TO COMPLETE (…): received status code 500` from Apple — and the build never appeared in App Store Connect at all. Archive and export were clean both times; it was an Apple-side outage.

So verify against the API rather than the upload output — `ios/asc_builds.py`
does exactly that, listing each registered build and its processing state:

    python3 -m venv /tmp/ascvenv && /tmp/ascvenv/bin/pip install pyjwt cryptography
    /tmp/ascvenv/bin/python ios/asc_builds.py <issuer-id>

A build in state `VALID` has finished processing and is in TestFlight;
`PROCESSING` means wait. A build that isn't listed did not arrive, whatever
altool said. (The venv is because pyjwt and cryptography aren't project
dependencies and the system python has neither.) If `grep -c "internal server error"` on the release log is non-zero, treat the upload as failed no matter what the last line says, and retry later. **The build number does not stay free, though** — this line used to claim it did. On 9 Oct 2026 an export chose **11**, and Xcode picks that by asking App Store Connect for the highest existing build and adding one, so 9 and 10 were both registered despite those two uploads reporting failure.

There are **two** keys in that directory. `5LGP386KP6` is the one that works — `WTZ5R5WGCQ` is stale or for something else. The issuer ID is a UUID that appears nowhere on disk — confirmed by searching the shell profiles, the repo and `~/.appstoreconnect` on 10 Oct 2026. It comes from **App Store Connect → Users and Access → Integrations → Team Keys**, where it is the "Issuer ID" row *above* the table of keys. Neither it nor the key belongs in the repo; keep both in your shell profile instead, so `release.sh` needs no arguments:

    export ASC_KEY_ID=5LGP386KP6
    export ASC_ISSUER_ID=<the-uuid>

Both are in `~/.zshrc` as of 12 Oct 2026, so `release.sh` and `asc_builds.py`
need no arguments and the issuer no longer has to be hunted down.

`release.sh` takes about 2 minutes end to end (archive ~1m40s, export ~2s, upload ~5s), then 5–15 minutes of processing before the build appears in TestFlight.

`ios/refresh.sh` — the free-signing rebuild/reinstall script — is now redundant, but kept in case the membership lapses.

Ignore App Store Connect's **Distribution** tab entirely: screenshots, App Privacy, and "Add for Review" are for a public release. Internal TestFlight testing needs none of them and skips Beta App Review.

**`CURRENT_PROJECT_VERSION` does not set the uploaded build number** — and never has, despite what this file said until 9 Oct 2026. Two reasons, either of which is enough:

- `EasyListing/Info.plist` holds a **literal** `CFBundleVersion` of `1`, not `$(CURRENT_PROJECT_VERSION)`, so the setting in `project.yml` never reaches the built app. The archive really does come out as build 1.
- `ExportOptions.plist` omits `manageAppVersionAndBuildNumber`, which **defaults to true** for an `app-store-connect` export. So `-exportArchive` asks App Store Connect for the highest build on this version and stamps the next one. That is what has numbered every build to date, and why they came out sequential while `project.yml` said something else entirely.

So there is nothing to bump: export assigns the number. Read it back from the exported artifact rather than assuming — `plutil -extract CFBundleVersion raw` on `build/export/EasyListing.ipa`'s `Payload/EasyListing.app/Info.plist`, or the `buildNumber` in `build/export/DistributionSummary.plist`. Note the `.xcarchive` still reads `1`; only the exported `.ipa` carries the real number. To take control of numbering instead, set `CFBundleVersion` to `$(CURRENT_PROJECT_VERSION)` in `project.yml`'s `info.properties` *and* set `manageAppVersionAndBuildNumber` to `false` — both, or export will keep overriding it.

**A public App Store release is a different project**, not a packaging step. Draft metadata, the review checklist, and the blockers are in [APP_STORE.md](APP_STORE.md). The old blocker — `/api/generate` having no auth at all — was closed on 12 Oct 2026 by the approved-account gate. **The blocker is now the gate itself**: an allow-list means an App Review reviewer signs in, isn't on the list, and sees a dead app, which is a certain 2.1 Completeness rejection. Replacing it with a real access model (subscription, bring-your-own-key, or metered free tier open to anyone who signs in) is the work, not extending the list.
