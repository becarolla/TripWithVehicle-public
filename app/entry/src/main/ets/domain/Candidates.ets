/**
 * 候选发现（M3）。
 *
 * 规则边界：
 * - 每辆可用车的 current / goal 与用户保存/本次确认的可停点是独立候选；
 * - 公共召回只把结果当作汽车停车设施，绝不据此推断电瓶车可停；
 * - 公共周边搜索固定 1000 米、limit 5、关键词“停车场”，半径由端口传输，
 *   Adapter 必须 auto_extend=0；
 * - 去重按 provider POI id 与物理位置（8 米容差），不按显示名；
 * - D 附近没有已确认的电瓶车停放点时，只输出一次确认请求，不伪造可停性。
 *
 * 本文件是纯规则 + 异步查询编排；不读存储、不依赖 UI。
 */

import {
  AppError,
  Coord,
  Hub,
  HubSource,
  Known,
  ParkingConfirmationRequest,
  ParkingEvidence,
  Place,
  PlaceRole,
  TripContext,
  Vehicle,
  VehicleKind,
  knownNumber,
  unknownNumber
} from './Models';
import { MapPort } from '../ports/MapPort';

export const PUBLIC_PARKING_RADIUS_M = 1000;
export const PUBLIC_PARKING_LIMIT = 5;
export const PUBLIC_PARKING_GLOBAL_LIMIT = 5;
export const PUBLIC_PARKING_KEYWORD = '停车场';
export const SEED_SAMPLE_INTERVAL_M = 800;
export const NEAR_D_RADIUS_M = 1000;
export const TRANSFER_RADIUS_M = 1000;
export const PHYSICAL_MATCH_TOLERANCE_M = 8;
export const MAX_SEED_ANCHORS = 12;
export const MAX_TRANSFER_PARKING_HUBS = 3;
export const FAR_DISTANCE_M = 9007199254740991;

export interface CandidateDiscovery {
  hubs: Hub[];
  places: Place[];
  /** 去重后按几何粗排选出的全局公共候选池，最多 PUBLIC_PARKING_GLOBAL_LIMIT 个。 */
  publicParkingPlaces: Place[];
  parkingConfirmation?: ParkingConfirmationRequest;
  truncated: boolean;
}

interface ParkingCandidate {
  place: Place;
  supports: VehicleKind[];
  source: HubSource;
  evidence: ParkingEvidence;
  detourScoreM: Known<number>;
}

export function coordKey(c: Coord): string {
  return c.lat.toFixed(6) + ',' + c.lng.toFixed(6) + ',' + c.system;
}

export function straightLineMeters(a: Coord, b: Coord): number {
  const earthRadiusM = 6371000;
  const dLat = (b.lat - a.lat) * Math.PI / 180;
  const dLng = (b.lng - a.lng) * Math.PI / 180;
  const lat1 = a.lat * Math.PI / 180;
  const lat2 = b.lat * Math.PI / 180;
  const sinLat = Math.sin(dLat / 2);
  const sinLng = Math.sin(dLng / 2);
  const h = sinLat * sinLat + Math.cos(lat1) * Math.cos(lat2) * sinLng * sinLng;
  const clamped = h > 1 ? 1 : h;
  return 2 * earthRadiusM * Math.asin(Math.sqrt(clamped));
}

export function distanceBetweenPlaces(a: Place, b: Place): number {
  const ac = a.coord;
  const bc = b.coord;
  if (ac === null || bc === null) {
    return FAR_DISTANCE_M;
  }
  return straightLineMeters(ac, bc);
}

export function samePhysicalLocation(a: Place, b: Place): boolean {
  if (a.placeId === b.placeId) {
    return true;
  }
  const ac = a.coord;
  const bc = b.coord;
  if (ac === null || bc === null || ac.system !== bc.system) {
    return false;
  }
  return straightLineMeters(ac, bc) <= PHYSICAL_MATCH_TOLERANCE_M;
}

