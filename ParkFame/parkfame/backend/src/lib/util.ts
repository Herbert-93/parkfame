import { NextFunction, Request, Response } from 'express';
import { Timestamp } from 'firebase-admin/firestore';
import { db } from '../firebase';
import { applyFixedRates } from '../billing';

export class HttpError extends Error {
  constructor(public status: number, message: string) { super(message); }
}

export const asyncH = (fn: (req: Request, res: Response, next: NextFunction) => Promise<unknown>) =>
  (req: Request, res: Response, next: NextFunction) => { fn(req, res, next).catch(next); };

/** Audit trail: shows up in the admin Live Activity feed. */
export async function logAdmin(u: { uid: string; name: string }, message: string, extra: Record<string, unknown> = {}) {
  await db.collection('activity').add({
    type: 'ADMIN', message: `${u.name}: ${message}`, userId: u.uid, userName: u.name, lotId: null, at: Timestamp.now(), ...extra,
  });
}

export const normalizePlate = (p: string) => p.toUpperCase().replace(/[^A-Z0-9]/g, '');

/** Monthly payers are kept in the `monthlyPlates` collection, one document per lot + plate. */
export const monthlyDocId = (lotId: string, plate: string) => `${lotId}_${plate}`;

/** True when this plate is a monthly payer in this lot and its month is still paid at `atMs`. */
export async function isMonthlyPlate(lotId: string, plate: string, atMs: number): Promise<boolean> {
  const s = await db.collection('monthlyPlates').doc(monthlyDocId(lotId, plate)).get();
  if (!s.exists) return false;
  const until = s.data()!.paidUntil as Timestamp | null | undefined;
  return !until || until.toMillis() >= atMs;
}

/** Firestore Timestamps -> ISO strings, recursively */
export function serialize(data: any): any {
  if (data && typeof data.toDate === 'function') return data.toDate().toISOString();
  if (Array.isArray(data)) return data.map(serialize);
  if (data && typeof data === 'object') return Object.fromEntries(Object.entries(data).map(([k, v]) => [k, serialize(v)]));
  return data;
}

export function sessionDto(doc: FirebaseFirestore.DocumentSnapshot) {
  const { photoThumb, ...rest } = doc.data() as any;
  const rates = rest.rates ? applyFixedRates(rest.rates) : rest.rates;
  // Records from before payment moved to check-in have no paidAmount: a finished stay counts as paid in full, a parked one as not paid.
  const paidAmount: number = rest.paidAmount ?? (rest.status === 'exited' ? (rest.amount ?? 0) : 0);
  return serialize({
    id: doc.id, ...rest, rates, parkingType: rest.parkingType ?? 'standard', monthly: rest.monthly === true,
    paidAmount, payments: rest.payments ?? [], unpaid: rest.unpaid === true, hasPhoto: !!photoThumb,
  });
}
