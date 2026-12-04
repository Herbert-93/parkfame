import { useCallback, useEffect, useRef, useState } from 'react';
import { auth } from './firebase';

export const API = ((import.meta.env.VITE_API_URL as string) || '').replace(/\/$/, '');

export async function api<T = any>(path: string, init: RequestInit = {}): Promise<T> {
  const token = await auth.currentUser?.getIdToken();
  const res = await fetch(`${API}${path}`, {
    ...init,
    headers: { 'Content-Type': 'application/json', ...(token ? { Authorization: `Bearer ${token}` } : {}), ...(init.headers || {}) },
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error((data as any).error || `Request failed (${res.status})`);
  return data as T;
}

export type Size = 'motorcycle' | 'small'; // bike and car only
export const SIZES: Size[] = ['motorcycle', 'small'];
export interface Rates { currency: 'UGX'; blockHours: number; graceMinutes: number; overstayHours?: number; bikeLongStayDays?: number; bikeLongStayBlockHours?: number; sizes: Record<Size, { label: string; ratePerBlock: number }> }
export interface Lot { id: string; name: string; address: string; capacity: number; active: boolean; rates: Rates }
export interface Session {
  id: string; lotId: string; lotName: string; plate: string; size: Size; status: 'parked' | 'exited';
  ownerName?: string | null; ownerPhone?: string | null; hasPhoto: boolean;
  entryAt: string; exitAt?: string | null; amount?: number | null; minutes?: number | null; blocks?: number | null;
  paymentMethod?: string | null; backdated?: boolean; monthly?: boolean; paidAmount?: number; unpaid?: boolean; parkingType?: ParkingType; plateSource?: 'scan' | 'manual'; detectedPlate?: string | null; rates: Rates; checkedInBy?: { name: string }; checkedOutBy?: { name: string } | null;
}
export interface Activity { id: string; type: 'CHECK_IN' | 'CHECK_OUT' | 'PAYMENT' | 'LOGIN' | 'ADMIN'; message: string; plate?: string; userName: string; lotName?: string; at: string }

export const money = (n?: number | null) => `UGX ${Math.round(n ?? 0).toLocaleString('en-US')}`;
export const fmtDateTime = (iso?: string | null) =>
  iso ? new Date(iso).toLocaleString('en-GB', { day: '2-digit', month: 'short', hour: '2-digit', minute: '2-digit' }) : '-';
export function duration(mins: number) {
  const d = Math.floor(mins / 1440), h = Math.floor((mins % 1440) / 60), m = mins % 60;
  return [d ? `${d}d` : '', h ? `${h}h` : '', `${m}m`].filter(Boolean).join(' ');
}
/** Fixed tariff, enforced by the server: bike 1,000 and car 2,000 per block. */
export const FIXED_RATES: Record<Size, number> = { motorcycle: 1000, small: 2000 };
export const DAY_PARKING_FLAT = 1000;
export const LONG_STAY_DAYS = 30;
export type ParkingType = 'standard' | 'day';

/** Same rules as the backend: grace, 6h late-pickup window after each block, 24h blocks after 30 days, flat day parking. */
export function calcFee(entryMs: number, exitMs: number, size: Size, cfg: Rates, parkingType: ParkingType = 'standard') {
  const minutes = Math.max(0, Math.ceil((exitMs - entryMs) / 60000));
  if (parkingType === 'day') return { minutes, blocks: 1, amount: DAY_PARKING_FLAT };
  if (minutes <= cfg.graceMinutes) return { minutes, blocks: 0, amount: 0 };
  const rate = FIXED_RATES[size] ?? FIXED_RATES.small; // older records of other vehicle types bill as a car
  const blockMin = cfg.blockHours * 60;
  const windowMin = Math.round((cfg.overstayHours ?? 6) * 60);
  const longMin = 24 * 60;
  const stdBlocks = 1 + Math.max(0, Math.ceil((minutes - windowMin) / blockMin) - 1);
  const stdMax = Math.ceil((LONG_STAY_DAYS * 1440) / blockMin);
  const paidUntil = stdMax * blockMin;
  const longBlocks = minutes > paidUntil + windowMin ? Math.ceil((minutes - paidUntil - windowMin) / longMin) : 0;
  const blocks = Math.min(stdBlocks, stdMax) + longBlocks;
  return { minutes, blocks, amount: blocks * rate };
}

/** A monthly car pays this much for every night (every started 24 hours). */
export const MONTHLY_NIGHT_RATE = 2000;

/**
 * Fee for a whole stay (same as the backend `stayFee`). Customers pay when they check in, so the first block is
 * always due: no free grace and never less than one block. Monthly cars: UGX 2,000 per night.
 */
export function stayFee(entryMs: number, endMs: number, size: Size, cfg: Rates, parkingType: ParkingType = 'standard', monthly = false) {
  const end = Math.max(endMs, entryMs + 60000);
  if (monthly && parkingType !== 'day') {
    const minutes = Math.ceil((end - entryMs) / 60000);
    const nights = Math.max(1, Math.ceil(minutes / 1440));
    return { minutes, blocks: nights, amount: nights * MONTHLY_NIGHT_RATE };
  }
  return calcFee(entryMs, end, size, { ...cfg, graceMinutes: 0 }, parkingType);
}

/** Auto-refreshing fetch: the admin sees mobile-app activity within seconds */
export function usePoll<T>(fn: () => Promise<T>, ms: number, deps: unknown[] = []) {
  const [data, setData] = useState<T | null>(null);
  const [error, setError] = useState('');
  const [loading, setLoading] = useState(true);
  const ref = useRef(fn);
  ref.current = fn;
  const reload = useCallback(async () => {
    try { setData(await ref.current()); setError(''); }
    catch (e: any) { setError(e.message); }
    finally { setLoading(false); }
  }, []);
  useEffect(() => {
    setLoading(true);
    reload();
    const t = setInterval(reload, ms);
    return () => clearInterval(t);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [ms, reload, ...deps]);
  return { data, error, loading, reload };
}