export function coordOf(place: Place): Coord {
  const c = place.coord;
  if (c === null) {
    throw new AppError('E_INVALID_STATE', '地点缺少坐标: ' + place.placeId, false);
  }
  return c;
}

/**
 * 种子几何按 800 米采样。实现取折线顶点：每累计 800 米取当前顶点，
 * 并保留终点。没有种子几何时调用方不必调用本函数。
 */
export function sampleSeedEveryMeters(geometry: Coord[], intervalM: number): Coord[] {
  if (geometry.length === 0) {
    return [];
  }
  if (intervalM <= 0) {
    return geometry.slice();
  }
  const out: Coord[] = [geometry[0]];
  let accumulated = 0;
  for (let i = 1; i < geometry.length; i++) {
    accumulated += straightLineMeters(geometry[i - 1], geometry[i]);
    if (accumulated >= intervalM) {
      out.push(geometry[i]);
      accumulated = 0;
    }
  }
  const last = geometry[geometry.length - 1];
  const lastOut = out[out.length - 1];
  if (lastOut.lat !== last.lat || lastOut.lng !== last.lng || lastOut.system !== last.system) {
    out.push(last);
  }
  return out;
}

export function collectTripPlaces(trip: TripContext): Place[] {
  const places: Place[] = [trip.origin, trip.errand, trip.personGoal];
  const extra = trip.places;
  if (extra !== undefined) {
    for (const p of extra) {
      places.push(p);
    }
  }
  return places;
}

function ensureParkingRole(place: Place): Place {
  if (place.roles.includes('parking')) {
    return place;
  }
  const roles: PlaceRole[] = place.roles.slice();
  roles.push('parking');
  const result: Place = {
    placeId: place.placeId,
    label: place.label,
    coord: place.coord,
    roles: roles,
    origin: place.origin
  };
  if (place.address !== undefined) {
    result.address = place.address;
  }
  if (place.providerRef !== undefined) {
    result.providerRef = place.providerRef;
  }
  return result;
}

function mergePlace(a: Place, b: Place): Place {
  const roles: PlaceRole[] = a.roles.slice();
  for (const r of b.roles) {
    if (!roles.includes(r)) {
      roles.push(r);
    }
  }
  let origin: 'user' | 'provider' = a.origin;
  if (b.origin === 'user') {
    origin = 'user';
  }
  let coord: Coord | null = a.coord;
  if (coord === null && b.coord !== null) {
    coord = b.coord;
  }
  let address: string | undefined = a.address;
  if (address === undefined) {
    address = b.address;
  }
  let providerRef = a.providerRef;
  if (providerRef === undefined) {
    providerRef = b.providerRef;
  }
  const label = a.label.length > 0 ? a.label : b.label;
  const merged: Place = {
    placeId: a.placeId,
    label: label,
    coord: coord,
    roles: roles,
    origin: origin
  };
  if (address !== undefined) {
    merged.address = address;
  }
  if (providerRef !== undefined) {
    merged.providerRef = providerRef;
  }
  return merged;
}

/**
 * 只按 placeId 索引；不把不同 id 的同址地点强行合并，避免破坏地点身份。
 * 同址的 P/H 在构建 transfer hub 时按物理位置统一。
 */
export class PlaceIndex {
  private byId: Map<string, Place> = new Map();
  private placeList: Place[] = [];

  constructor(places: Place[]) {
    for (const p of places) {
      this.add(p);
    }
  }

  add(place: Place): Place {
    const existing = this.byId.get(place.placeId);
    if (existing !== undefined) {
      const merged = mergePlace(existing, place);
      this.byId.set(merged.placeId, merged);
      const idx = this.placeList.findIndex((p: Place) => p.placeId === merged.placeId);
      if (idx >= 0) {
        this.placeList[idx] = merged;
      } else {
        this.placeList.push(merged);
      }
      return merged;
    }
    this.byId.set(place.placeId, place);
    this.placeList.push(place);
    return place;
  }

