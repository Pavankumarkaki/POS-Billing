// Sets the `outletId` custom claim on an account, which is the thing
// `firestore.rules` keys every permission on.
//
// This exists because a custom claim cannot be set from the app. Only a
// trusted environment can, so this runs on your machine with a
// service-account key and is never shipped. A Cloud Function would be the
// other option; a script is simpler and there is nothing to deploy.
//
//   node set-claim.mjs <service-account.json> <email> <outletId>
//
// The service-account key is a genuine secret, unlike the Firebase config
// that ships in the APK. It is gitignored. Do not put it in the repository,
// do not email it, and delete it when the account is set up: it can read and
// write everything, rules included, because rules do not apply to admin
// access.

import { readFileSync } from 'node:fs';
import { initializeApp, cert } from 'firebase-admin/app';
import { getAuth } from 'firebase-admin/auth';

const [keyPath, email, outletId] = process.argv.slice(2);

if (!keyPath || !email || !outletId) {
  console.error(
    'usage: node set-claim.mjs <service-account.json> <email> <outletId>',
  );
  process.exit(2);
}

const credential = cert(JSON.parse(readFileSync(keyPath, 'utf8')));
initializeApp({ credential });

const auth = getAuth();

const user = await auth.getUserByEmail(email).catch((e) => {
  console.error(`no account for ${email}: ${e.message}`);
  process.exit(1);
});

// Merged with whatever is there rather than replacing it, so setting a
// second claim later does not silently drop this one.
await auth.setCustomUserClaims(user.uid, {
  ...(user.customClaims ?? {}),
  outletId,
});

// Read it back. Setting a claim and assuming it took is how you spend an
// afternoon debugging permission-denied against rules that are correct.
const after = await auth.getUser(user.uid);
if (after.customClaims?.outletId !== outletId) {
  console.error('the claim did not stick; nothing else will work until it does');
  process.exit(1);
}

console.log(`${email} -> outletId=${outletId}`);
console.log(
  'The device must sign out and back in before the new claim reaches it: a ' +
    'claim is carried in the ID token, and the old token keeps the old one ' +
    'until it is refreshed.',
);
