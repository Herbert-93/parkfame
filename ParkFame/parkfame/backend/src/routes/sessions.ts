import { Router } from 'express';
import { Timestamp } from 'firebase-admin/firestore';
import { z } from 'zod';
import { db } from '../firebase';
import { applyFixedRates, stayFee } from '../billing';
import { RateConfig, VEHICLE_SIZES, PARKING_TYPES, AppUser, ParkingType, VehicleSize } from '../types';
import { cached, clearCache } from '../lib/cache';
import { resolveDayStart } from '../lib/days';
import { asyncH, HttpError, isMonthlyPlate, logAdmin, normalizePlate, serialize, sessionDto } from '../lib/util';
import { canAccessLot, lotScope, requireSuperAdmin } from '../middleware';

const r = Router();

const checkInSchema = z.object({
  plate: z.string().min(3).max(24), // plates can be longer than 10 characters
  size: z.enum(VEHICLE_SIZES as [VehicleSize, ...VehicleSize[]]),
  lotId: z.string().optional(),
  ownerName: z.string().max(80).optional(),
  ownerPhone: z.string().max(20).optional(),
  photoBase64: z.string().max(900_000).optional(),
  plateSource: z.enum(['scan', 'manual']).default('manual'),
  detectedPlate: z.string().max(24).optional(),
  entryAt: z.string().datetime().optional(), // back-dating: car was already parked before it was logged (admin accounts only)
  parkingType: z.enum(PARKING_TYPES as [ParkingType, ...ParkingType[]]).default('standard'), // 'day' = flat day-parking fee
  clientId: z.string().regex(/^[A-Za-z0-9_-]{8,64}$/).optional(), // makes retries / offline sync safe (no duplicates)
  capturedAt: z.string().datetime().optional(), // when the phone captured it (offline sync)
  paid: z.boolean().default(false), // did the customer pay when checking in?
});

const MAX_OFFLINE_DAYS = 14;

const MAX_BACKDATE_DAYS = 400;

/** Fee for the whole stay up to `endMs` (monthly cars: UGX 2,000 per night). */
const feeOf = (s: FirebaseFirestore.DocumentData, endMs: number) =>
  stayFee(s.entryAt.toMillis(), endMs, s.size, s.rates as RateConfig, s.parkingType ?? 'standard', s.monthly === true);

/** Cash received so far. Records from before payment moved to check-in: a finished stay counts as paid. */
const paidOf = (s: FirebaseFirestore.DocumentData): number => s.paidAmount ?? (s.status === 'exited' ? (s.amount ?? 0) : 0);

/**
 * Every field the app and the admin panel need, WITHOUT the number-plate photo.
 * The photo is large (hundreds of KB per vehicle); leaving it out of the lists makes them load many times faster.
 * Every check-in requires a photo, so the lists simply report hasPhoto = true.
 */
const LIST_FIELDS = [
  'lotId', 'lotName', 'plate', 'size', 'parkingType', 'status', 'plateSource', 'detectedPlate', 'ownerName', 'ownerPhone',
  'entryAt', 'backdated', 'syncedLate', 'recordedAt', 'exitAt', 'amount', 'minutes', 'blocks', 'paymentMethod', 'rates',
  'checkedInBy', 'checkedOutBy', 'monthly', 'paidAmount', 'payments', 'unpaid', 'dayStart',
];

function assertAccess(u: AppUser, lotId: string) {
  if (!canAccessLot(u, lotId)) throw new HttpError(403, 'This car belongs to another parking lot');
}

// ---- list -----------------------------------------------------------------
/** The list of vehicles that already left only goes back this many days (older ones are found with the search). */
const LEFT_DAYS = 2;
/** Lists are remembered until something is written (see clearCache); this is only a safety net. */
const LIST_TTL_MS = 30 * 60_000;