  get(placeId: string): Place | undefined {
    return this.byId.get(placeId);
  }

  /** 不合并/改写地点记录；只判断规划与状态中的两条引用是否为同一物理位置。 */
  sameLocation(firstId: string, secondId: string): boolean {
    if (firstId === secondId) {
      return true;
    }
    const first = this.get(firstId);
    const second = this.get(secondId);
    return first !== undefined && second !== undefined && samePhysicalLocation(first, second);
  }

  require(placeId: string): Place {
    const p = this.byId.get(placeId);
    if (p === undefined) {
      throw new AppError('E_INVALID_STATE', '快照缺少地点记录: ' + placeId, false);
    }
    return p;
  }

  all(): Place[] {
    return this.placeList.slice();
  }
}

class PlaceDeduper {
  private byProvider: Map<string, boolean> = new Map();
  private seen: Place[] = [];

  add(place: Place): boolean {
    const ref = place.providerRef;
    if (ref !== undefined) {
      const key = ref.provider + '|' + ref.providerId;
      if (this.byProvider.has(key)) {
        return false;
      }
    }
    for (const existing of this.seen) {
      if (existing.placeId !== place.placeId && samePhysicalLocation(existing, place)) {
        return false;
      }
    }
    this.seen.push(place);
    if (ref !== undefined) {
      this.byProvider.set(ref.provider + '|' + ref.providerId, true);
    }
    return true;
  }
}

export function sourcePriority(source: HubSource): number {
  if (source === 'vehicle_current') {
    return 0;
  }
  if (source === 'vehicle_goal') {
    return 1;
  }
  if (source === 'user_parking') {
    return 2;
  }
  if (source === 'direct_parking') {
    return 3;
  }
  return 4;
}

export function parkingEvidencePriority(evidence: ParkingEvidence): number {
  if (evidence === 'vehicleCurrent') {
    return 0;
  }
  if (evidence === 'vehicleGoal') {
    return 1;
  }
  if (evidence === 'confirmedThisTrip') {
    return 2;
  }
  if (evidence === 'userSaved') {
    return 3;
  }
  if (evidence === 'providerVehicleType') {
    return 4;
  }
  return 5;
}

function compareKnownNumber(a: Known<number>, b: Known<number>): number {
  if (a.state === 'known' && b.state === 'known') {
    if (a.value === b.value) {
      return 0;
    }
    return a.value < b.value ? -1 : 1;
  }
  if (a.state === 'known') {
    return -1;
  }
  if (b.state === 'known') {
    return 1;
  }
  return 0;
}

function minKnown(a: Known<number>, b: Known<number>): Known<number> {
  if (a.state === 'known' && b.state === 'known') {
    return a.value <= b.value ? a : b;
  }
  if (a.state === 'known') {
    return a;
  }
  return b;
}

function sortedKinds(kinds: VehicleKind[]): string {
  const copy = kinds.slice();
  copy.sort();
  return copy.join('_');
}

function mergeKinds(a: VehicleKind[], b: VehicleKind[]): VehicleKind[] {
  const out = a.slice();
  for (const k of b) {
    if (!out.includes(k)) {
      out.push(k);
    }
  }
  return out;
}

class HubAccumulator {
  private hubs: Hub[] = [];
  private indexByKey: Map<string, number> = new Map();

