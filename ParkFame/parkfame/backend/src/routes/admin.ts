import { Router } from 'express';
import { FieldValue, Timestamp } from 'firebase-admin/firestore';
import { z } from 'zod';
import { auth, db } from '../firebase';
import { applyFixedRates, defaultRates } from '../billing';
import { cached } from '../lib/cache';
import { canAccessLot, isSuperAdmin, lotScope, requireAdmin, requireSuperAdmin } from '../middleware';
import { asyncH, HttpError, logAdmin, serialize } from '../lib/util';

const r = Router();

const sizeRate = z.object({ label: z.string().min(1).max(40), ratePerBlock: z.number().min(0) });
const ratesSchema = z.object({
  currency: z.literal('UGX').default('UGX'),
  blockHours: z.number().int().min(1).max(168),
  graceMinutes: z.number().int().min(0).max(240),
  overstayHours: z.number().min(0).max(72).default(6),
  bikeLongStayDays: z.number().int().min(0).max(365).default(7),
  bikeLongStayBlockHours: z.number().int().min(1).max(168).default(24),
  sizes: z.object({ motorcycle: sizeRate, small: sizeRate }),
});
const lotSchema = z.object({
  name: z.string().min(2).max(80),
  address: z.string().max(160).default(''),
  capacity: z.number().int().min(1).max(100000),
  active: z.boolean().default(true),
  rates: ratesSchema,
});

/** Lots always go out with the fixed tariff applied, even if older rates are still stored. */
const lotDto = (id: string, data: FirebaseFirestore.DocumentData) =>
  serialize({ id, ...data, rates: data.rates ? applyFixedRates(data.rates) : data.rates });

// ---- lots -----------------------------------------------------------------
r.get('/lots', asyncH(async (req, res) => {
  const u = req.user!;
  if (u.role === 'attendant') {
    if (!u.lotId) return res.json([]);
    const s = await db.collection('lots').doc(u.lotId).get();
    return res.json(s.exists ? [lotDto(s.id, s.data()!)] : []);
  }
  const snap = await db.collection('lots').get();
  const scope = lotScope(u);
  res.json(snap.docs.filter((d) => !scope || scope.includes(d.id)).map((d) => lotDto(d.id, d.data())));
}));

r.post('/lots', requireSuperAdmin, asyncH(async (req, res) => {
  const parsed = lotSchema.parse({ rates: defaultRates(), ...req.body });
  const body = { ...parsed, rates: applyFixedRates(parsed.rates) };
  const ref = await db.collection('lots').add({ ...body, createdAt: Timestamp.now() });
  res.status(201).json({ id: ref.id, ...body });
}));

r.put('/lots/:id', requireAdmin, asyncH(async (req, res) => {
  if (!canAccessLot(req.user!, req.params.id)) throw new HttpError(403, 'You do not manage that parking lot');
  const parsed = lotSchema.parse(req.body);
  const body = { ...parsed, rates: applyFixedRates(parsed.rates) };
  const ref = db.collection('lots').doc(req.params.id);
  if (!(await ref.get()).exists) throw new HttpError(404, 'Lot not found');
  await ref.update({ ...body, updatedAt: Timestamp.now() });
  res.json({ id: ref.id, ...body });
}));

r.delete('/lots/:id', requireSuperAdmin, asyncH(async (req, res) => {
  const id = req.params.id;
  const ref = db.collection('lots').doc(id);
  const lot = await ref.get();
  if (!lot.exists) throw new HttpError(404, 'Lot not found');
  const parked = await db.collection('sessions').where('lotId', '==', id).where('status', '==', 'parked').get();
  if (!parked.empty) throw new HttpError(409, `${parked.size} vehicle(s) are still parked in this lot. Check them out first.`);
  const staff = await db.collection('users').where('lotId', '==', id).get();
  if (staff.docs.some((d) => d.data().role === 'attendant')) throw new HttpError(409, 'This lot still has attendants. Move or delete them first.');
  // take the lot away from any lot admin who managed it
  const admins = await db.collection('users').where('role', '==', 'admin').get();
  await Promise.all(admins.docs.filter((d) => Array.isArray(d.data().lotIds) && d.data().lotIds.includes(id))
    .map((d) => d.ref.update({ lotIds: FieldValue.arrayRemove(id) })));
  await ref.delete();
  await logAdmin(req.user!, `deleted parking lot ${lot.data()!.name} (past records are kept)`);
  res.json({ ok: true });
}));

// ---- users (admins & attendants) ------------------------------------------
// Main admin (no lotIds): sees and manages everyone. Lot admin (lotIds set): only attendants of their own lots.
r.get('/users', requireAdmin, asyncH(async (req, res) => {
  const scope = lotScope(req.user!);
  const snap = await db.collection('users').get();
  const rows = snap.docs
    .filter((d) => !scope || (d.data().role === 'attendant' && scope.includes(d.data().lotId)))
    .map((d) => serialize({ uid: d.id, ...d.data() }));
  res.json(rows);
}));