r.get('/', asyncH(async (req, res) => {
  const u = req.user!;
  const lotId = u.role === 'attendant' ? u.lotId : (req.query.lotId as string | undefined);
  const scope = lotScope(u);
  if (lotId && !canAccessLot(u, lotId)) throw new HttpError(403, 'You do not manage that parking lot');
  const status = req.query.status as string | undefined;
  const search = normalizePlate(String(req.query.q ?? ''));

  const key = `list|${scope ? scope.join(',') : '*'}|${lotId ?? ''}|${status ?? ''}|${search}`;
  const items = await cached(key, LIST_TTL_MS, async () => {
    let q: FirebaseFirestore.Query = db.collection('sessions');
    if (status === 'exited' && !search) {
      // only the latest days: reading every vehicle that ever left on every refresh is what used up the database quota
      q = q.where('exitAt', '>=', Timestamp.fromMillis(Date.now() - LEFT_DAYS * 86400_000));
    } else {
      if (lotId) q = q.where('lotId', '==', lotId);
      if (status === 'parked' || status === 'exited') q = q.where('status', '==', status);
      // every vehicle that has left with money still owing (this is what the Not Paid screen needs)
      else if (status === 'unpaid') q = q.where('status', '==', 'exited').where('unpaid', '==', true);
    }
    const snap = await q.select(...LIST_FIELDS).get();
    return snap.docs
      .filter((d) => !lotId || d.data().lotId === lotId)
      .filter((d) => !scope || scope.includes(d.data().lotId))
      .filter((d) => !search || (d.data().plate as string).includes(search))
      .sort((a, b) => {
        const ta = (a.data().exitAt ?? a.data().entryAt).toMillis();
        const tb = (b.data().exitAt ?? b.data().entryAt).toMillis();
        return tb - ta;
      })
      .slice(0, 300)
      .map((d) => ({ ...sessionDto(d), hasPhoto: true }));
  });
  res.json(items);
}));

