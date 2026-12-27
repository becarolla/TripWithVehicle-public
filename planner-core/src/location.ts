import { Point, Quantity } from './contracts';

export function distanceM(a: Point, b: Point): number {
  const rad = Math.PI / 180;
  const x = Math.sin((b.lat - a.lat) * rad / 2);
  const y = Math.sin((b.lng - a.lng) * rad / 2);
  const h = x * x + Math.cos(a.lat * rad) * Math.cos(b.lat * rad) * y * y;
  return 6371000 * 2 * Math.asin(Math.sqrt(Math.min(1, Math.max(0, h))));
}

export function samePlace(a: Point, b: Point): boolean {
  return a.id === b.id || (a.system === b.system && distanceM(a, b) <= 8);
}

export function add(a: Quantity, b: Quantity): Quantity {
  return a === null || b === null ? null : a + b;
}

export function maxKnown(a: Quantity, b: Quantity): Quantity {
  return a === null || b === null ? null : Math.max(a, b);
}