r.post('/users', requireAdmin, asyncH(async (req, res) => {
  const b = z.object({
    name: z.string().min(2), email: z.string().email(), password: z.string().min(8),
    lotId: z.string().nullable().optional(), role: z.enum(['attendant', 'admin']).default('attendant'),
    // admins only: omit/null = main admin (all lots); array = lot admin limited to these lots
    lotIds: z.array(z.string()).min(1).nullable().optional(),
  }).parse(req.body);
  const me = req.user!;

  if (b.role === 'admin' && !isSuperAdmin(me)) throw new HttpError(403, 'Only a main administrator can create admins');
  if (b.role === 'attendant') {
    if (!b.lotId) throw new HttpError(400, 'Choose a parking lot for the attendant');
    if (!canAccessLot(me, b.lotId)) throw new HttpError(403, 'You do not manage that parking lot');
    const lot = await db.collection('lots').doc(b.lotId).get();
    if (!lot.exists) throw new HttpError(400, 'Parking lot not found');
  }
  if (b.role === 'admin' && b.lotIds) {
    const lots = await Promise.all(b.lotIds.map((id) => db.collection('lots').doc(id).get()));
    if (lots.some((l) => !l.exists)) throw new HttpError(400, 'One of the selected parking lots was not found');
  }

  const fb = await auth.createUser({ email: b.email, password: b.password, displayName: b.name });
  const doc: Record<string, unknown> = { name: b.name, email: b.email, role: b.role, lotId: b.lotId ?? null, active: true, createdAt: Timestamp.now() };
  if (b.role === 'admin') doc.lotIds = b.lotIds ?? null;
  await db.collection('users').doc(fb.uid).set(doc);
  res.status(201).json(serialize({ uid: fb.uid, ...doc }));
}));

r.patch('/users/:uid', requireAdmin, asyncH(async (req, res) => {
  const b = z.object({
    active: z.boolean().optional(), lotId: z.string().nullable().optional(), name: z.string().min(2).optional(),
    lotIds: z.array(z.string()).min(1).nullable().optional(),
    password: z.string().min(8).optional(), // reset password
  }).parse(req.body);
  const me = req.user!;
  const ref = db.collection('users').doc(req.params.uid);
  const target = await ref.get();
  if (!target.exists) throw new HttpError(404, 'User not found');
  const t = target.data()!;

  if (t.role === 'admin') {
    if (!isSuperAdmin(me)) throw new HttpError(403, 'Only a main administrator can change admins');
    if (req.params.uid === me.uid && (b.active === false || b.lotIds !== undefined)) throw new HttpError(400, 'You cannot change your own access');
  } else {
    if (!canAccessLot(me, t.lotId)) throw new HttpError(403, 'You do not manage that parking lot');
    if (b.lotId !== undefined && !canAccessLot(me, b.lotId)) throw new HttpError(403, 'You do not manage that parking lot');
    if (b.lotIds !== undefined) throw new HttpError(400, 'lotIds applies to admins only');
  }
  const wanted = [...(b.lotId ? [b.lotId] : []), ...(b.lotIds ?? [])];
  if (wanted.length) {
    const found = await Promise.all(wanted.map((id) => db.collection('lots').doc(id).get()));
    if (found.some((l) => !l.exists)) throw new HttpError(400, 'Parking lot not found');
  }

  const { password, ...fields } = b;
  const authUpdate: { disabled?: boolean; password?: string; displayName?: string } = {};
  if (b.active !== undefined) authUpdate.disabled = !b.active;
  if (password) authUpdate.password = password;
  if (b.name) authUpdate.displayName = b.name;
  if (Object.keys(authUpdate).length) await auth.updateUser(req.params.uid, authUpdate);
  if (Object.keys(fields).length) await ref.update(fields);
  res.json({ ok: true });
}));

// Main admin only: remove an account completely
r.delete('/users/:uid', requireSuperAdmin, asyncH(async (req, res) => {
  if (req.params.uid === req.user!.uid) throw new HttpError(400, 'You cannot delete your own account');
  const ref = db.collection('users').doc(req.params.uid);
  const snap = await ref.get();
  if (!snap.exists) throw new HttpError(404, 'User not found');
  try { await auth.deleteUser(req.params.uid); }
  catch (e) { if ((e as { code?: string }).code !== 'auth/user-not-found') throw e; }
  await ref.delete();
  await logAdmin(req.user!, `deleted the ${snap.data()!.role} account of ${snap.data()!.name}`);
  res.json({ ok: true });
}));