// ---- check-in -------------------------------------------------------------
r.post('/check-in', asyncH(async (req, res) => {
  const body = checkInSchema.parse(req.body);
  const u = req.user!;
  // Back-dating is reserved for admin accounts. The role comes from the database, never from the client.
  if (body.entryAt !== undefined && u.role !== 'admin') throw new HttpError(403, 'Only an admin can back-date a check-in');
  const lotId = u.role === 'attendant' ? u.lotId : (body.lotId ?? u.lotId);
  if (!lotId) throw new HttpError(400, 'No parking lot is assigned to this account');
  assertAccess(u, lotId);
  const sid = body.clientId ? `c_${body.clientId}` : null;
  if (sid) {
    const dup = await db.collection('sessions').doc(sid).get();
    if (dup.exists) { assertAccess(u, dup.data()!.lotId); return res.status(200).json(sessionDto(dup)); } // already received
  }
  const lotSnap = await db.collection('lots').doc(lotId).get();
  if (!lotSnap.exists) throw new HttpError(404, 'Parking lot not found');
  const lot = lotSnap.data()!;

  const plate = normalizePlate(body.plate);
  if (plate.length < 3 || plate.length > 20) throw new HttpError(400, 'Number plate must be 3 to 20 letters/digits');
  const detected = body.detectedPlate ? normalizePlate(body.detectedPlate) : null;
  if (!body.photoBase64) throw new HttpError(400, 'A photo of the number plate is required');
  // Anti-fraud: a scanned plate can never be altered. Only an explicit "manual" entry may differ, and it is flagged.
  if (body.plateSource === 'scan' && plate !== detected) throw new HttpError(400, 'A scanned plate cannot be edited. Retake the photo or use manual entry.');
  const manual = body.plateSource === 'manual';
  const parked = await db.collection('sessions').where('lotId', '==', lotId).where('status', '==', 'parked').select('plate').get();
  if (parked.docs.some((d) => d.data().plate === plate)) throw new HttpError(409, `${plate} is already parked in this lot`);

  const ref = sid ? db.collection('sessions').doc(sid) : db.collection('sessions').doc();
  const now = Timestamp.now();
  // capturedAt = when the phone really took the photo (differs from "now" only for offline sync)
  let capturedMs = now.toMillis();
  if (body.capturedAt) {
    capturedMs = new Date(body.capturedAt).getTime();
    if (capturedMs > now.toMillis() + 5 * 60_000) throw new HttpError(400, 'Capture time cannot be in the future');
    if (capturedMs < now.toMillis() - MAX_OFFLINE_DAYS * 86400_000) throw new HttpError(400, `Offline records older than ${MAX_OFFLINE_DAYS} days cannot be synced`);
  }
  const syncedLate = capturedMs < now.toMillis() - 2 * 60_000;
  const captured = Timestamp.fromMillis(Math.min(capturedMs, now.toMillis()));
  let entryAt = captured;
  let backdated = false;
  if (body.entryAt) {
    const t = new Date(body.entryAt).getTime();
    if (t > capturedMs + 5 * 60_000) throw new HttpError(400, 'Entry time cannot be in the future');
    if (t < capturedMs - MAX_BACKDATE_DAYS * 86400_000) throw new HttpError(400, `Entry time cannot be more than ${MAX_BACKDATE_DAYS} days ago`);
    if (t < capturedMs - 60_000) { entryAt = Timestamp.fromMillis(t); backdated = true; }
  }
  // a car that is physically there must always be recordable, so a late (offline) sync ignores the capacity limit
  if (!syncedLate && parked.size >= lot.capacity) throw new HttpError(409, 'Parking lot is full');
  const monthly = await isMonthlyPlate(lotId, plate, now.toMillis()); // a registered monthly payer is tagged automatically
  // Payment is taken at check-in: "paid" means the first block (or first night / flat day fee) was received.
  const firstFee = stayFee(entryAt.toMillis(), entryAt.toMillis() + 60_000, body.size, lot.rates as RateConfig, body.parkingType, monthly).amount;
  const paidNow = body.paid ? firstFee : 0;
  const payments = body.paid ? [{ amount: firstFee, at: captured, by: { uid: u.uid, name: u.name } }] : [];
  // the 18-hour day this vehicle belongs to (starts a new day when the previous one has ended)
  const dayStart = await resolveDayStart(lotId, entryAt.toMillis());
  const batch = db.batch();
  batch.create(ref, {
    lotId, lotName: lot.name, plate, size: body.size, parkingType: body.parkingType, status: 'parked', monthly,
    paidAmount: paidNow, payments, dayStart,
    plateSource: body.plateSource, detectedPlate: detected,
    ownerName: body.ownerName ?? null, ownerPhone: body.ownerPhone ?? null,
    photoThumb: body.photoBase64 ?? null,
    entryAt, backdated, syncedLate, recordedAt: now, exitAt: null, amount: null, minutes: null, blocks: null, paymentMethod: null,
    rates: applyFixedRates(lot.rates), // snapshot: later rate changes never affect a car already parked
    checkedInBy: { uid: u.uid, name: u.name }, checkedOutBy: null,
  });
  batch.set(db.collection('activity').doc(), {
    type: 'CHECK_IN', message: `${u.name} checked in ${plate} (${lot.rates.sizes[body.size].label})${body.parkingType === 'day' ? ' [DAY PARKING]' : ''}${monthly ? ' [MONTHLY]' : ''}${body.paid ? ` [PAID UGX ${firstFee.toLocaleString('en-US')}]` : ' [NOT PAID]'}${manual ? ' [MANUAL ENTRY - scan not used]' : ''}${backdated ? ` [BACK-DATED: parked since ${entryAt.toDate().toISOString()}]` : ''}${syncedLate ? ` [RECORDED OFFLINE at ${captured.toDate().toISOString()}, synced later]` : ''}`,
    flagged: manual || backdated,
    sessionId: ref.id, plate, userId: u.uid, userName: u.name, lotId, lotName: lot.name, at: captured,
  });
  if (body.paid) {
    batch.set(db.collection('payments').doc(), {
      sessionId: ref.id, plate, lotId, lotName: lot.name, amount: firstFee, kind: 'check-in', at: captured, entryAt, dayStart, by: { uid: u.uid, name: u.name },
    });
  }
  try { await batch.commit(); clearCache(); }
  catch (e) {
    if (sid && (e as { code?: number }).code === 6) return res.status(200).json(sessionDto(await ref.get())); // two retries raced: keep the first
    throw e;
  }
  res.status(201).json(sessionDto(await ref.get()));
}));

