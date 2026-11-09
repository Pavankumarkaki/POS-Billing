// Security rules tests.
//
// These are written to attack the rules, not to confirm them. The useful
// cases here are the refusals: SYNC.md decision 4 says the rules are the
// security boundary rather than the app, because a client can be decompiled
// and anything permitted here is something an attacker with the APK can do.
//
// No Firebase account and no real project. The emulator runs against
// `demo-lekka`, and a `demo-` prefix never contacts Google.

import { after, before, beforeEach, describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  initializeTestEnvironment,
  assertFails,
  assertSucceeds,
} from '@firebase/rules-unit-testing';
import { readFileSync } from 'node:fs';
import {
  doc,
  getDoc,
  setDoc,
  deleteDoc,
  updateDoc,
} from 'firebase/firestore';

let testEnv;

const OUTLET = 'outlet-annapurna';
const OTHER = 'outlet-someone-else';

/** A device signed in as belonging to `outletId`. */
function deviceOf(outletId) {
  return testEnv.authenticatedContext(`device-${outletId}`, {
    outletId,
  }).firestore();
}

/**
 * A bill shaped the way the app actually pushes one.
 *
 * Read off `lib/sync/firestore_target.dart`, which was in turn read off
 * `bill_repository.dart`. The payload carries no bill id, no financial year
 * and no device id, which an earlier draft of these rules wrongly demanded.
 */
function aBill(opId, overrides = {}) {
  return {
    opId,
    invoiceNo: 'A/2627/000001',
    businessDate: '2026-06-18',
    status: 'paid',
    docType: 'tax_invoice',
    orderType: 'dine',
    totalPaise: 48000,
    createdAt: '2026-06-18T12:00:00.000Z',
    bill: { invoice_no: 'A/2627/000001', total: 48000, lines: [] },
    ...overrides,
  };
}

before(async () => {
  testEnv = await initializeTestEnvironment({
    projectId: 'demo-lekka',
    firestore: {
      rules: readFileSync('../firestore.rules', 'utf8'),
      host: '127.0.0.1',
      port: 8080,
    },
  });
});

after(async () => {
  await testEnv?.cleanup();
});

beforeEach(async () => {
  await testEnv.clearFirestore();
});

describe('a bill', () => {
  it('can be created by its own outlet', async () => {
    const db = deviceOf(OUTLET);
    await assertSucceeds(
      setDoc(doc(db, `outlets/${OUTLET}/bills/op-1`), aBill('op-1')),
    );
  });

  it('cannot be updated, ever', async () => {
    // The whole reason these rules exist. A bill is a tax document.
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(
        doc(ctx.firestore(), `outlets/${OUTLET}/bills/op-1`),
        aBill('op-1'),
      );
    });

    const db = deviceOf(OUTLET);
    await assertFails(
      updateDoc(doc(db, `outlets/${OUTLET}/bills/op-1`), { totalPaise: 1 }),
    );
  });

  it('cannot be deleted, ever', async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(
        doc(ctx.firestore(), `outlets/${OUTLET}/bills/op-1`),
        aBill('op-1'),
      );
    });

    const db = deviceOf(OUTLET);
    await assertFails(deleteDoc(doc(db, `outlets/${OUTLET}/bills/op-1`)));
  });

  it('cannot be overwritten by a second create on the same id', async () => {
    // The retry path depends on this: a push that times out after the server
    // committed it is retried, and must not rewrite the bill with different
    // numbers.
    const db = deviceOf(OUTLET);
    await assertSucceeds(
      setDoc(doc(db, `outlets/${OUTLET}/bills/op-1`), aBill('op-1')),
    );
    await assertFails(
      setDoc(
        doc(db, `outlets/${OUTLET}/bills/op-1`),
        aBill('op-1', { totalPaise: 999 }),
      ),
    );
  });
});

describe('one outlet cannot reach another', () => {
  it('cannot write to another outlet', async () => {
    const db = deviceOf(OUTLET);
    await assertFails(
      setDoc(doc(db, `outlets/${OTHER}/bills/op-1`), aBill('op-1')),
    );
  });

  it('cannot read another outlet', async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(
        doc(ctx.firestore(), `outlets/${OTHER}/bills/op-1`),
        aBill('op-1'),
      );
    });

    const db = deviceOf(OUTLET);
    await assertFails(getDoc(doc(db, `outlets/${OTHER}/bills/op-1`)));
  });

  it('can read its own', async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(
        doc(ctx.firestore(), `outlets/${OUTLET}/bills/op-1`),
        aBill('op-1'),
      );
    });

    const db = deviceOf(OUTLET);
    await assertSucceeds(getDoc(doc(db, `outlets/${OUTLET}/bills/op-1`)));
  });
});

describe('an unauthenticated client', () => {
  it('cannot write', async () => {
    const db = testEnv.unauthenticatedContext().firestore();
    await assertFails(
      setDoc(doc(db, `outlets/${OUTLET}/bills/op-1`), aBill('op-1')),
    );
  });

  it('cannot read', async () => {
    const db = testEnv.unauthenticatedContext().firestore();
    await assertFails(getDoc(doc(db, `outlets/${OUTLET}/bills/op-1`)));
  });
});

