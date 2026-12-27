import { Point, Quantity, RouteQuote, RouteRequest, RouteSection } from './contracts';
import { add, samePlace } from './location';
import { endpointMatches } from './RouteEndpoints';

export interface HuaweiCoordinate { latitude: number; longitude: number }
export interface HuaweiRoadRoute {
  steps: Array<{ startLocation: HuaweiCoordinate; endLocation: HuaweiCoordinate;
    startAddress?: string; endAddress?: string; duration?: number; distance?: number; durationInTraffic?: number }>;
}

/** Keep cycling raw: only JourneyPlanner applies the approved ebike factor, once per movement. */
export function normalizeHuaweiRoadRoute(raw: HuaweiRoadRoute, request: RouteRequest,
  queriedAtSec: number, alternativeIndex: number): RouteQuote {
  if (request.mode === 'transit') throw new Error('道路转换器不能处理公共交通');
  const point = (coord: HuaweiCoordinate, name: string, endpoint: Point): Point => {
    const result: Point = { id: 'hw-road:' + coord.latitude + ':' + coord.longitude,
      name, lat: coord.latitude, lng: coord.longitude, system: 'GCJ02' };
    return samePlace(result, endpoint) ? endpoint : result;
  };
  const sections: RouteSection[] = raw.steps.map((step, i) => ({ mode: request.mode,
    from: point(step.startLocation, step.startAddress || '道路起点', i === 0 ? request.from : request.to),
    to: point(step.endLocation, step.endAddress || '道路终点', request.to),
    durationSec: step.duration ?? null, distanceM: step.distance ?? null }));
  const matches = endpointMatches(request.from, request.to, sections);
  const connected = sections.length > 0 && (samePlace(sections[0].from, request.from) || matches.some(m => m.side === 'from')) &&
    (samePlace(sections[sections.length - 1].to, request.to) || matches.some(m => m.side === 'to')) &&
    sections.every((section, i) => i === 0 || samePlace(sections[i - 1].to, section.from));
  let duration: Quantity = 0, distance: Quantity = 0;
  for (const section of sections) {
    duration = add(duration, section.durationSec);
    distance = add(distance, section.distanceM);
  }
  const walking = request.mode === 'walk' ? distance : 0;
  return { id: ['hw', request.mode, request.from.id, request.to.id, request.departureTimeSec ?? 'estimate', alternativeIndex].join('/'),
    mode: request.mode, from: request.from, to: request.to, durationSec: duration, distanceM: distance,
    walkingM: walking, longestWalkM: walking, transfers: 0, sections,
    detailComplete: connected, includesAccessEgress: connected,
    missingDetails: connected ? [] : ['道路返回的实际端点未完整覆盖请求位置，不能补造接驳距离'],
    providerId: 'huaweimapkit', queriedAtSec, departureTimeSec: request.departureTimeSec, endpointMatches: matches };
}