// ---- main admin: edit / delete any vehicle record -------------------------
r.patch('/:id', requireSuperAdmin, asyncH(async (req, res) => {
  const b = z.object({
    plate: z.string().min(3).max(24).optional(),
    size: z.enum(VEHICLE_SIZES as [VehicleSize, ...VehicleSize[]]).optional(),
    entryAt: z.string().datetime().optional(),
    ownerName: z.string().max(80).nullable().optional(),
    ownerPhone: z.string().max(20).nullable().optional(),
  }).parse(req.body);
  const ref = db.collection('sessions').doc(req.params.id);
  const snap = await ref.get();
  if (!snap.exists) throw new HttpError(404, 'Not found');
  const s = snap.data()!;
  const upd: Record<string, unknown> = {};

  if (b.plate !== undefined) {
    const plate = normalizePlate(b.plate);
    if (plate.length < 3 || plate.length > 20) throw new HttpError(400, 'Number plate must be 3 to 20 letters/digits');
    if (plate !== s.plate && s.status === 'parked') {
      const dup = await db.collection('sessions').where('lotId', '==', s.lotId).where('status', '==', 'parked').get();
      if (dup.docs.some((d) => d.id !== ref.id && d.data().plate === plate)) throw new HttpError(409, `${plate} is already parked in this lot`);
    }
    upd.plate = plate;
  }
  if (b.size !== undefined) upd.size = b.size;
  if (b.ownerName !== undefined) upd.ownerName = b.ownerName;
  if (b.ownerPhone !== undefined) upd.ownerPhone = b.ownerPhone;
  if (b.entryAt !== undefined) {
    const t = new Date(b.entryAt).getTime();
    if (t > Date.now() + 5 * 60_000) throw new HttpError(400, 'Entry time cannot be in the future');
    if (s.exitAt && t > s.exitAt.toMillis()) throw new HttpError(400, 'Entry time cannot be after the check-out time');
    upd.entryAt = Timestamp.fromMillis(t);
  }
  if (!Object.keys(upd).length) return res.json({ ok: true });

  // a finished session keeps its amount in sync with the corrected details
  if (s.status === 'exited' && (upd.size !== undefined || upd.entryAt !== undefined)) {
    const entry = (upd.entryAt as Timestamp | undefined) ?? s.entryAt;
    const q = stayFee(entry.toMillis(), s.exitAt.toMillis(), (upd.size as VehicleSize | undefined) ?? s.size, s.rates as RateConfig, s.parkingType ?? 'standard', s.monthly === true);
    upd.amount = q.amount; upd.minutes = q.minutes; upd.blocks = q.blocks;
    upd.unpaid = q.amount - paidOf(s) > 0;
  }
  await ref.update(upd);
  clearCache();
  await logAdmin(req.user!, `edited the record of ${s.plate}${upd.plate && upd.plate !== s.plate ? ` (now ${upd.plate})` : ''}`, { plate: (upd.plate as string) ?? s.plate, sessionId: ref.id, lotId: s.lotId, lotName: s.lotName });
  res.json({ ok: true });
}));

r.delete('/:id', requireSuperAdmin, asyncH(async (req, res) => {
  const ref = db.collection('sessions').doc(req.params.id);
  const snap = await ref.get();
  if (!snap.exists) throw new HttpError(404, 'Not found');
  const s = snap.data()!;
  await ref.delete();
  clearCache();
  await logAdmin(req.user!, `deleted the record of ${s.plate}`, { plate: s.plate, lotId: s.lotId, lotName: s.lotName });
  res.json({ ok: true });
}));