describe('a signed-in client with no outlet claim', () => {
  it('cannot write anywhere', async () => {
    // A plain Firebase account, minted without the claim the app sets. If
    // this passed, anyone who could sign up could write into any outlet.
    const db = testEnv.authenticatedContext('nobody').firestore();
    await assertFails(
      setDoc(doc(db, `outlets/${OUTLET}/bills/op-1`), aBill('op-1')),
    );
  });
});

describe('a malformed bill is refused at the boundary', () => {
  it('needs the fields the app reads back', async () => {
    const db = deviceOf(OUTLET);
    await assertFails(
      setDoc(doc(db, `outlets/${OUTLET}/bills/op-1`), {
        opId: 'op-1',
        invoiceNo: 'A/2627/000001',
        // fy, deviceId, totalPaise, businessDate and createdAt missing
      }),
    );
  });

  it('refuses a total that is not a number', async () => {
    const db = deviceOf(OUTLET);
    await assertFails(
      setDoc(
        doc(db, `outlets/${OUTLET}/bills/op-1`),
        aBill('op-1', { totalPaise: '48000' }),
      ),
    );
  });

  it('refuses a negative total', async () => {
    const db = deviceOf(OUTLET);
    await assertFails(
      setDoc(
        doc(db, `outlets/${OUTLET}/bills/op-1`),
        aBill('op-1', { totalPaise: -1 }),
      ),
    );
  });

  it('refuses a document whose id is not its opId', async () => {
    // Otherwise the idempotency key stops being a key and a retry can
    // create a second copy of the same bill under a different id.
    const db = deviceOf(OUTLET);
    await assertFails(
      setDoc(doc(db, `outlets/${OUTLET}/bills/op-1`), aBill('op-2')),
    );
  });
});

describe('a cancellation', () => {
  it('is a new document, not an edit of the bill', async () => {
    const db = deviceOf(OUTLET);
    await assertSucceeds(
      setDoc(doc(db, `outlets/${OUTLET}/cancellations/cancel-1`), {
        opId: 'cancel-1',
        invoiceNo: 'A/2627/000001',
        reason: 'wrong table',
        createdAt: '2026-06-18T12:30:00.000Z',
      }),
    );
  });

  it('cannot itself be edited or removed', async () => {
    const db = deviceOf(OUTLET);
    await setDoc(doc(db, `outlets/${OUTLET}/cancellations/cancel-1`), {
      opId: 'cancel-1',
      invoiceNo: 'A/2627/000001',
      reason: 'wrong table',
      createdAt: '2026-06-18T12:30:00.000Z',
    });

    await assertFails(
      updateDoc(doc(db, `outlets/${OUTLET}/cancellations/cancel-1`), {
        reason: 'something else',
      }),
    );
    await assertFails(
      deleteDoc(doc(db, `outlets/${OUTLET}/cancellations/cancel-1`)),
    );
  });

  it('must name the bill it cancels, by invoice number', async () => {
    const db = deviceOf(OUTLET);
    await assertFails(
      setDoc(doc(db, `outlets/${OUTLET}/cancellations/cancel-1`), {
        opId: 'cancel-1',
        reason: 'wrong table',
        createdAt: '2026-06-18T12:30:00.000Z',
      }),
    );
  });
});

describe('anything not explicitly allowed', () => {
  it('is denied, so a new collection fails loudly', async () => {
    const db = deviceOf(OUTLET);
    await assertFails(
      setDoc(doc(db, `outlets/${OUTLET}/menu/item-1`), { name: 'Biryani' }),
    );
    await assertFails(setDoc(doc(db, 'anything/else'), { x: 1 }));
  });
});

describe('the outlet document', () => {
  it('is not writable from a client', async () => {
    const db = deviceOf(OUTLET);
    await assertFails(setDoc(doc(db, `outlets/${OUTLET}`), { name: 'Mess' }));
  });

  it('is readable by its own device', async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), `outlets/${OUTLET}`), {
        name: 'Annapurna Mess',
      });
    });

    const db = deviceOf(OUTLET);
    await assertSucceeds(getDoc(doc(db, `outlets/${OUTLET}`)));
  });
});

// A sanity check that the suite itself is wired up: if this fails, the
// emulator is not actually enforcing the rules file and every assertFails
// above is passing for the wrong reason.
describe('the harness', () => {
  it('is really running the rules', async () => {
    const db = deviceOf(OUTLET);
    await assertSucceeds(
      setDoc(doc(db, `outlets/${OUTLET}/bills/op-ok`), aBill('op-ok')),
    );
    // withSecurityRulesDisabled resolves to undefined rather than passing the
    // callback's value through, so the flag is set inside it.
    let bypassed = false;
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(
        doc(ctx.firestore(), `outlets/${OTHER}/bills/op-bypass`),
        aBill('op-bypass'),
      );
      bypassed = true;
    });
    assert.equal(bypassed, true);

    // And the same write, through the rules, is refused. If this ever
    // passes, every assertFails above is passing for the wrong reason.
    await assertFails(
      setDoc(doc(db, `outlets/${OTHER}/bills/op-nope`), aBill('op-nope')),
    );
  });
});
