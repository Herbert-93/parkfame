import { Router } from 'express';
import { Timestamp } from 'firebase-admin/firestore';
import { z } from 'zod';
import { db } from '../firebase';
import { cached, clearCache } from '../lib/cache';
import { asyncH, HttpError, logAdmin, monthlyDocId, normalizePlate, serialize } from '../lib/util';
import { canAccessLot, lotScope, requireAdmin } from '../middleware';

/**
 * Monthly payers: vehicles that pay once a month instead of per visit.
 * Only admins can add or remove them. When a registered plate is checked in, the session is tagged MONTHLY
 * automatically and nothing is charged for the visit.
 */
const r = Router();

// ---- list (attendants get their own lot; the phone keeps a copy so the tag also works offline) --------------
r.get('/', asyncH(async (req, res) => {
  const u = req.user!;
  const lotId = u.role === 'attendant' ? u.lotId : (req.query.lotId as string | undefined);
  if (lotId && !canAccessLot(u, lotId)) throw new HttpError(403, 'You do not manage that parking lot');
  const scope = lotScope(u);
  const rows = await cached(`monthly|${scope ? scope.join(',') : '*'}|${lotId ?? ''}`, 30 * 60_000, async () => {
    let q: FirebaseFirestore.Query = db.collection('monthlyPlates');
    if (lotId) q = q.where('lotId', '==', lotId);
    const snap = await q.get();
    return snap.docs
      .filter((d) => !scope || scope.includes(d.data().lotId))
      .map((d) => serialize({ id: d.id, ...d.data() }))
      .sort((a, b) => String(a.plate).localeCompare(String(b.plate)));
  });
  res.json(rows);
}));

// ---- add, or renew (same plate again just updates it) -----------------------------------------------------------
r.post('/', requireAdmin, asyncH(async (req, res) => {
  const b = z.object({
    lotId: z.string().min(1),
    plate: z.string().min(3).max(24),
    ownerName: z.string().max(80).nullable().optional(),
    paidUntil: z.string().datetime().nullable().optional(), // last day the month is paid for; empty = no end date
  }).parse(req.body);
  const u = req.user!;
  if (!canAccessLot(u, b.lotId)) throw new HttpError(403, 'You do not manage that parking lot');
  const lot = await db.collection('lots').doc(b.lotId).get();
  if (!lot.exists) throw new HttpError(404, 'Parking lot not found');
  const plate = normalizePlate(b.plate);
  if (plate.length < 3 || plate.length > 20) throw new HttpError(400, 'Number plate must be 3 to 20 letters/digits');

  const ref = db.collection('monthlyPlates').doc(monthlyDocId(b.lotId, plate));
  const existed = (await ref.get()).exists;
  await ref.set({
    lotId: b.lotId, lotName: lot.data()!.name, plate,
    ownerName: b.ownerName ? b.ownerName : null,
    paidUntil: b.paidUntil ? Timestamp.fromMillis(new Date(b.paidUntil).getTime()) : null,
    updatedAt: Timestamp.now(), updatedBy: { uid: u.uid, name: u.name },
    ...(existed ? {} : { createdAt: Timestamp.now() }),
  }, { merge: true });
  await logAdmin(u, `${existed ? 'renewed' : 'added'} monthly payer ${plate}`, { plate, lotId: b.lotId, lotName: lot.data()!.name });
  clearCache();
  res.status(existed ? 200 : 201).json({ ok: true });
}));

// ---- remove ---------------------------------------------------------------------------------------------------
r.delete('/:id', requireAdmin, asyncH(async (req, res) => {
  const ref = db.collection('monthlyPlates').doc(req.params.id);
  const snap = await ref.get();
  if (!snap.exists) throw new HttpError(404, 'Not found');
  const m = snap.data()!;
  if (!canAccessLot(req.user!, m.lotId)) throw new HttpError(403, 'You do not manage that parking lot');
  await ref.delete();
  clearCache();
  await logAdmin(req.user!, `removed monthly payer ${m.plate}`, { plate: m.plate, lotId: m.lotId, lotName: m.lotName });
  res.json({ ok: true });
}));

export default r;