// ---- detail (with photo) --------------------------------------------------
r.get('/:id', asyncH(async (req, res) => {
  const snap = await db.collection('sessions').doc(req.params.id).get();
  if (!snap.exists) throw new HttpError(404, 'Not found');
  assertAccess(req.user!, snap.data()!.lotId);
  res.json({ ...sessionDto(snap), photo: snap.data()!.photoThumb ?? null });
}));

// ---- live fee quote -------------------------------------------------------
r.get('/:id/quote', asyncH(async (req, res) => {
  const snap = await db.collection('sessions').doc(req.params.id).get();
  if (!snap.exists) throw new HttpError(404, 'Not found');
  const s = snap.data()!;
  assertAccess(req.user!, s.lotId);
  const q = feeOf(s, s.status === 'exited' && s.exitAt ? s.exitAt.toMillis() : Date.now());
  const paid = paidOf(s);
  res.json({ ...q, paidAmount: paid, balance: Math.max(0, q.amount - paid) });
}));

// ---- check-out: the vehicle has left. It is NOT linked to payment; any money still owing stays on the Not Paid list ----
r.post('/:id/check-out', asyncH(async (req, res) => {
  const u = req.user!;
  // exitAt = when the vehicle really left (only differs from "now" when the phone was offline)
  const body = z.object({ exitAt: z.string().datetime().optional() }).parse(req.body ?? {});
  const ref = db.collection('sessions').doc(req.params.id);

  const out = await db.runTransaction(async (tx) => {
    const snap = await tx.get(ref);
    if (!snap.exists) throw new HttpError(404, 'Not found');
    const s = snap.data()!;
    assertAccess(u, s.lotId);
    if (s.status !== 'parked') throw new HttpError(409, 'This car has already been checked out');
    const now = Timestamp.now();
    let exitAt = now;
    let late = false;
    if (body.exitAt) {
      const t = new Date(body.exitAt).getTime();
      if (t > now.toMillis() + 5 * 60_000) throw new HttpError(400, 'Check-out time cannot be in the future');
      if (t < now.toMillis() - MAX_OFFLINE_DAYS * 86400_000) throw new HttpError(400, `Offline records older than ${MAX_OFFLINE_DAYS} days cannot be synced`);
      if (t < s.entryAt.toMillis()) throw new HttpError(400, 'Check-out time cannot be before the check-in time');
      exitAt = Timestamp.fromMillis(Math.min(t, now.toMillis()));
      late = t < now.toMillis() - 2 * 60_000;
    }
    const q = feeOf(s, exitAt.toMillis());
    const paid = paidOf(s);
    const balance = Math.max(0, q.amount - paid);
    tx.update(ref, {
      status: 'exited', exitAt, amount: q.amount, minutes: q.minutes, blocks: q.blocks,
      paidAmount: paid, unpaid: balance > 0,
      checkedOutBy: { uid: u.uid, name: u.name }, ...(late ? { syncedLate: true } : {}),
    });
    tx.set(db.collection('activity').doc(), {
      type: 'CHECK_OUT',
      message: `${u.name} checked out ${s.plate} (left the parking)${balance > 0 ? ` [NOT PAID: UGX ${balance.toLocaleString('en-US')} still owing]` : ''}${late ? ` [RECORDED OFFLINE at ${exitAt.toDate().toISOString()}, synced later]` : ''}`,
      sessionId: ref.id, plate: s.plate, userId: u.uid, userName: u.name,
      lotId: s.lotId, lotName: s.lotName, at: exitAt,
    });
    return { ...q, paidAmount: paid, balance };
  });
  clearCache();
  res.json(serialize(out));
}));

