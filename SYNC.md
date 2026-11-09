# Sync design: replication between devices

Written 2026-11-09, **premise corrected the same day** after the first draft
guessed wrong about what was wanted. The original version designed one-way
backup. The actual requirement is that each device works on its own and
reconciles bills, menu and settings whenever there is internet. That is
replication, which is a larger thing, and section 1 now says so.

Phase 1 was built on "no server, no internet, nothing leaves the device", and
`PLAN.md` §8 put sync out of scope on purpose. This reverses that, so it is
worth saying plainly what problem it solves and what it costs.

---

## 1. What this is for

Two different things were being confused, and they are worth separating
before anything else, because they cost very different amounts.

**Backup** is one-way. Each bill is copied to the cloud shortly after it is
rung up, and nothing ever comes back down. It solves the risk `CA_REVIEW.md`
§5 names: if this phone is lost, dropped or stolen, every bill the restaurant
has issued is gone, and the GST record with it. It needs no conflict rules,
because nothing on the device is ever overwritten by something remote.

**Replication** is two-way. Every device holds a full copy, works on its own
with no internet, and reconciles with the others when there is some. It
solves a different problem: two tills during a rush, or a tablet at the
counter and a phone at the gate, each able to sell and each seeing the same
menu and prices. It costs conflict rules, because two devices can change the
same menu item while neither can see the other.

**The requirement is replication.** So:

> **Decision 1. Full replication, built bills-first in two layers.**
>
> **Layer A, bills upward.** Bills are immutable once written, so they cannot
> conflict: this is pure append, and it is also the whole of the data-loss
> risk.
>
> **Layer B, menu, settings and staff in both directions.** These are
> mutable, so this is the layer that needs a conflict rule and most of the
> care.

Bills-first is sequencing, not a smaller version of the request. Layer A is a
strict subset of layer B's machinery: the same queue, the same auth, the same
rules, the same target. Nothing built for it is thrown away. It is first
because it is the part where getting it wrong loses a tax record, and because
layer B is unusable without the account and rules that layer A establishes.

**One consequence that cannot be deferred.** A second till makes
`CA_REVIEW.md` §2 load-bearing: each device keeps its own invoice series
(`A/2627/000123`, `B/2627/000041`), because the alternative is a server
assigning numbers, which stops a till with no internet from billing at all.
The CA review is parked, which is fine while there is one device. **It stops
being fine the day a second device issues a real bill**, and that one
question should be answered before then rather than after.

## 2. What was checked today

Versions read from the pub.dev API, not from memory, the same way `PLAN.md`
did it.

| Package | Version | Published | Needs |
| --- | --- | --- | --- |
| `firebase_core` | 5.1.0 | 2026-10-23 | Dart ^3.6.0, Flutter >=3.27.0 |
| `cloud_firestore` | 7.1.0 | 2026-10-23 | Dart ^3.6.0, Flutter >=3.27.0 |
| `firebase_auth` | 7.0.1 | 2026-10-23 | Dart ^3.6.0, Flutter >=3.16.0 |

All three satisfy Dart 3.13.7 and Flutter 3.47.9.

**The dependency resolution was run, not assumed.** `flutter pub add
--dry-run firebase_core cloud_firestore firebase_auth` resolves: 11
dependencies change and nothing conflicts. This mattered more than usual
here, because this project already lost `package:image` to a clash between
`excel` and `archive`, and `excel` still pins `archive` to 3.x. Firebase does
not touch it.

**Run on 2026-11-09, during milestone 3. All three answered:**