// ---- stats ----------------------------------------------------------------
r.get('/stats', requireAdmin, asyncH(async (req, res) => {
  const off = Number(process.env.TZ_OFFSET_HOURS ?? 3) * 3600_000;
  const DAY = 86400_000;
  const dayStart = Math.floor((Date.now() + off) / DAY) * DAY - off;
  const weekStart = dayStart - 6 * DAY;
  const lotId = req.query.lotId as string | undefined;
  const scope = lotScope(req.user!);
  if (lotId && !canAccessLot(req.user!, lotId)) throw new HttpError(403, 'You do not manage that parking lot');
  const inScope = (id: string) => !scope || scope.includes(id);
  const keep = (d: FirebaseFirestore.QueryDocumentSnapshot) => (!lotId || d.data().lotId === lotId) && inScope(d.data().lotId);

  const out = await cached(`stats|${scope ? scope.join(',') : '*'}|${lotId ?? ''}`, 30 * 60_000, async () => {
  const [lotsSnap, parkedSnap, exitedSnap, entriesSnap, paymentsSnap] = await Promise.all([
    db.collection('lots').get(),
    db.collection('sessions').where('status', '==', 'parked').select('lotId').get(),
    db.collection('sessions').where('exitAt', '>=', Timestamp.fromMillis(weekStart)).select('lotId', 'entryAt', 'dayStart', 'exitAt', 'amount', 'paidAmount', 'checkedOutBy').get(),
    db.collection('sessions').where('entryAt', '>=', Timestamp.fromMillis(dayStart)).select('lotId', 'plateSource').get(),
    db.collection('payments').where('at', '>=', Timestamp.fromMillis(weekStart)).get(),
  ]);
  const parked = parkedSnap.docs.filter(keep);
  const lotDocs = lotsSnap.docs.filter((l) => inScope(l.id));
  const exited = exitedSnap.docs.filter(keep);

  // Money = cash actually received (the `payments` records made at check-in or later). It counts in the 18-hour DAY the
  // vehicle was logged in (a day starts when a vehicle is logged in; see lib/days.ts), not on the day it was received.
  // Older records from before payment moved to check-in (no paidAmount) count in full in their vehicle's day.
  type Cash = { lotId: string; day: number; amount: number; uid: string; name: string };
  const cash: Cash[] = [];
  for (const d of paymentsSnap.docs.filter(keep)) {
    const x = d.data();
    cash.push({ lotId: x.lotId, day: (x.dayStart ?? x.entryAt ?? x.at).toMillis(), amount: x.amount ?? 0, uid: x.by?.uid ?? 'unknown', name: x.by?.name ?? 'Unknown' });
  }
  for (const d of exited) {
    const x = d.data();
    if (x.paidAmount === undefined && (x.amount ?? 0) > 0) {
      cash.push({ lotId: x.lotId, day: (x.dayStart ?? x.entryAt).toMillis(), amount: x.amount, uid: x.checkedOutBy?.uid ?? 'unknown', name: x.checkedOutBy?.name ?? 'Unknown' });
    }
  }

  // chart: one bar per calendar date, adding up the days that STARTED on that date
  const series = Array.from({ length: 7 }, (_, i) => {
    const start = weekStart + i * DAY;
    const inDay = cash.filter((c) => c.day >= start && c.day < start + DAY);
    return { date: new Date(start + off).toISOString().slice(0, 10), revenue: inDay.reduce((s, c) => s + c.amount, 0), count: inDay.length };
  });
  const checkOutsToday = exited.filter((d) => d.data().exitAt.toMillis() >= dayStart).length;

  // "Today" = the latest 18-hour day of each lot (it stays until the next vehicle starts a new day)
  const latest = new Map<string, number>();
  for (const l of lotDocs) if (l.data().dayStart) latest.set(l.id, l.data().dayStart.toMillis());
  for (const c of cash) if (c.day > (latest.get(c.lotId) ?? 0)) latest.set(c.lotId, c.day);
  const current = cash.filter((c) => c.day === latest.get(c.lotId));
  const revenueToday = current.reduce((s, c) => s + c.amount, 0);

  // Cash received per attendant for the current day (for reconciliation)
  const byMap = new Map<string, { name: string; cars: number; revenue: number }>();
  for (const c of current) {
    const row = byMap.get(c.uid) ?? { name: c.name, cars: 0, revenue: 0 };
    row.cars += 1; row.revenue += c.amount; byMap.set(c.uid, row);
  }
  const byAttendant = [...byMap.values()].sort((a, b) => b.revenue - a.revenue);

  return {
    parkedNow: parked.length,
    checkInsToday: entriesSnap.docs.filter(keep).length,
    checkOutsToday,
    manualEntriesToday: entriesSnap.docs.filter(keep).filter((d) => d.data().plateSource === 'manual').length,
    byAttendant,
    revenueToday,
    revenue7d: series.reduce((s, d) => s + d.revenue, 0),
    series,
    occupancy: lotDocs.map((l) => ({
      lotId: l.id, name: l.data().name, capacity: l.data().capacity,
      parked: parkedSnap.docs.filter((d) => d.data().lotId === l.id).length,
    })),
  };
  });
  res.json(out);
}));

// ---- activity feed --------------------------------------------------------
r.get('/activity', requireAdmin, asyncH(async (req, res) => {
  const limit = Math.min(Number(req.query.limit ?? 50), 200);
  const scope = lotScope(req.user!);
  // Lot admins only see their own lots' events; read a wider window so the filtered list still fills up.
  const snap = await db.collection('activity').orderBy('at', 'desc').limit(scope ? 1000 : limit).get();
  res.json(snap.docs
    .filter((d) => !scope || scope.includes(d.data().lotId))
    .slice(0, limit)
    .map((d) => serialize({ id: d.id, ...d.data() })));
}));

export default r;
