# Sync design: getting the bills off the device

Written 2026-11-09. Nothing here is built. This is the document to argue with
before any of it is.

Phase 1 was built on "no server, no internet, nothing leaves the device", and
`PLAN.md` §8 put sync out of scope on purpose. This reverses that, so it is
worth saying plainly what problem it solves and what it costs.

---

## 1. What this is for, and what it is not

The real risk is already written down. `CA_REVIEW.md` §5 names it: if this
phone is lost, dropped or stolen, every bill the restaurant has issued is
gone, and the GST record goes with it. The nightly backup helps only if
somebody has been copying the file off the device, which nobody does.

That risk is solved by **getting each bill into the cloud shortly after it is
rung up**. It is not solved by two tills agreeing with each other.

So the first decision, and the one everything else follows from:

> **Decision 1. One-way push of bills to Firestore comes first. A second till
> comes later, if at all.**

One-way push is backup, and it is also the foundation that multi-device sync
would be built on, so it is not throwaway work. It cannot corrupt local data,
because nothing flows down. It needs no conflict resolution, because bills
are immutable once written. And it delivers the whole of the risk reduction
on its own.

Building two-way sync first would mean conflict rules, a merge strategy and a
much larger surface, in exchange for a feature nobody has asked for yet:
there is one till.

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
| 2b | Firebase project, `asia-south1`, auth account, and the custom claim the rules read. **Blocked on section 8.** | A real device can sign in and write. |
| 3a | ~~`firestore_target.dart`, the mapping and the error handling~~ **DONE 2026-11-09.** 15 tests over the pure functions, built from a real repository payload. | A queued bill becomes a document the rules accept, and a Firebase error code is correctly read as retry or refuse. |
| 3b | The `set()` call itself, on a device against a real project. **Blocked on 2b.** Cannot run under `flutter test`: `cloud_firestore` needs a platform channel. | A bill rung up on the device appears in Firestore. |
| 4 | Settings card: account, last push, queue depth. Sign in and out. | The owner can see whether backup is working. |
| 5 | Backfill of existing bills, batched and rate limited. | An existing database can be brought up to date without hitting a quota. |
| 6 | Airplane mode run: bill for a day offline, then reconnect. | The queue survives, drains in order, and nothing is lost or doubled. |

Milestone 1 needs no Firebase account, so it can start immediately and is
where most of the logic lives.

## 8. What I need from you before milestone 2

1. **Who owns the Firebase project?** It should be an account the restaurant
   or you controls permanently, not one tied to a personal login that might
   be lost.
2. **Confirm Decision 1**: backup first, second till later or never. If you
   actually want two tills soon, say so now, because it changes the data
   model and brings `CA_REVIEW.md` §2 back onto the critical path.
3. **Confirm the region**, since it cannot be changed afterwards.