- **The KGP problem is now wider.** The warning used to name one package and
  now names two: `firebase_core, workmanager_android`. Future Flutter
  versions will fail to build on either. It is still a warning, the build
  succeeds, and the mitigation is unchanged (it is the plugins' to fix), but
  the "one dated, one-package problem" framing in PLAN.md no longer holds.
- **Firebase costs 1.1 MiB on arm64**, 22,828,923 bytes to 23,938,016, a
  4.9% increase. Measured on the same `--split-per-abi` artifact both times.
- **It coexists with the native-assets hook.** The release APK builds with
  SQLite still compiled from source, and **without a `google-services.json`**,
  which matters: the project can be wired up later without the build being
  blocked on it now.

## 3. The decisions, each one vetoable

**Decision 2. SQLite stays the single source of truth, and Firestore's
offline persistence is switched off.**

Firestore has its own offline cache, and turning it on would be the obvious
move. It is the wrong one here. The app would then hold two durable copies of
the same bills, written by two different mechanisms, and the one the CA cares
about is the SQLite file. Two sources of truth is how a bill ends up existing
in one and not the other, with no way to say which is right. The outbox and
an explicit push keep exactly one writer and exactly one authority.

**Decision 3. One Firestore document per bill, with lines and payments
embedded.**

Not a subcollection. Three reasons: a single write either lands or does not,
so a bill is never half-uploaded; it costs one write instead of eight, which
matters against the free tier; and it matches how a bill is actually read
back, which is whole or not at all. A twenty-line bill is a few kilobytes
against Firestore's 1 MiB document limit.

**Decision 4. Upward only, append-only, enforced in the security rules.**

The rules allow `create` under an outlet and deny `update` and `delete`
outright. The app's own immutability rule then holds on the server too,
rather than only in Dart. A cancellation is already a new state on the bill
in SQLite, so it is pushed as a separate small document rather than an edit.

**Decision 5. Invoice numbers stay device-local. The server never assigns
one.**

This is not negotiable without giving up offline billing. The moment a number
comes from the server, a till with no network cannot issue a bill, which is
the one thing this app exists to do. Each device keeps its series prefix, as
today.

This is the single sync decision that touches the CA question you have
parked. `CA_REVIEW.md` §2 asks whether one series per device is acceptable.
Sync does not make that worse, but a second till is what makes the question
real, so it has to be answered before a second till, not before this.

**Decision 6. The `outbox` table is the queue, and it already exists.**

`bill_repository` and `menu_repository` write to it inside the same
transaction as the bill, and `db.dart` already indexes it on unsent. That was
built in phase 1 for exactly this and nothing has read it since. A drainer
takes unsent rows oldest first, pushes, and marks them sent.

**Decision 7. Billing never waits for the network, ever.**

The drainer runs off the billing path entirely. A push that fails is a row
that stays unsent and is retried with backoff. No screen blocks on it, no
save is slower because of it, and the app keeps working for days offline with
the queue growing. This is the property that must be protected by a test, not
by intention.

**Decision 8. A `SyncTarget` interface with a fake, exactly like `Printer`.**

The whole test suite must keep running with no network and no Firebase
project. The printing layer already proved this shape works: an interface,
three implementations, a fake that tests use. Sync gets the same, so the
drainer, the retry logic and the queue are testable without touching
Firestore.

**Decision 9. One Firebase account per outlet, email and password, entered
once.**

Anonymous auth cannot be scoped safely, because any client can mint an
identity and the rules have nothing trustworthy to key on. The owner enters
an email and password once in Settings, the device holds the refresh token,
and the rules allow writes only under that account's outlet.

**Decision 10. Region `asia-south1` (Mumbai).**

Closest to Andhra Pradesh, and it keeps the data in India, which is the
easier answer when the CA eventually asks. **This choice is permanent:** a
Firestore database's location cannot be changed after it is created, so it is
worth getting right on the first attempt rather than discovering it later.

**Decision 11. Layer B resolves conflicts by last write wins, per whole
record, on a server timestamp.**

Two devices edit the same item offline; one of them has to lose. Whole-record
last-write-wins is predictable and explainable to the owner: the most recent
edit is the one that survives. Per-field merging sounds kinder and is worse,
because its failure mode is an item with one device's name and the other's
price, which nobody chose and nobody notices.

The timestamp is assigned by the server, not by the device. Till clocks drift
and are set by hand, and a device a day fast would otherwise win every
argument for ever.

**Decision 12. Nothing is ever deleted, so there are no tombstones.**

The menu already deactivates rather than deletes, as `menu_repository` says
at the top, and bills already cannot be removed. That is the single biggest
simplification available to a replication design and this app has it for
free, because it was built that way for tax reasons rather than for sync.

**Decision 13. Down-sync is a pull with a cursor, not a live listener.**

A listener keeps a connection open and reacts in seconds, which sounds right
until you remember what this device is: a till that is offline for hours,
then on wifi for minutes. A pull on launch, on resume, and on an interval
matches that, uses a predictable number of reads, and has no behaviour that
only shows up when the connection drops mid-stream. Menu changes do not need
to arrive in seconds.

**Decision 14. Staff records replicate. Lockout state does not.**

A new cashier should appear on the other till. A lockout should not: it is
about a person standing at one physical device, and replicating it would let
somebody lock a cashier out of every till in the building from one of them,
mid-service.

The cost is honest and worth stating: an attacker with two devices gets two
lockout budgets instead of one, so a 4-digit PIN is somewhat weaker across
several tills than on one. With 5 attempts before a lockout that is 10 guesses
out of 10,000 rather than 5, which is a trade worth making against the
alternative of a remote denial of service on the till.

**Decision 15. Bills still never come down.**

Layer B is two-way for menu, settings and staff. It is not two-way for bills.
A bill belongs to the device that issued it and its number comes from that
device's series. Other devices may read bills for reports, but nothing writes
a bill it did not ring up, and the rules already refuse it.

**Decision 16. The device does not decide which outlet it writes to.**

Added 2026-11-09, building 3b. The obvious design is to store the outlet id
on the device and hand it to the target. That is a configuration value that
can be wrong, and a wrong one means a till quietly writing another
restaurant's collection.

Instead the outlet id is read out of the signed-in account's `outletId`
custom claim, and the security rules check the same claim on the way in. A
claim can only be set from a trusted environment, so the device holds no
configuration to get wrong: the worst a misconfigured device can do is fail
to write at all. `outletIdFromClaims` is the only place that reads it, and it
refuses a claim that is missing, blank or of the wrong type rather than
defaulting, because an empty string would make the path `outlets//bills/...`.

**Decision 17. Signed in and signed in with a usable claim are different
states, and the screen says which.**

Also 3b. The confusing failure is not a wrong password: it is a right one.
The claim is normally set on the account after it was created, and a device
holds its ID token for an hour, so a till can be correctly signed in, with
the claim correctly set on the server, and still have every write refused by
a token that predates the claim.

So `SyncAccountState` separates `signedOut` from `notLinked`, and the Cloud
sync screen offers a Refresh that forces a token refresh. Without this the
owner sees "signed in" and refusals at the same time, and retypes the
password, which cannot help.

**Decision 18. Nothing syncs on a timer yet.**

3b pushes on the owner's explicit "Sync now". The drainer's `run()` loop is
written and tested offline, and is deliberately not started: the first real
writes to a metered service should be ones somebody is watching, and there is
no status card yet to show what a background loop did. Milestone 4 adds the
card and milestone 6 starts the loop. The screen says so in as many words,
because a backup that is believed to be automatic and is not is worse than no
backup at all.

**Decision 19. A claim written down as set is not a claim.**

Added 2026-11-10, after 3b. Milestone 2b recorded the outlet claim as set on
`admin@lekka.com`. It was not: a read of the account the next day returned no
custom claims at all, and the device sat on "Signed in, but not linked"
through any number of Refreshes, correctly. `set-claim.mjs` reads the claim
back before it reports success precisely so this cannot happen, which means
the script never ran to completion and the milestone row was written from
intent rather than from output. The rule this earns: a provisioning step is
done when something reads it back, not when somebody remembers doing it.
Every claim in the milestone table below that cannot be checked by a command
should be treated as unverified until it is.


**Decision 20. A pass over an empty queue is not a successful backup.**

Added 2026-11-10, building 4. "Sync now" with nothing waiting makes no
network call at all, so it proves nothing about whether Firestore is
reachable, whether the account is still linked, or whether the rules still
accept this device's bills. Recording it as a success would let a device that
has quietly lost its claim report "last push: a minute ago" for as long as
nobody rang up a sale. So `sync.last_success_at` is written only when at least
one document was accepted. The cost is that a till with an empty queue shows an
ageing timestamp; that is handled by never treating an old push as a problem
while nothing is waiting, which is the second half of the same judgement.

**Decision 21. The status card is read, not opened.**

Also 4. Milestone 3b put the whole of sync behind a button, which means the
owner only discovers that backup stopped on the day they go looking, and the
day they go looking is usually the day the phone is already gone. The line now
sits on the Settings screen itself, carries a shape as well as a colour, and
distinguishes the three states that need different responses: not signed in,
signed in but not linked, and linked but falling behind. `SyncTone.good` is
reserved for cases where there is genuinely nothing to do.


**Decision 22. The queue is not assumed to be the whole history.**

Added 2026-11-10, building 5. Every bill since phase 1 was written with an
outbox row in the same transaction, so ordinarily the queue is complete.
Ordinarily is not always: a restore from a backup taken mid-day, or any future
path that writes a bill without a row, leaves bills nothing will ever send.
That gap is invisible, because a queue that drains to zero looks finished.
`SyncBackfill.missingCount` finds them by invoice number, which is what the
payload carries; the bill's id is not in there. The queued row uses the bill's
own id as its `opId` and its own `createdAt`, so a second backfill inserts
nothing rather than duplicating a document, and backfilled bills drain in the
order they were rung up.

One field cannot be reproduced exactly. `created_at` comes back with
whole-second precision because that is all the column keeps, while a live sale
writes microseconds. Truncating the live path to match would throw away a real
value to make a reconstruction look better than it is, so the difference
stands and the test asserts it explicitly.

**Decision 23. A backfill is budgeted against the Pacific quota day.**

Also 5. The free tier allows 20,000 writes a day and resets at midnight
Pacific, not local midnight. A backfill of six months of bills that spent the
whole allowance in a minute would leave this evening's real billing unable to
sync at all, which is backwards: today's bills matter more than March's. So a
run stops at 15,000 writes for the day, keeps the count in the `setting` table
so a restart cannot reset it, and the day it counts against is computed at
UTC-8. Daylight saving is ignored; the error is one hour twice a year and it
falls the conservative way.


## 4. What it costs

Firestore's free Spark tier gives 50,000 reads, 20,000 writes and 20,000
deletes a day, 1 GiB of storage and 10 GiB of egress a month, resetting at
midnight Pacific time.

At one write per bill (Decision 3), a restaurant doing 200 bills a day uses
**200 writes against a 20,000 budget**. Storage is a few kilobytes per bill,
so a year of billing is tens of megabytes against 1 GiB. This fits inside the
free tier with room of two orders of magnitude, and the Blaze plan is not
needed to start.

Two things to know rather than discover:

- **When a Spark quota is exhausted the product stops responding until the
  reset.** At 200 writes a day that will not happen in normal use. It could
  happen on a first backfill of an existing database, so the backfill has to
  be batched and rate-limited rather than fired off in a loop.
- Google's published overage prices disagree between third-party sources, so
  if you ever move to Blaze, read them off Google's own pricing page rather
  than anything quoted here.

## 5. What changes in the app

```
lib/sync/
  sync_target.dart      abstract class SyncTarget, and the fake
  firestore_target.dart the real one
  outbox_drainer.dart   reads the outbox, pushes, marks sent, backs off
  sync_status.dart      what Settings shows: last pushed, how many waiting
```

Plus a Settings card showing the account, the time of the last successful
push and the number of bills still queued, because a backup nobody can see
the state of is a backup nobody trusts.

Nothing in `core/` changes. Nothing in `data/` changes except a reader for
the outbox. The billing path does not change at all.

## 6. Risks, stated rather than discovered

- **It reverses the brief.** "No server, no internet" was a deliberate choice
  and this undoes part of it. The `INTERNET` permission is already in the
  manifest for LAN printing, so nothing changes there, but the honest
  description of the app changes from "nothing leaves the device" to "bills
  leave the device".
- **The CA should see this eventually.** Not now, since you have parked the
  review, but bills leaving the device touches the record-retention answer in
  `CA_REVIEW.md` §5. It should go on that list rather than be forgotten.
- **The security rules are the real boundary, not the app.** A client can be
  decompiled. Anything the rules permit, an attacker with the APK can do. The
  rules get reviewed as carefully as the tax engine did.
- **The first backfill is the risky operation**, not the steady state. It is
  the only time thousands of writes happen at once.

## 7. Milestones

Each one commits, with `flutter analyze` clean and its tests passing, in the
pattern phase 1 used.

| # | Milestone | Proves |
| --- | --- | --- |
| 1 | ~~`SyncTarget` interface, fake target, outbox drainer, retry and backoff~~ **DONE 2026-11-09.** No Firebase dependency added: `pubspec.yaml` is untouched. | The queue drains, retries and never blocks billing. 18 tests, all offline. |
| 2a | ~~Security rules, written and tested in the emulator~~ **DONE 2026-11-09.** 21 tests, no account and no real project: the emulator runs on `demo-lekka`. | The rules refuse an update, a delete, a write to another outlet, an unauthenticated write, a signed-in client with no outlet claim, and a malformed bill. |
| 2b | ~~Firebase project, `asia-south1`, auth account, custom claim~~ **DONE 2026-11-09.** Project `lekka-3bdff`, region verified by reading the database back, rules deployed, `admin@lekka.com` created. The custom claim was recorded here as set on 2026-11-09 and was not: a read of the account on 2026-11-10 returned no claims at all. Set for real on 2026-11-10 and read back. | The project exists and the claim the rules key on is set. |
| 3a | ~~`firestore_target.dart`, the mapping and the error handling~~ **DONE 2026-11-09.** 15 tests over the pure functions, built from a real repository payload. | A queued bill becomes a document the rules accept, and a Firebase error code is correctly read as retry or refuse. |
| 3b | ~~Sign-in, the claim, and the `set()` call~~ **DONE 2026-11-10.** `firebase_auth` added, outlet id read from the claim, Cloud sync screen with a manual "Sync now". 32 tests against fakes, and then the real thing: signed in on the device, Refresh picked up the claim, "Sync now" pushed, and a read of `outlets/outlet-1/bills` with the admin key returned 2 documents, `A/2627/000001` and `A/2627/000002`, totals 20000 and 40000 paise, business date 2026-11-09. `FirebaseSyncAccountSource.signIn`, `.refresh` and `FirestoreTarget.send` have now all run on a phone. | A bill rung up on the device appears in Firestore. |
| 4 | ~~Settings card: account, last push, queue depth. Sign in and out~~ **DONE 2026-11-10.** The Cloud sync section on Settings now shows a live headline, a detail line and an icon instead of static prose, driven by a pure `syncHealth`. Last push, last attempt and last error moved out of the notifier and into the `setting` table, so they survive a restart. 27 new tests. | The owner can see whether backup is working. |
| 5 | ~~Backfill of existing bills, batched and rate limited~~ **DONE 2026-11-10.** `SyncBackfill` finds bills with no outbox row at all (matched on invoice number), queues them from the stored rows, and drains in paced batches against a daily write budget tied to the Pacific quota day. Cancellable, resumable, with progress on the Cloud sync screen. 28 new tests. | An existing database can be brought up to date without hitting a quota. |
| 6 | Airplane mode run: bill for a day offline, then reconnect. | The queue survives, drains in order, and nothing is lost or doubled. |
| **Layer B** | | |
| 7 | Menu and settings upward, reusing the queue. The drainer's entity filter widens past bills. | A menu edit on one device reaches the cloud. |
| 8 | Pull with a cursor, applied into SQLite inside a transaction. | A menu edit made on device A appears on device B. |
| 9 | Last-write-wins on a server timestamp, with the losing edit logged. | Two offline edits to one item resolve the same way every time, and the owner can see what happened. |
| 10 | Staff records replicate, lockout state does not. | A cashier added on one till can sign in at the other; a lockout at one does not travel. |
| 11 | Two devices, two series, a day of billing on both. | No duplicate invoice numbers, no lost bills, and reports that agree. |

Milestones 1 to 3a needed no Firebase account and are done. Everything from
2b onwards needs the project. Layer B should not start until layer A has run
on a real device for a few days: a replication bug found on top of an
unproven transport is two problems being debugged at once.

## 8. Answered 2026-11-09

| # | Question | Answer |
| --- | --- | --- |
| 1 | Who owns the Firebase project? | **A dedicated Google account for the project**, not a personal login. Add the restaurant as a second owner once it exists: this account holds the only off-device copy of their tax records. |
| 2 | Backup, or replication? | **Replication.** Each device works on its own and reconciles bills, menu and settings when there is internet. Section 1 is rewritten around this; it was the one thing the first draft got wrong. |
| 3 | Which region? | **`asia-south1`, Mumbai.** Permanent once the database is created. |

### Still open, and now on a clock

**`CA_REVIEW.md` §2: is one invoice series per device acceptable?** Parked
while there is one till, and fine there. It becomes load-bearing the day a
second device issues a real bill, because that is the point at which two
series exist in the outlet's records. Worth answering during layer A rather
than during layer B.

### What 2b needs from the console

About five minutes, and only you can do it: it needs your Google sign-in.

1. **Create the project** on the dedicated account.
2. **Create the Firestore database**, in **`asia-south1` (Mumbai)**. The
   region is chosen here, not at project creation, and **cannot be changed
   afterwards**.
3. **Authentication → Sign-in method → Email/Password: enable.** Then
   **Users → Add user** and create one account for the outlet. Leave
   self-signup off if the console offers the choice: a config that ships in
   an APK should not let a stranger mint an account.
4. **Project settings → Your apps → Add app → Android**, with the package
   name `com.deeptaai.restaurant_pos`.

Then, from this machine:

```bash
dart pub global activate flutterfire_cli
firebase login
cd /home/deepta/pa1/pos && flutterfire configure
```

That writes `lib/firebase_options.dart`.

### Two decisions that come with it

**Settled 2026-11-09: explicit options, no google-services plugin.**

`flutterfire configure --platforms=android` wires
`com.google.gms.google-services` without asking. It was removed again.

The first reason given for removing it was wrong and is recorded here so it
is not repeated: that plugin does **not** apply the Kotlin Gradle Plugin. The
warning still names `firebase_core, workmanager_android` with and without it,
which was checked by building both ways.

The real reason is sharper. **The plugin fails the build outright when
`google-services.json` is missing**, verified by moving the file and
watching Gradle stop. That file holds project configuration, so either it
gets committed or a fresh clone cannot build. Passing
`DefaultFirebaseOptions.currentPlatform` to `Firebase.initializeApp` needs
neither the plugin nor the file, and the build was confirmed to succeed with
the JSON absent.

**Decide whether `lib/firebase_options.dart` is committed.** It is currently
gitignored, which was a guess made before the file existed, and that guess
has a cost: a fresh clone of a public repository would not compile, because
`main.dart` imports a file that is not there.

The case for committing it: the values in it are not secrets. They ship
inside every APK, and Firebase's own documentation treats them as public.
The security boundary is `firestore.rules` plus the `outletId` claim, and
neither is weakened by someone holding the config. The case against: it names
the project, so a stranger can at least try.

**Settled: committed.** `lib/firebase_options.dart` is in the repository and
`android/app/google-services.json` is not, since nothing reads it any more.
The service-account key stays out, and is the one that actually matters:
admin access ignores the rules entirely, which is exactly why it could set a
claim the app cannot.

### Setting the claim

The rules key on `outletId`, and a custom claim cannot be set from the app.
`firestore/set-claim.mjs` does it from a trusted environment:

```bash
cd /home/deepta/pa1/pos/firestore
node set-claim.mjs ~/lekka-service-account.json owner@example.com outlet-1
```

Get the key from **Project settings → Service accounts → Generate new private
key**. Delete it when the account is set up. The script reads the claim back
after writing it, because setting a claim and assuming it took is how an
afternoon disappears into permission-denied errors against correct rules.

**A device must sign out and back in before a new claim reaches it.** The
claim travels in the ID token, and the old token keeps the old value until it
refreshes.
