// The part of IndexedDB Synara's image store uses (lib/indexedDb.ts, lib/composerImageBlobStore.ts),
// which happy-dom has none of: one object store per database, read and written in transactions.
// What it holds can be taken out as JSON and put into the next page's (test/remount.mjs), as
// WebKit's data store keeps it for the app's pages.

// Node's own, taken before a page's window brings happy-dom's: its EventTarget takes no other.
const NodeEvent = globalThis.Event;

class Request extends EventTarget {
  result;
  error = null;
  settle(result) {
    this.result = result;
    this.dispatchEvent(new NodeEvent("success"));
  }
}

/**
 * A record as WebKit hands it out: its blob names bytes that stay in the database, so a File made
 * of it holds none of its own, and reading it once the record is deleted fails.
 */
function handleOf(records, key) {
  const record = records.get(key);
  if (!record?.blob) return record;
  const blob = new window.Blob([], { type: record.blob.type });
  blob.arrayBuffer = async () => {
    if (records.get(key) !== record) throw new Error("The object can not be found here.");
    return record.blob.arrayBuffer();
  };
  return { ...record, blob };
}

class Transaction extends EventTarget {
  error = null;
  pending = 0;
  constructor(stores, failing) {
    super();
    this.stores = stores;
    this.failing = failing;
    this.finishSoon();
  }
  finishSoon() {
    setTimeout(() => {
      if (this.pending > 0 || this.done) return;
      this.done = true;
      this.error = this.failing ? new Error("The quota has been exceeded.") : null;
      this.dispatchEvent(new NodeEvent(this.failing ? "abort" : "complete"));
    }, 0);
  }
  run(work) {
    const request = new Request();
    this.pending += 1;
    setTimeout(() => {
      request.settle(work());
      this.pending -= 1;
      this.finishSoon();
    }, 0);
    return request;
  }
  objectStore(name) {
    const records = this.stores.get(name);
    return {
      put: (record) => this.run(() => (this.failing ? undefined : void records.set(record.key, record))),
      get: (key) => this.run(() => handleOf(records, key)),
      getAllKeys: () => this.run(() => [...records.keys()]),
      delete: (key) => this.run(() => void records.delete(key)),
    };
  }
}

const databases = new Map();
/** Writes fail from now on (true), as over quota, or work again (false). */
export const failWrites = { on: false };

export function installIndexedDb(saved = {}) {
  databases.clear();
  for (const [database, stores] of Object.entries(saved)) {
    const restored = new Map();
    for (const [store, records] of Object.entries(stores)) {
      restored.set(store, new Map(records.map(({ base64, ...record }) => [record.key, { ...record, blob: new window.Blob([Buffer.from(base64, "base64")], { type: record.mimeType }) }])));
    }
    databases.set(database, restored);
  }
  globalThis.indexedDB = {
    open(name) {
      const request = new Request();
      setTimeout(() => {
        const isNew = !databases.has(name);
        if (isNew) databases.set(name, new Map());
        const stores = databases.get(name);
        request.result = {
          objectStoreNames: { contains: (store) => stores.has(store) },
          createObjectStore: (store) => stores.set(store, new Map()),
          transaction: (_store, mode) => new Transaction(stores, mode === "readwrite" && failWrites.on),
          close: () => undefined,
        };
        if (isNew) request.dispatchEvent(new NodeEvent("upgradeneeded"));
        request.settle(request.result);
      }, 0);
      return request;
    },
  };
}

/** What is held, as JSON `installIndexedDb` takes. */
export async function savedIndexedDb() {
  const saved = {};
  for (const [database, stores] of databases) {
    saved[database] = {};
    for (const [store, records] of stores) {
      saved[database][store] = await Promise.all(
        [...records.values()].map(async ({ blob, ...record }) => ({ ...record, base64: Buffer.from(await blob.arrayBuffer()).toString("base64") })),
      );
    }
  }
  return saved;
}
