/** Pure mapping of the SDK 26 public transit shapes; does not call HarmonyOS or a network. */
import { Point, Quantity, RouteQuote, RouteRequest, RouteSection, TransitLine } from './contracts';
import { add, maxKnown, samePlace } from './location';
import { endpointMatches } from './RouteEndpoints';

interface LatLng { latitude: number; longitude: number }
interface SdkPlace { location: LatLng; type: string; name?: string }
interface EntranceExit { location: LatLng; name: string }
interface Summary { duration: number; length: number; waitTime?: number }
interface Endpoint { place: SdkPlace; time?: number }
interface TransitEndpoint extends Endpoint { entrance?: EntranceExit; exit?: EntranceExit }
interface PedestrianSection {
  departure: Endpoint;
  arrival: Endpoint;
  travelSummary?: Summary;
}
interface TransitSection {
  departure: TransitEndpoint;
  arrival: TransitEndpoint;
  transport?: { mode: 'bus' | 'subway'; name?: string; headsign?: string };
  intermediateStops?: Array<{ departure: TransitEndpoint }>;
  travelSummary?: Summary;
}
export interface HuaweiTransitRoute {
  id: string;
  sections: Array<{ type: string; pedestrianSection?: PedestrianSection; transitSection?: TransitSection }>;
  busSortInfo?: { totalCost?: number; walkLength?: number; transferNum?: number };
}

/** A point registry supplies stable application IDs; they are not invented provider POI IDs. */
export type TransitPointResolver = (coordinate: LatLng, name: string,
  role: 'access' | 'station' | 'entrance' | 'exit') => Point;

function usableName(value?: string): string | undefined {
  const name = typeof value === 'string' ? value.trim() : '';
  const missing = /^(?:[-－—–]+|未知|不详|未提供|未提供站名|未知方向|方向未知|方向|开往|往|null|undefined|n\/a)$/i;
  return name && !missing.test(name) ? name : undefined;
}

// Some endpoint pairs omit both “站” suffixes. Keep hyphenated names and platform codes such as Saint-Lazare and T1-T2.
export function isTransitEndpointPair(text: string): boolean {
  return /[-—–－]{2,}|站\s*[-—–－]\s*.+站$|^[\u3400-\u9fff]+\s*[-—–－]\s*[\u3400-\u9fff]+$/.test(text);
}

/** Also works for saved lines where only the original provider label survives. */
export function transitDirection(line: TransitLine): string | undefined {
  const lineName = usableName(line.lineName);
  const sign = usableName(line.direction);
  const twoWay = /往返|双向|↔|⇄|⇆|<->/;
  if (sign && sign !== lineName && !twoWay.test(sign) && !isTransitEndpointPair(sign)) {
    const single = sign.match(/^[^<>←→]+(?:→|->)([^<>←→]+)$/);
    if (single) return usableName(single[1]);
    if (!/[<>←→]/.test(sign)) return sign;
  }
  // An endpoint pair such as “甲站－乙站” describes a line in either direction.
  const label = lineName?.match(/[（(]([^（）()]+)[）)]$/)?.[1].trim();
  if (!label || twoWay.test(label)) return undefined;
  const arrow = label.match(/^[^<>←→－—–-]+(?:→|->)([^<>←→－—–-]+)$/);
  if (arrow) return usableName(arrow[1]);
  if (/[<>←→－—–-]/.test(label)) return undefined;
  if (/^(?:内环|外环|顺时针|逆时针|上行|下行)$/.test(label)) return label;
  if (/^(?:开往|往)/.test(label) || label.endsWith('方向')) {
    return usableName(label.replace(/^(?:开往|往)\s*/, '').replace(/方向$/, ''));
  }
  return undefined;
}