  add(
    parkingPlaceId: string,
    vehicleAccessPlaceId: string,
    parkingSupports: VehicleKind[],
    vehicleAccessSupports: VehicleKind[],
    source: HubSource,
    evidence: ParkingEvidence,
    detourScoreM: Known<number>
  ): void {
    // evidence 进入 key：同一地点的“汽车设施”事实与“电瓶车当前位置”事实
    // 必须保留为不同 hub，不能因支持车型合并而互相冒充。
    const key = parkingPlaceId + '|' + vehicleAccessPlaceId + '|' +
      sortedKinds(parkingSupports) + '|' + sortedKinds(vehicleAccessSupports) + '|' + evidence;
    const existingIndex = this.indexByKey.get(key);
    if (existingIndex !== undefined) {
      const current = this.hubs[existingIndex];
      current.parkingSupports = mergeKinds(current.parkingSupports, parkingSupports);
      current.vehicleAccessSupports = mergeKinds(current.vehicleAccessSupports, vehicleAccessSupports);
      if (sourcePriority(source) < sourcePriority(current.source)) {
        current.source = source;
      }
      current.detourScoreM = minKnown(current.detourScoreM, detourScoreM);
      return;
    }
    const hubId = 'hub-' + (this.hubs.length + 1).toString();
    const hub: Hub = {
      hubId: hubId,
      parkingPlaceId: parkingPlaceId,
      vehicleAccessPlaceId: vehicleAccessPlaceId,
      parkingSupports: parkingSupports.slice(),
      vehicleAccessSupports: vehicleAccessSupports.slice(),
      source: source,
      parkingEvidence: evidence,
      detourScoreM: detourScoreM
    };
    this.hubs.push(hub);
    this.indexByKey.set(key, this.hubs.length - 1);
  }

  getHubs(): Hub[] {
    const copy = this.hubs.slice();
    copy.sort((a: Hub, b: Hub) => {
      const s = sourcePriority(a.source) - sourcePriority(b.source);
      if (s !== 0) {
        return s;
      }
      const e = parkingEvidencePriority(a.parkingEvidence) - parkingEvidencePriority(b.parkingEvidence);
      if (e !== 0) {
        return e;
      }
      return compareKnownNumber(a.detourScoreM, b.detourScoreM);
    });
    return copy;
  }
}

function activeVehiclesOf(trip: TripContext): Vehicle[] {
  return trip.vehicles.filter((v: Vehicle) => v.usableThisTrip);
}

function findVehicleById(trip: TripContext, vehicleId: string): Vehicle | undefined {
  for (const v of trip.vehicles) {
    if (v.vehicleId === vehicleId) {
      return v;
    }
  }
  return undefined;
}

function findActiveByKind(vehicles: Vehicle[], kind: VehicleKind): Vehicle | undefined {
  for (const v of vehicles) {
    if (v.kind === kind) {
      return v;
    }
  }
  return undefined;
}

function activeKinds(vehicles: Vehicle[]): VehicleKind[] {
  const out: VehicleKind[] = [];
  for (const v of vehicles) {
    if (!out.includes(v.kind)) {
      out.push(v.kind);
    }
  }
  return out;
}

function nearestAnchorDistance(place: Place, anchors: Coord[]): Known<number> {
  const c = place.coord;
  if (c === null) {
    return unknownNumber('候选无坐标');
  }
  if (anchors.length === 0) {
    return unknownNumber('无召回锚点');
  }
  let best = FAR_DISTANCE_M;
  for (const a of anchors) {
    const d = straightLineMeters(a, c);
    if (d < best) {
      best = d;
    }
  }
  return knownNumber(best);
}

function comparePlaceToAnchor(a: Place, b: Place, anchor: Coord): number {
  const ac = a.coord;
  const bc = b.coord;
  if (ac === null && bc === null) {
    return 0;
  }
  if (ac === null) {
    return 1;
  }
  if (bc === null) {
    return -1;
  }
  const ad = straightLineMeters(anchor, ac);
  const bd = straightLineMeters(anchor, bc);
  if (ad === bd) {
    return 0;
  }
  return ad < bd ? -1 : 1;
}

function comparePublicByAnchorDistance(a: Place, b: Place, anchors: Coord[]): number {
  const c = compareKnownNumber(
    nearestAnchorDistance(a, anchors),
    nearestAnchorDistance(b, anchors)
  );
  if (c !== 0) {
    return c;
  }
  return a.placeId < b.placeId ? -1 : (a.placeId > b.placeId ? 1 : 0);
}

