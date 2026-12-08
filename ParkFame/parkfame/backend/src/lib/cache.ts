/**
 * Remembers results in memory so that many phones (and the admin panel) asking for the same list do not each
 * cost the database a full read. Firestore's free plan allows only 50,000 reads a day.
 *
 * If the database cannot be read (for example the daily free quota is used up), the last result that was
 * remembered is served instead of an error, so phones keep showing their lists until the database is back.
 */
const store = new Map<string, { at: number; p: Promise<unknown> }>();

export async function cached<T>(key: string, ttlMs: number, load: () => Promise<T>): Promise<T> {
  const hit = store.get(key);
  if (hit && Date.now() - hit.at < ttlMs) return hit.p as Promise<T>;
  if (store.size > 500) store.clear();
  const p = load();
  store.set(key, { at: Date.now(), p }); // concurrent requests share this one load
  try {
    return await p;
  } catch (e) {
    if (hit) {
      // keep serving the old result, and only try the database again in 30 seconds
      store.set(key, { at: Date.now() - ttlMs + 30_000, p: hit.p });
      try { return await (hit.p as Promise<T>); } catch { /* fall through */ }
    } else if (store.get(key)?.p === p) {
      store.delete(key); // never remember a failure
    }
    throw e;
  }
}

/** Call after anything is written, so the next request reads fresh data. */
export function clearCache(): void {
  store.clear();
}
