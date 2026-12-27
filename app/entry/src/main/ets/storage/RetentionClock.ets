import { systemDateTime } from '@kit.BasicServicesKit';
import { DataLifetime, Place } from '../domain/Models';

export const LIMIT_MS = 30 * 24 * 60 * 60 * 1000;
export const EXPIRED = '地点或路线已失效，请重新核对。仍可到“找车与恢复”查看可用记录。';

export function deadline(value: DataLifetime, now: number): number {
  const start = value.acquiredAtMs;
  if (!Number.isSafeInteger(now) || start === undefined || !Number.isSafeInteger(start) || start <= 0 || start > now) return 0;
  const end = Math.min(start + LIMIT_MS, value.expiresAtMs ?? start + LIMIT_MS);
  return Number.isSafeInteger(end) && end > now ? end : 0;
}

export function stamp(value: DataLifetime, acquired: number, expires?: number): void {
  value.acquiredAtMs = Math.min(acquired, value.acquiredAtMs ?? acquired);
  value.expiresAtMs = Math.min(value.acquiredAtMs + LIMIT_MS, value.expiresAtMs ?? Infinity, expires ?? Infinity);
}

export function savedPlaceDeadline(place: Place, now: number): number {
  // Older search suggestions were stamped on adoption. Only a direct site result has a usable clock.
  if (place.acquiredAtMs === undefined && place.providerRef?.provider === 'huaweimapkit' &&
    place.placeId.startsWith('p-hw-') && !place.providerRef.sessionId) {
    place.source = 'map';
    stamp(place, place.providerRef.queriedAtSec * 1000);
  }
  return place.source ? deadline(place, now) : 0;
}

let foreground = true;
let epoch = 0;
let timer: number | undefined;
let persistedEnd = Infinity;
let transientEnd = Infinity;
let runSweep: (() => Promise<void>) | undefined;
let previousWall = Date.now();
let previousUptime = uptime();
let rollback = false;
const listeners = new Set<() => void>();

function uptime(): number {
  try { return systemDateTime.getUptime(systemDateTime.TimeType.STARTUP); } catch (_) { return 0; }
}

export function clockUncertain(now: number): boolean {
  const current = uptime();
  if (now < previousWall || (current >= previousUptime && now - previousWall + 2000 < current - previousUptime)) rollback = true;
  previousWall = now;
  previousUptime = current;
  return rollback;
}
export function acknowledgeClockReset(): void { rollback = false; }
export function dataEpoch(): number { return epoch; }
export function inForeground(): boolean { return foreground; }

export function invalidateData(): void {
  epoch++;
  transientEnd = Infinity;
  notifyPages();
}
function notifyPages(): void {
  for (const listener of Array.from(listeners)) {
    try { listener(); } catch (_) { /* A page may have left the stack. */ }
  }
}
export function listenForExpiry(listener: () => void): () => void {
  listeners.add(listener);
  return (): void => { listeners.delete(listener); };
}
export function appVisibility(visible: boolean, sweep: () => Promise<void>): void {
  foreground = visible;
  runSweep = sweep;
  notice();
}
function notice(): void {
  notifyPages();
  if (runSweep) runSweep().catch(() => { /* Each read independently blocks unsafe access. */ });
}
function schedule(): void {
  if (timer !== undefined) clearTimeout(timer);
  if (!runSweep) return;
  const end = Math.min(persistedEnd, transientEnd);
  if (!Number.isFinite(end)) return;
  // Also check clock changes while a user leaves a current route open.
  timer = setTimeout(() => {
    const now = Date.now();
    if (now >= end || clockUncertain(now)) {
      invalidateData();
      if (runSweep) runSweep().catch(() => { /* The next access must retry before returning data. */ });
    } else schedule();
  }, Math.max(0, Math.min(end - Date.now(), 30000)));
}
export function watchStored(end: number): void {
  persistedEnd = end;
  schedule();
}
export function watchTemporary(value: DataLifetime): void {
  const end = deadline(value, Date.now());
  if (!end) throw new Error(EXPIRED);
  transientEnd = Math.min(transientEnd, end);
  schedule();
}
