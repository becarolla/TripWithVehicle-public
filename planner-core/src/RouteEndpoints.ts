import { EndpointMatch, Point, RouteQuote, RouteSection } from './contracts';
import { distanceM, samePlace } from './location';

/** POI pins and provider road/access coordinates are different representations of a place.
 * This cap is solely a provider endpoint-matching policy, never a vehicle/parking co-location rule.
 * Offsets are retained as straight-line metadata, never invented walking distance or duration.
 */
export const MAX_PROVIDER_ENDPOINT_OFFSET_M = 100;
export function endpointMatches(from: Point, to: Point, sections: RouteSection[]): EndpointMatch[] {
  if (sections.length === 0) return [];
  const pairs: Array<{ side: 'from' | 'to'; requested: Point; matched: Point }> = [
    { side: 'from', requested: from, matched: sections[0].from },
    { side: 'to', requested: to, matched: sections[sections.length - 1].to }
  ];
  const result: EndpointMatch[] = [];
  for (const pair of pairs) {
    const offsetM = distanceM(pair.requested, pair.matched);
    if (!samePlace(pair.requested, pair.matched) && offsetM <= MAX_PROVIDER_ENDPOINT_OFFSET_M) {
      result.push({ ...pair, offsetM, source: 'huawei-route-endpoint' });
    }
  }
  return result;
}
export function coversRouteEndpoint(quote: RouteQuote, side: 'from' | 'to', point: Point): boolean {
  if (quote.sections.length === 0) return false;
  const endpoint = side === 'from' ? quote.sections[0].from : quote.sections[quote.sections.length - 1].to;
  if (samePlace(endpoint, point)) return true;
  return quote.providerId === 'huaweimapkit' && (quote.endpointMatches ?? []).some(match =>
    match.side === side && match.source === 'huawei-route-endpoint' &&
    match.requested.id === point.id && samePlace(match.matched, endpoint) &&
    distanceM(match.requested, match.matched) <= MAX_PROVIDER_ENDPOINT_OFFSET_M);
}