// ---- pay: records cash received for a vehicle (parked or already gone). Settles everything owed up to that moment ----
r.post('/:id/pay', asyncH(async (req, res) => {
  const u = req.user!;
  // `at` = when the phone really received the cash (only differs from "now" when the phone was offline)
  // `amount` = how much was received (optional: leave it out for the full balance). Paying part of it is allowed;
  // the rest stays owing. `clientId` makes a retry safe (the same payment is never recorded twice).
  const body = z.object({
    at: z.string().datetime().optional(),
    amount: z.number().positive().max(1_000_000_000).optional(),
    clientId: z.string().regex(/^[A-Za-z0-9_-]{8,64}$/).optional(),
  }).parse(req.body ?? {});
  const ref = db.collection('sessions').doc(req.params.id);
  const payRef = body.clientId ? db.collection('payments').doc(`p_${body.clientId}`) : db.collection('payments').doc();

  const out = await db.runTransaction(async (tx) => {
    const snap = await tx.get(ref);
    const dup = body.clientId ? await tx.get(payRef) : null;
    if (!snap.exists) throw new HttpError(404, 'Not found');
    const s = snap.data()!;
    assertAccess(u, s.lotId);
    if (dup && dup.exists) {
      // this exact payment was already recorded (a retry): report it again instead of recording it twice
      const paidNow = paidOf(s);
      const total = feeOf(s, s.status === 'exited' && s.exitAt ? s.exitAt.toMillis() : Date.now()).amount;
      return { amount: dup.data()!.amount as number, paidAmount: paidNow, balance: Math.max(0, total - paidNow) };
    }
    const now = Timestamp.now();
    let at = now;
    let late = false;
    if (body.at) {
      const t = new Date(body.at).getTime();
      if (t > now.toMillis() + 5 * 60_000) throw new HttpError(400, 'Payment time cannot be in the future');
      if (t < now.toMillis() - MAX_OFFLINE_DAYS * 86400_000) throw new HttpError(400, `Offline records older than ${MAX_OFFLINE_DAYS} days cannot be synced`);
      if (t < s.entryAt.toMillis()) throw new HttpError(400, 'Payment time cannot be before the check-in time');
      at = Timestamp.fromMillis(Math.min(t, now.toMillis()));
      late = t < now.toMillis() - 2 * 60_000;
    }
    const q = feeOf(s, s.status === 'exited' && s.exitAt ? s.exitAt.toMillis() : at.toMillis());
    const paid = paidOf(s);
    const owed = Math.max(0, q.amount - paid);
    if (owed <= 0) throw new HttpError(409, 'This vehicle has already been paid in full');
    const received = body.amount !== undefined ? Math.min(Math.round(body.amount), owed) : owed; // never more than what is owed
    if (received <= 0) throw new HttpError(400, 'Enter an amount greater than zero');
    const remaining = owed - received;
    const entry = { amount: received, at, by: { uid: u.uid, name: u.name } };
    tx.update(ref, { paidAmount: paid + received, payments: [...(s.payments ?? []), entry], unpaid: remaining > 0 });
    tx.set(payRef, {
      sessionId: ref.id, plate: s.plate, lotId: s.lotId, lotName: s.lotName, amount: received, kind: 'later', at, entryAt: s.entryAt, dayStart: s.dayStart ?? s.entryAt, by: entry.by,
    });
    tx.set(db.collection('activity').doc(), {
      type: 'PAYMENT',
      message: `${u.name} received UGX ${received.toLocaleString('en-US')} cash from ${s.plate}${remaining > 0 ? ` [PART PAYMENT: UGX ${remaining.toLocaleString('en-US')} still owing]` : ''}${late ? ` [RECORDED OFFLINE at ${at.toDate().toISOString()}, synced later]` : ''}`,
      sessionId: ref.id, plate: s.plate, amount: received, userId: u.uid, userName: u.name, lotId: s.lotId, lotName: s.lotName, at,
    });
    return { amount: received, paidAmount: paid + received, balance: remaining };
  });
  clearCache();
  res.json(out);
}));

export default r;