export function normalizeHuaweiTransitRoute(raw: HuaweiTransitRoute, request: RouteRequest,
  queriedAtSec: number, resolve: TransitPointResolver): RouteQuote {
  if (request.mode !== 'transit') throw new Error('A transit response requires a transit request');
  const sections: RouteSection[] = [];
  const missing: string[] = [];
  const endpoint = (p: SdkPlace, station: boolean): Point => {
    const name = p.name?.trim();
    if (station && !name) missing.push('未提供上下车站名');
    const result = resolve(p.location, name || (station ? '未提供站名' : '未命名步行接驳点'), station ? 'station' : 'access');
    if (!station && samePlace(result, request.from)) return request.from;
    if (!station && samePlace(result, request.to)) return request.to;
    return result;
  };
  for (const section of raw.sections) {
    if (section.type === 'pedestrian' && section.pedestrianSection !== undefined) {
      const foot = section.pedestrianSection;
      sections.push({ mode: 'walk', from: endpoint(foot.departure.place, false),
        to: endpoint(foot.arrival.place, false), durationSec: foot.travelSummary?.duration ?? null,
        distanceM: foot.travelSummary?.length ?? null });
    } else if (section.type === 'transit' && section.transitSection !== undefined) {
      const ride = section.transitSection;
      const from = endpoint(ride.departure.place, true);
      const to = endpoint(ride.arrival.place, true);
      const transport = ride.transport;
      const lineName = usableName(transport?.name);
      if (!lineName) missing.push('未提供公共交通线路名');
      const transit: TransitLine = { mode: transport?.mode ?? 'other',
        lineName: lineName ?? '', direction: transport?.headsign,
        boarding: from, alighting: to };
      transit.direction = transitDirection(transit);
      if (ride.departure.entrance !== undefined) {
        const entrance = ride.departure.entrance;
        transit.entrance = resolve(entrance.location, entrance.name, 'entrance');
      }
      if (ride.arrival.exit !== undefined) {
        const exit = ride.arrival.exit;
        transit.exit = resolve(exit.location, exit.name, 'exit');
      }
      if (Array.isArray(ride.intermediateStops)) {
        transit.stopCount = ride.intermediateStops.length + 1;
        // Never skip an unnamed stop, borrow another service's stops or use the alighting station as a terminus.
        if (!transit.direction) {
          const first = ride.intermediateStops[0]?.departure?.place;
          const next = usableName(first?.name);
          if (next && first.type !== 'accessPoint' && next !== from.name && next !== to.name) transit.nextStopName = next;
        }
      }
      sections.push({ mode: 'transit', from, to, transit,
        durationSec: ride.travelSummary?.duration ?? null, distanceM: ride.travelSummary?.length ?? null });
    } else {
      missing.push('存在未解析的公共交通行程分段');
    }
  }
  const matches = endpointMatches(request.from, request.to, sections);
  for (const match of matches) {
    // Keep actual coordinates/IDs; only replace an empty access label for readable steps.
    if (match.matched.name === '未命名步行接驳点') match.matched.name = match.requested.name + '（地图匹配入口）';
  }
  let connected = sections.length > 0 && (samePlace(sections[0].from, request.from) || matches.some(m => m.side === 'from')) &&
    (samePlace(sections[sections.length - 1].to, request.to) || matches.some(m => m.side === 'to'));
  for (let i = 1; i < sections.length; i++) {
    if (!samePlace(sections[i - 1].to, sections[i].from)) connected = false;
  }
  if (!connected) missing.push('步行或换乘衔接未覆盖完整起终点');
  const rides = sections.filter(s => s.mode === 'transit');
  if (rides.length === 0) missing.push('公共交通响应中没有实际乘车分段');
  let distance: Quantity = 0;
  let walking: Quantity = 0;
  let walkRun: Quantity = 0;
  let longest: Quantity = 0;
  for (const section of sections) {
    distance = add(distance, section.distanceM);
    if (section.mode === 'walk') {
      walking = add(walking, section.distanceM);
      walkRun = add(walkRun, section.distanceM);
      longest = maxKnown(longest, walkRun);
    } else walkRun = 0;
  }
  return {
    id: raw.id, mode: 'transit', from: request.from, to: request.to,
    // SDK busSortInfo.totalCost is the parent total in seconds. Child travelSummary
    // excludes some pre/post operations; summing it is not a justified replacement.
    durationSec: raw.busSortInfo?.totalCost ?? null,
    distanceM: distance,
    walkingM: raw.busSortInfo?.walkLength ?? walking,
    longestWalkM: longest,
    transfers: raw.busSortInfo?.transferNum ?? Math.max(0, rides.length - 1),
    sections, detailComplete: missing.length === 0, missingDetails: missing,
    includesAccessEgress: connected, providerId: 'huaweimapkit', queriedAtSec,
    departureTimeSec: request.departureTimeSec, endpointMatches: matches
  };
}
