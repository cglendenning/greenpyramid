import test from 'node:test';
import assert from 'node:assert/strict';
import { completeSetup } from './setup_completion.js';

class Ref {
  constructor(store, path) { this.store = store; this.path = path; }
  collection(n) { return new Ref(this.store, `${this.path}/${n}`); }
  doc(n) { return new Ref(this.store, `${this.path}/${n}`); }
  async get() { return { exists: this.path in this.store.data, data: () => this.store.data[this.path] }; }
  async set(d, o) { this.store.data[this.path] = o?.merge ? { ...this.store.data[this.path], ...d } : d; }
}
class Store {
  constructor() { this.data = {}; }
  collection(n) { return new Ref(this, n); }
  async runTransaction(fn) {
    const writes = [];
    const value = await fn({ get: (r) => r.get(), set: (r, d, o) => writes.push([r, d, o]) });
    for (const [r, d, o] of writes) await r.set(d, o);
    return value;
  }
}

const oldSession = '00000000-0000-4000-8000-000000000001';
const newSession = '00000000-0000-4000-8000-000000000002';

function draftState() {
  const names = ['Health', 'Family', 'Craft', 'Learning', 'Friends', 'Service'];
  return {
    firstName: 'Craig',
    vision: "I'm the kind of person that lives with care.",
    categories: names.map((name, i) => ({ name, position: i + 1, description: 'A meaningful part of my life.' })),
    habits: Object.fromEntries(names.map((n) => [n, [`Practice ${n.toLowerCase()}`]])),
    foundational: names.slice(0, 3).map((categoryName, i) => ({ categoryId: i + 1, categoryName, essence: '' })),
  };
}

function seedCompletedAccount(store, { erased }) {
  store.data['users/u'] = { setupCompletionId: oldSession, setupComplete: true };
  store.data['users/u/profile/main'] = {
    setupComplete: !erased,
    entitlement: 'trialing',
    trialGrantPending: false,
    categories: erased ? [] : [{ id: 1, cat: 'Old' }],
  };
  store.data[`users/u/councilSessions/${newSession}`] = {
    type: 'setup', isComplete: false, setupDraft: { state: draftState() },
  };
}

test('D-112: a completed account with its pyramid intact still refuses a second setup', async () => {
  const store = new Store();
  seedCompletedAccount(store, { erased: false });
  await assert.rejects(completeSetup(store, 'u', newSession), /setup_already_complete/);
  assert.equal(store.data['users/u'].setupCompletionId, oldSession);
});

test('D-112/D-177: after an explicit erase, a new setup completes and replaces the pyramid', async () => {
  const store = new Store();
  seedCompletedAccount(store, { erased: true });
  const result = await completeSetup(store, 'u', newSession, new Date('2026-10-29T12:00:00Z'));
  assert.equal(store.data['users/u'].setupCompletionId, newSession);
  assert.equal(store.data['users/u/profile/main'].setupComplete, true);
  assert.equal(store.data['users/u/profile/main'].categories[0].cat, 'Health');
  assert.equal(store.data[`users/u/councilSessions/${newSession}`].isComplete, true);
  assert.equal(result.completionId, newSession);
});

test('D-112: replacing a pyramid never re-arms a trial grant', async () => {
  const store = new Store();
  seedCompletedAccount(store, { erased: true });
  const result = await completeSetup(store, 'u', newSession);
  assert.equal(result.trialGrantPending, false);
  assert.equal(store.data['users/u/profile/main'].trialGrantPending, false);
  assert.equal(store.data['users/u/profile/main'].entitlement, 'trialing');
});

test('D-112: replaying the original completion still returns its acknowledgement', async () => {
  const store = new Store();
  seedCompletedAccount(store, { erased: false });
  const result = await completeSetup(store, 'u', oldSession);
  assert.equal(result.completionId, oldSession);
});
