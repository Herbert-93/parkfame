import { ParkingType, RateConfig, VehicleSize } from './types';

export const DEFAULT_OVERSTAY_HOURS = 6;

/**
 * Fixed tariff (UGX), enforced by the server everywhere so it cannot be changed from the admin panel
 * and old rates stored in the database are ignored:
 *   - Bike: 1,000 per billing block
 *   - Car:  2,000 per billing block
 *   - Day parking: 1,000 flat, any vehicle
 * There are only bikes and cars. Any older record of another vehicle type is billed as a car.
 */
export const FIXED_RATES: Record<VehicleSize, number> = {
  motorcycle: 1000,
  small: 2000,
};
export const DAY_PARKING_FLAT = 1000;

/** Any vehicle parked longer than this many days is billed per 24 hours instead of per 12 hours. */
export const LONG_STAY_DAYS = 30;
export const LONG_STAY_BLOCK_HOURS = 24;

/** Copy of `cfg` with the fixed tariff and the 30-day / 24-hour long-stay rule applied. Safe on any stored rates. */
export function applyFixedRates(cfg: RateConfig): RateConfig {
  const out: RateConfig = JSON.parse(JSON.stringify(cfg));
  // only bike and car exist; anything else stored in the database (lorry, SUV ...) is dropped
  out.sizes = {
    motorcycle: { label: 'Bike', ratePerBlock: FIXED_RATES.motorcycle },
    small: { label: 'Car', ratePerBlock: FIXED_RATES.small },
  };
  out.bikeLongStayDays = LONG_STAY_DAYS;
  out.bikeLongStayBlockHours = LONG_STAY_BLOCK_HOURS;
  return out;
}

export const defaultRates = (): RateConfig => ({
  currency: 'UGX',
  blockHours: 12,
  graceMinutes: 10,
  overstayHours: DEFAULT_OVERSTAY_HOURS,
  bikeLongStayDays: LONG_STAY_DAYS,
  bikeLongStayBlockHours: LONG_STAY_BLOCK_HOURS,
  sizes: {
    motorcycle: { label: 'Bike', ratePerBlock: 1000 },
    small: { label: 'Car', ratePerBlock: 2000 },
  },
});

export interface Quote {
  minutes: number;
  blocks: number;
  ratePerBlock: number;
  amount: number;
  /** null when the amount can no longer grow (day parking) */
  nextIncreaseAt: string | null;
  longBlocks?: number; // how many of `blocks` are long-stay (24h) blocks
  parkingType: ParkingType;
}

/**
 * Billing rules
 *  - Day parking: one flat DAY_PARKING_FLAT, whatever the vehicle and however long.
 *  - Standard: first `graceMinutes` are free; every started block of `blockHours` (12h) is charged,
 *    but the next block only starts counting `overstayHours` (default 6h) AFTER the previous block ends,
 *    so a vehicle collected up to 18h after entry still pays 1x, up to 30h pays 2x, and so on.
 *  - Any vehicle parked longer than 30 days is then billed per 24 hours instead of per 12 hours.
 */
export function calculateFee(entryMs: number, exitMs: number, size: VehicleSize, rawCfg: RateConfig, parkingType: ParkingType = 'standard'): Quote {
  const minutes = Math.max(0, Math.ceil((exitMs - entryMs) / 60000));
  if (parkingType === 'day') {
    return { minutes, blocks: 1, ratePerBlock: DAY_PARKING_FLAT, amount: DAY_PARKING_FLAT, nextIncreaseAt: null, parkingType };
  }

  const cfg = applyFixedRates(rawCfg);
  const ratePerBlock = (cfg.sizes[size] ?? cfg.sizes.small).ratePerBlock; // older records of other vehicle types bill as a car
  const blockMin = cfg.blockHours * 60;
  const windowMin = Math.round((cfg.overstayHours ?? DEFAULT_OVERSTAY_HOURS) * 60);
  const longMin = LONG_STAY_BLOCK_HOURS * 60;
  const at = (m: number) => new Date(entryMs + m * 60000).toISOString();

  if (minutes <= cfg.graceMinutes) {
    return { minutes, blocks: 0, ratePerBlock, amount: 0, nextIncreaseAt: at(cfg.graceMinutes), parkingType };
  }

  // block k (k >= 2) starts being charged at (k-1)*block + window
  const stdBlocks = 1 + Math.max(0, Math.ceil((minutes - windowMin) / blockMin) - 1);

  const stdMax = Math.ceil((LONG_STAY_DAYS * 1440) / blockMin); // 12h blocks that cover the first 30 days
  const paidUntil = stdMax * blockMin;
  const blocksStd = Math.min(stdBlocks, stdMax);
  const longBlocks = minutes > paidUntil + windowMin ? Math.ceil((minutes - paidUntil - windowMin) / longMin) : 0;
  const blocks = blocksStd + longBlocks;
  const next = blocksStd >= stdMax ? paidUntil + windowMin + longBlocks * longMin : blocksStd * blockMin + windowMin;
  return { minutes, blocks, ratePerBlock, amount: blocks * ratePerBlock, nextIncreaseAt: at(next), longBlocks, parkingType };
}

/** A monthly car pays this much for every night (every started 24 hours). */
export const MONTHLY_NIGHT_RATE = 2000;

/**
 * The fee for a whole stay. Customers pay when they check in, so the first block is always due:
 * the free grace period no longer applies and a vehicle is never charged less than one block.
 *  - Monthly car: MONTHLY_NIGHT_RATE for every started 24 hours (night).
 *  - Day parking: flat fee.
 *  - Everything else: the normal block rules (calculateFee).
 */
export function stayFee(entryMs: number, endMs: number, size: VehicleSize, rawCfg: RateConfig, parkingType: ParkingType = 'standard', monthly = false): Quote {
  const end = Math.max(endMs, entryMs + 60_000);
  if (monthly && parkingType !== 'day') {
    const minutes = Math.ceil((end - entryMs) / 60000);
    const nights = Math.max(1, Math.ceil(minutes / 1440));
    return {
      minutes, blocks: nights, ratePerBlock: MONTHLY_NIGHT_RATE, amount: nights * MONTHLY_NIGHT_RATE,
      nextIncreaseAt: new Date(entryMs + nights * 1440 * 60000).toISOString(), parkingType,
    };
  }
  return calculateFee(entryMs, end, size, { ...rawCfg, graceMinutes: 0 }, parkingType);
}
