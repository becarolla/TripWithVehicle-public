import { Point, Quantity, RouteQuote } from './contracts';
import { endpointMatches } from './RouteEndpoints';

export function nonnegative(value: unknown): value is number {
  return typeof value === 'number' && Number.isFinite(value) && value >= 0;
}

export function quantity(value: unknown): value is Quantity {
  return value === null || nonnegative(value);
}

export function validPoint(p: Point): boolean {
  return !!p && typeof p.id === 'string' && !!p.id.trim() && typeof p.name === 'string' && !!p.name.trim() &&
    p.system === 'GCJ02' && Number.isFinite(p.lat) && Math.abs(p.lat) <= 90 &&
    Number.isFinite(p.lng) && Math.abs(p.lng) <= 180;
}

/** Never let a nested route occurrence move an existing place with the same ID. */
export function register(points: Map<string, Point>, p: Point): boolean {
  if (!validPoint(p)) return false;
  const known = points.get(p.id);
  if (known) return known.lat === p.lat && known.lng === p.lng;
  points.set(p.id, p);
  return true;
}

export function validQuote(quote: RouteQuote, points: Map<string, Point>): boolean {
  if (typeof quote.id !== 'string' || !quote.id || typeof quote.providerId !== 'string' || !quote.providerId ||
    !register(points, quote.from) || !register(points, quote.to) ||
    ![quote.durationSec, quote.distanceM, quote.walkingM, quote.longestWalkM, quote.transfers].every(quantity) ||
    (quote.transfers !== null && !Number.isInteger(quote.transfers)) ||
    !nonnegative(quote.queriedAtSec) ||
    (quote.departureTimeSec !== undefined && !nonnegative(quote.departureTimeSec)) ||
    !Array.isArray(quote.sections) || !quote.sections.length || quote.detailComplete !== true) return false;
  for (const section of quote.sections) {
    if (!register(points, section.from) || !register(points, section.to) ||
      !quantity(section.durationSec) || !quantity(section.distanceM)) return false;
    const line = section.transit;
    if (section.mode !== 'transit') {
      if (line !== undefined) return false;
      continue;
    }
    if (!line || !['bus', 'subway', 'rail', 'other'].includes(line.mode) ||
      typeof line.lineName !== 'string' || !line.lineName.trim() ||
      (line.direction !== undefined && typeof line.direction !== 'string') ||
      (line.nextStopName !== undefined && (typeof line.nextStopName !== 'string' || !line.nextStopName.trim())) ||
      !register(points, line.boarding) || !register(points, line.alighting) ||
      line.boarding.id !== section.from.id || line.alighting.id !== section.to.id ||
      line.boarding.name !== section.from.name || line.alighting.name !== section.to.name ||
      line.boarding.id === line.alighting.id ||
      (line.entrance !== undefined && !register(points, line.entrance)) ||
      (line.exit !== undefined && !register(points, line.exit)) ||
      (line.stopCount !== undefined && (!Number.isInteger(line.stopCount) || line.stopCount < 1))) return false;
  }
  // Endpoint offsets are provider evidence, not a license to widen co-location between actions.
  const matches = quote.endpointMatches ?? [];
  if (!Array.isArray(matches)) return false;
  const expected = endpointMatches(quote.from, quote.to, quote.sections);
  if (matches.length !== expected.length || (matches.length > 0 && quote.providerId !== 'huaweimapkit')) return false;
  return expected.every(pair => matches.some(m =>
    m.side === pair.side && m.source === pair.source && nonnegative(m.offsetM) &&
    Math.abs(m.offsetM - pair.offsetM) < 0.000001 &&
    m.requested.id === pair.requested.id && m.matched.id === pair.matched.id &&
    register(points, m.requested) && register(points, m.matched)));
}
