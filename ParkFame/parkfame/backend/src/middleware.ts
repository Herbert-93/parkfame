import { NextFunction, Request, Response } from 'express';
import { auth, db } from './firebase';
import { AppUser } from './types';

/**
 * Accounts are remembered for 5 minutes: every request used to cost one database read just to look up the user.
 * If the database cannot be read (quota used up, outage), the remembered account is still accepted so people who
 * were already signed in can keep working.
 */
const userCache = new Map<string, { at: number; data: Omit<AppUser, 'uid'> }>();

export async function requireAuth(req: Request, res: Response, next: NextFunction) {
  const h = req.headers.authorization;
  if (!h?.startsWith('Bearer ')) return res.status(401).json({ error: 'Missing token' });
  let uid: string;
  try {
    uid = (await auth.verifyIdToken(h.slice(7))).uid;
  } catch (e) {
    console.error('Token check failed:', (e as Error).message); // shows the real reason in the Render logs
    return res.status(401).json({ error: 'Invalid or expired token' });
  }
  const hit = userCache.get(uid);
  let data: Omit<AppUser, 'uid'>;
  if (hit && Date.now() - hit.at < 5 * 60_000) {
    data = hit.data;
  } else {
    try {
      const snap = await db.collection('users').doc(uid).get();
      if (!snap.exists) return res.status(403).json({ error: 'Account is not registered in ParkFame' });
      data = snap.data() as Omit<AppUser, 'uid'>;
      if (userCache.size > 200) userCache.clear();
      userCache.set(uid, { at: Date.now(), data });
    } catch (e) {
      console.error('Database read failed during sign-in:', (e as Error).message);
      if (!hit) return res.status(503).json({ error: 'The server could not reach the database. Try again in a moment.' });
      data = hit.data; // use the remembered account until the database is back
    }
  }
  if (data.active === false) return res.status(403).json({ error: 'Account disabled' });
  const user: AppUser = { uid, ...data };
  // An admin tied to one lot (lotId set, no lotIds list) is a lot admin, never a main admin.
  if (user.role === 'admin' && !Array.isArray(user.lotIds) && user.lotId) user.lotIds = [user.lotId];
  req.user = user;
  next();
}

export function requireAdmin(req: Request, res: Response, next: NextFunction) {
  if (req.user?.role !== 'admin') return res.status(403).json({ error: 'Admin only' });
  next();
}

/** Lot ids this user may work with. null = every lot (super admin). */
export function lotScope(u: AppUser): string[] | null {
  if (u.role === 'admin') return Array.isArray(u.lotIds) ? u.lotIds : null;
  return u.lotId ? [u.lotId] : [];
}

export const isSuperAdmin = (u: AppUser) => u.role === 'admin' && lotScope(u) === null;

export function canAccessLot(u: AppUser, lotId: string | null | undefined) {
  const scope = lotScope(u);
  return scope === null || (!!lotId && scope.includes(lotId));
}

export function requireSuperAdmin(req: Request, res: Response, next: NextFunction) {
  if (!req.user || !isSuperAdmin(req.user)) return res.status(403).json({ error: 'Only a main administrator can do this' });
  next();
}