function findBestPublicNear(publicPlaces: Place[], anchor: Place, radiusM: number): Place | undefined {
  let best: Place | undefined = undefined;
  let bestDistance = FAR_DISTANCE_M;
  for (const p of publicPlaces) {
    const d = distanceBetweenPlaces(p, anchor);
    if (d > radiusM) {
      continue;
    }
    if (best === undefined || d < bestDistance ||
      (d === bestDistance && p.placeId < best.placeId)) {
      best = p;
      bestDistance = d;
    }
  }
  return best;
}

/**
 * 去重后的公共候选全局按几何粗排取前 PUBLIC_PARKING_GLOBAL_LIMIT 个。
 * required 是 D 附近 DIRECT 基准停车与已知取车点（电瓶车 H）所需的转停车，
 * 先放入再补排名靠前者，保证不被公共池上限挤掉。已知 current/goal/用户停车
 * 不在此池中，由 CandidateFinder 独立保留。
 */
function selectGlobalPublicPlaces(
  publicPlaces: Place[],
  anchors: Coord[],
  required: Place[]
): Place[] {
  const selected: Place[] = [];
  const seen: Map<string, boolean> = new Map();
  for (const p of required) {
    if (!seen.has(p.placeId)) {
      seen.set(p.placeId, true);
      selected.push(p);
    }
  }
  const sorted = publicPlaces.slice();
  sorted.sort((a: Place, b: Place) => comparePublicByAnchorDistance(a, b, anchors));
  for (const p of sorted) {
    if (selected.length >= PUBLIC_PARKING_GLOBAL_LIMIT) {
      break;
    }
    if (seen.has(p.placeId)) {
      continue;
    }
    seen.set(p.placeId, true);
    selected.push(p);
  }
  return selected;
}

function compareParkingCandidates(a: ParkingCandidate, b: ParkingCandidate, anchor: Place): number {
  const ad = distanceBetweenPlaces(a.place, anchor);
  const bd = distanceBetweenPlaces(b.place, anchor);
  if (ad !== bd) {
    return ad < bd ? -1 : 1;
  }
  const ae = parkingEvidencePriority(a.evidence);
  const be = parkingEvidencePriority(b.evidence);
  if (ae !== be) {
    return ae - be;
  }
  return a.place.placeId < b.place.placeId ? -1 : (a.place.placeId > b.place.placeId ? 1 : 0);
}

/**
 * 候选发现器。只依赖 MapPort；不读档案、不读缓存、不写存储。
 */
export class CandidateFinder {
  private mapPort: MapPort;

  constructor(mapPort: MapPort) {
    this.mapPort = mapPort;
  }

