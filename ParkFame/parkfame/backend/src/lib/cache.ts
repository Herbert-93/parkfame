/**
 * Remembers results in memory so that many phones (and the admin panel) asking for the same list do not each
 * cost the database a full read. Firestore's free plan allows only 50,000 reads a day, and every refresh of a
 * list used to read every record again.
 */
const store = new Map<string, { at: number; p: Promise<unknown> }>();

export function cached<T>(key: string, ttlMs: number, load: () => Promise<T>): Promise<T> {
  const hit = store.get(key);
  if (hit && Date.now() - hit.at < ttlMs) return hit.p as Promise<T>;
  if (store.size > 500) store.clear();
  const p = load();
  store.set(key, { at: Date.now(), p });
  p.catch(() => { if (store.get(key)?.p === p) store.delete(key); }); // never remember a failure
  return p;
}

/** Call after anything is written, so the next request reads fresh data. */
export function clearCache(): void {
  store.clear();
}
