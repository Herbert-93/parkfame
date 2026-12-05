import { Timestamp } from 'firebase-admin/firestore';
import { db } from '../firebase';

/**
 * A "day" is an 18-hour window that STARTS when a vehicle is logged in (it does not follow midnight).
 * The first vehicle logged in after a day has ended starts the next day. Bikes and cars follow the same rule.
 * Every vehicle belongs to the day it was logged in, and all the cash received for it (at check-in or later)
 * counts in that day's total.
 *
 * lots/{lotId}.dayStart = when the latest day of that lot started. sessions/{id}.dayStart = the day a vehicle belongs to.
 */
export const DAY_HOURS = 18;
export const DAY_MS = DAY_HOURS * 3600_000;
const DAY_MS_ALL = 86400_000; // 24 hours (used for 'the last 8 days')

/** Which day does a vehicle logged in at `entryMs` belong to? Starts a new day when the last one has ended. */
export async function resolveDayStart(lotId: string, entryMs: number): Promise<Timestamp> {
  const lotRef = db.collection('lots').doc(lotId);
  const found = await db.runTransaction(async (tx) => {
    const lot = (await tx.get(lotRef)).data() ?? {};
    const cur: number | null = lot.dayStart ? (lot.dayStart as Timestamp).toMillis() : null;
    if (cur === null || entryMs >= cur + DAY_MS) {
      tx.update(lotRef, { dayStart: Timestamp.fromMillis(entryMs) }); // this vehicle starts a new day
      return entryMs;
    }
    return entryMs >= cur ? cur : null; // null = earlier than the latest day (late offline sync / back-dated)
  });
  if (found !== null) return Timestamp.fromMillis(found);

  // Earlier than the latest day: join the day of the closest earlier check-in if that day still covers this time.
  const snap = await db.collection('sessions')
    .where('entryAt', '>=', Timestamp.fromMillis(entryMs - DAY_MS))
    .where('entryAt', '<=', Timestamp.fromMillis(entryMs))
    .select('lotId', 'entryAt', 'dayStart').get();
  let best: { e: number; d: number } | null = null;
  for (const doc of snap.docs) {
    const x = doc.data();
    if (x.lotId !== lotId || !x.dayStart) continue;
    const e = (x.entryAt as Timestamp).toMillis();
    const d = (x.dayStart as Timestamp).toMillis();
    if (d <= entryMs && entryMs < d + DAY_MS && (!best || e > best.e)) best = { e, d };
  }
  return Timestamp.fromMillis(best ? best.d : entryMs);
}

/**
 * Runs once (on server start): gives the vehicles that are already logged in, and the records of the last 8 days,
 * their 18-hour day, worked out from each vehicle's own check-in time. Nothing is deleted or re-billed; only the
 * `dayStart` label is added. It reads only the last 8 days and never retries more than once every 12 hours,
 * so it cannot use up the database quota.
 */
export async function migrateDays(): Promise<void> {
  const flag = db.collection('meta').doc('dayWindows');
  const fd = (await flag.get()).data();
  if (fd?.doneAt) return;
  if (fd?.triedAt && Date.now() - (fd.triedAt as Timestamp).toMillis() < 12 * 3600_000) return;
  await flag.set({ triedAt: Timestamp.now() }, { merge: true });

  const since = Timestamp.fromMillis(Date.now() - 8 * DAY_MS_ALL);
  const [snap, lotsSnap, paysSnap] = await Promise.all([
    db.collection('sessions').where('entryAt', '>=', since).select('lotId', 'entryAt', 'dayStart').get(),
    db.collection('lots').get(),
    db.collection('payments').where('at', '>=', since).get(),
  ]);

  const dayOf = new Map<string, number>(); // sessionId -> day start
  const lastDay = new Map<string, number>(); // lotId -> start of its latest day
  const todo: { ref: FirebaseFirestore.DocumentReference; start: number }[] = [];
  for (const lot of lotsSnap.docs) {
    const rows = snap.docs
      .filter((d) => d.data().lotId === lot.id)
      .map((d) => ({ id: d.id, ref: d.ref, e: (d.data().entryAt as Timestamp).toMillis(), ds: d.data().dayStart ? (d.data().dayStart as Timestamp).toMillis() : null }))
      .sort((a, b) => a.e - b.e);
    let start = -Infinity; // start of the day being filled (-Infinity = none yet)
    for (const r of rows) {
      if (r.ds !== null) { start = r.ds; dayOf.set(r.id, r.ds); continue; } // already has a day (checked in after the update)
      if (r.e >= start + DAY_MS) start = r.e;
      dayOf.set(r.id, start);
      todo.push({ ref: r.ref, start });
    }
    if (start !== -Infinity) lastDay.set(lot.id, start);
  }

  for (let i = 0; i < todo.length; i += 400) {
    const batch = db.batch();
    for (const t of todo.slice(i, i + 400)) batch.update(t.ref, { dayStart: Timestamp.fromMillis(t.start) });
    await batch.commit();
  }
  for (const lot of lotsSnap.docs) {
    if (!lot.data().dayStart && lastDay.has(lot.id)) await lot.ref.update({ dayStart: Timestamp.fromMillis(lastDay.get(lot.id)!) });
  }
  // payment records follow their vehicle's day
  const fix = paysSnap.docs.filter((p) => !p.data().dayStart && dayOf.has(p.data().sessionId));
  for (let i = 0; i < fix.length; i += 400) {
    const batch = db.batch();
    for (const p of fix.slice(i, i + 400)) batch.update(p.ref, { dayStart: Timestamp.fromMillis(dayOf.get(p.data().sessionId)!) });
    await batch.commit();
  }
  await flag.set({ doneAt: Timestamp.now() }, { merge: true });
}