  async discover(
    trip: TripContext,
    ebikeUsable: boolean,
    seedGeometry?: Coord[]
  ): Promise<CandidateDiscovery> {
    const activeVehicles = activeVehiclesOf(trip);
    const index = new PlaceIndex(collectTripPlaces(trip));
    const errand = index.require(trip.errand.placeId);
    const errandCoord = coordOf(errand);

    for (const v of trip.vehicles) {
      index.require(v.currentPlaceId);
      index.require(v.goalPlaceId);
    }
    for (const v of activeVehicles) {
      coordOf(index.require(v.currentPlaceId));
      coordOf(index.require(v.goalPlaceId));
    }

    const anchors: Coord[] = [];
    const anchorKeys: Map<string, boolean> = new Map();
    const addAnchor = (c: Coord): void => {
      const key = coordKey(c);
      if (!anchorKeys.has(key)) {
        anchorKeys.set(key, true);
        anchors.push(c);
      }
    };
    addAnchor(errandCoord);
    for (const v of activeVehicles) {
      addAnchor(coordOf(index.require(v.currentPlaceId)));
      addAnchor(coordOf(index.require(v.goalPlaceId)));
    }

    let truncated = false;
    if (seedGeometry !== undefined) {
      const sampled = sampleSeedEveryMeters(seedGeometry, SEED_SAMPLE_INTERVAL_M);
      let used = 0;
      for (const c of sampled) {
        if (used >= MAX_SEED_ANCHORS) {
          truncated = true;
          break;
        }
        addAnchor(c);
        used++;
      }
    }

    // 端口实现必须对这次周边请求发送 auto_extend=0（腾讯）；域层固定
    // 半径 1000、关键词“停车场”、每锚点 limit 5，不扩大搜索范围。
    const responses = await Promise.all(
      anchors.map((a: Coord) => this.mapPort.nearby(
        a,
        PUBLIC_PARKING_RADIUS_M,
        PUBLIC_PARKING_KEYWORD,
        PUBLIC_PARKING_LIMIT
      ))
    );

    const deduper = new PlaceDeduper();
    const publicById: Map<string, boolean> = new Map();
    const publicPlaces: Place[] = [];
    for (let i = 0; i < responses.length; i++) {
      const anchor = anchors[i];
      const raw = responses[i];
      if (raw.length > PUBLIC_PARKING_LIMIT) {
        truncated = true;
      }
      const sorted = raw.slice();
      sorted.sort((a: Place, b: Place) => comparePlaceToAnchor(a, b, anchor));
      const take = sorted.slice(0, PUBLIC_PARKING_LIMIT);
      for (const p of take) {
        if (p.coord === null) {
          continue;
        }
        const withRole = ensureParkingRole(p);
        if (!deduper.add(withRole)) {
          continue;
        }
        const canonical = index.add(withRole);
        if (!publicById.has(canonical.placeId)) {
          publicById.set(canonical.placeId, true);
          publicPlaces.push(canonical);
        }
      }
    }

    const activeCar = findActiveByKind(activeVehicles, 'car');
    const activeEbike = findActiveByKind(activeVehicles, 'ebike');

    // 公共候选全局前 5：每个锚点最多查询 5 条，去重后统一按几何粗排。
    // 先保留 D 附近 DIRECT 基准停车，以及有汽车+电瓶车时电瓶车 H 附近
    // CAR_BIKE 所需的转停车，再由排名靠前者补足；已知 current/goal/用户
    // 停车不在这个池里，独立保留。
    const requiredPublic: Place[] = [];
    const bestNearD = findBestPublicNear(publicPlaces, errand, NEAR_D_RADIUS_M);
    if (bestNearD !== undefined) {
      requiredPublic.push(bestNearD);
    }
    if (activeCar !== undefined && activeEbike !== undefined) {
      const ebikeH = index.require(activeEbike.currentPlaceId);
      const bestNearH = findBestPublicNear(publicPlaces, ebikeH, TRANSFER_RADIUS_M);
      if (bestNearH !== undefined) {
        requiredPublic.push(bestNearH);
      }
    }
    const selectedPublicPlaces = selectGlobalPublicPlaces(publicPlaces, anchors, requiredPublic);
    if (selectedPublicPlaces.length < publicPlaces.length) {
      truncated = true;
    }

    const parkingCandidates: ParkingCandidate[] = [];

    for (const p of selectedPublicPlaces) {
      parkingCandidates.push({
        place: p,
        supports: ['car'],
        source: 'public_poi',
        evidence: 'carFacilityOnly',
        detourScoreM: nearestAnchorDistance(p, anchors)
      });
    }

    for (const v of activeVehicles) {
      const current = index.require(v.currentPlaceId);
      parkingCandidates.push({
        place: current,
        supports: [v.kind],
        source: 'vehicle_current',
        evidence: 'vehicleCurrent',
        detourScoreM: knownNumber(0)
      });
      const goal = index.require(v.goalPlaceId);
      parkingCandidates.push({
        place: goal,
        supports: [v.kind],
        source: 'vehicle_goal',
        evidence: 'vehicleGoal',
        detourScoreM: knownNumber(0)
      });
    }

    const savedIds = trip.knownParkingPlaceIds;
    if (savedIds !== undefined) {
      const kinds = activeKinds(activeVehicles);
      for (const id of savedIds) {
        const p = index.get(id);
        if (p === undefined || kinds.length === 0) {
          continue;
        }
        parkingCandidates.push({
          place: p,
          supports: kinds.slice(),
          source: 'user_parking',
          evidence: 'userSaved',
          detourScoreM: knownNumber(0)
        });
      }
    }

    for (const conf of trip.parkingConfirmations) {
      const v = findVehicleById(trip, conf.vehicleId);
      if (v === undefined || !v.usableThisTrip) {
        continue;
      }
      const p = index.get(conf.placeId);
      if (p === undefined) {
        continue;
      }
      parkingCandidates.push({
        place: p,
        supports: [v.kind],
        source: 'user_parking',
        evidence: 'confirmedThisTrip',
        detourScoreM: knownNumber(0)
      });
    }

    const hubAccumulator = new HubAccumulator();

    for (const c of parkingCandidates) {
      hubAccumulator.add(
        c.place.placeId,
        c.place.placeId,
        c.supports,
        c.supports,
        c.source,
        c.evidence,
        c.detourScoreM
      );
    }

    if (ebikeUsable && activeCar !== undefined && activeEbike !== undefined) {
      const ebike = activeEbike;
      const h = index.require(ebike.currentPlaceId);
      const nearH = parkingCandidates.filter((c: ParkingCandidate) =>
        c.supports.includes('car') && distanceBetweenPlaces(c.place, h) <= TRANSFER_RADIUS_M
      );
      nearH.sort((a: ParkingCandidate, b: ParkingCandidate) => compareParkingCandidates(a, b, h));
      const take = nearH.slice(0, MAX_TRANSFER_PARKING_HUBS);
      for (const c of take) {
        let parkingId = c.place.placeId;
        if (samePhysicalLocation(c.place, h)) {
          // P/H 同物理位置可同 ID；用 H 的 id 建 transfer hub，避免零距离步行查询。
          parkingId = h.placeId;
        }
        hubAccumulator.add(
          parkingId,
          h.placeId,
          ['car'],
          ['ebike'],
          c.source,
          c.evidence,
          knownNumber(distanceBetweenPlaces(c.place, h))
        );
      }
    }

    const hubs = hubAccumulator.getHubs();

    let parkingConfirmation: ParkingConfirmationRequest | undefined = undefined;
    if (ebikeUsable && activeEbike !== undefined) {
      const ebike = activeEbike;
      let hasConfirmedEbikeParking = false;
      for (const hub of hubs) {
        if (!hub.parkingSupports.includes('ebike')) {
          continue;
        }
        if (hub.parkingEvidence === 'carFacilityOnly') {
          continue;
        }
        if (distanceBetweenPlaces(index.require(hub.parkingPlaceId), errand) <= NEAR_D_RADIUS_M) {
          hasConfirmedEbikeParking = true;
          break;
        }
      }
      if (!hasConfirmedEbikeParking) {
        const nearD = selectedPublicPlaces.filter((p: Place) =>
          distanceBetweenPlaces(p, errand) <= NEAR_D_RADIUS_M
        );
        nearD.sort((a: Place, b: Place) =>
          comparePlaceToAnchor(a, b, errandCoord)
        );
        const candidates = nearD.slice(0, PUBLIC_PARKING_LIMIT);
        const reason = candidates.length > 0
          ? 'D 附近没有已确认的电瓶车停放点；请确认以下停车设施是否可停电瓶车。'
          : 'D 附近没有已确认的电瓶车停放点；请指定一个可停电瓶车的位置。';
        parkingConfirmation = {
          vehicleId: ebike.vehicleId,
          nearPlaceId: errand.placeId,
          candidates: candidates,
          reason: reason
        };
      }
    }

    return {
      hubs: hubs,
      places: index.all(),
      publicParkingPlaces: selectedPublicPlaces,
      parkingConfirmation: parkingConfirmation,
      truncated: truncated
    };
  }
}
