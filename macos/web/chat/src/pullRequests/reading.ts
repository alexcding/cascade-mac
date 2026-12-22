// Whether a read of the list is a look. The backend syncs what has gone stale behind a look, and
// only behind one: the read made because it just reported a sync is that sync's echo, and one
// that could start another would keep the app syncing with nobody there (AGENTS.md).
let echoes = 0;

/** Reads made while `read` runs answer the backend's own report. */
export async function asEcho(read: () => Promise<unknown>): Promise<void> {
  echoes += 1;
  try {
    await read();
  } finally {
    echoes -= 1;
  }
}

export function isLook(): boolean {
  return echoes === 0;
}
