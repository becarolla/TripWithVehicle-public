/**
 * 规划编排（M4）。
 *
 * 纯规则与异步查询分离：
 * - 本文件负责编排：读取本次会话的 MapPort 能力、候选发现、批量算路、
 *   把三模板前缀 × 收尾全排列装配成完整动作序列；
 * - 状态合法性由 State.ets 的纯模拟校验；
 * - 指标/比较/建议由 Metrics.ets 的纯函数完成；
 * - MapPort 由调用方注入，领域层不持有网络实现、不读存储。
 *
 * 模板：
 * - DIRECT：主要出发车 → D 附近 P_D → walk D → errand → walk P_D → 取车 →
 *   drive/ebike 到该车 goal → 人去 E；
 * - CONNECT：主要出发车停在候选 H → walk/transit 去 D → errand →
 *   收尾（取回并送还尚未归位的车）→ 人去 E；
 * - CAR_BIKE：汽车到 P → walk 到电瓶车当前位置 H → ebike 到 D 附近 P_D →
 *   errand → 收尾（两车全排列）。
 *
 * 收尾只处理办事后 state 里 current != goal 的可用车；已在 goal 的车不再取。
 * 每次车移动前若人车不同址，先安排 walk/transit 接驳；从停放状态再次
 * drive/ebike 必须写 pickup，即使人车同处（例如 D 停车后回程）。
 * postErrandRetrievals 只统计办事后带接驳到车旁的 pickup，同处直接取计 0。
 * current==goal 不禁用前缀；同一物理位置的记录之间跳过移动，CONNECT 因此可
 * 合法退化为纯步行/公交接驳，不称“已换车/先送车”。
 */

import {
  Action,
  AppError,
  Coord,
  EBIKE_ESTIMATE_FACTOR,
  EBIKE_ESTIMATE_POLICY,
  Hub,
  LegEstimateSummary,
  Metrics,
  Place,
  Plan,
  PlanEstimate,
  PlanSet,
  ProviderCapabilities,
  RouteLeg,
  TravelMode,
  TripContext,
  Vehicle,
  VehicleKind,
  asAppError,
  knownNumber,
  unknownNumber
} from './Models';
import {
  CandidateFinder,
  NEAR_D_RADIUS_M,
  PlaceIndex,
  TRANSFER_RADIUS_M,
  collectTripPlaces,
  coordOf,
  distanceBetweenPlaces,
  parkingEvidencePriority,
  straightLineMeters
} from './Candidates';
import {
  SimulationResult,
  actionSequenceKey,
  simulatePlanActions
} from './State';
import {
  PlanExplanation,
  aggregateMetrics,
  buildSuggestions,
  compareMetricsQuality,
  explainPlans,
  reasonAgainstBase,
  reasonForBase,
  selectBasePlan,
  templatePriority
} from './Metrics';
import { MapPort, RouteLegRequest } from '../ports/MapPort';

const MAX_DIRECT_HUBS = 3;
const MAX_TRANSFER_HUBS = 3;
const MAX_CAR_BIKE_D_PARKING_HUBS = 1;

/** 调试构建的内部诊断开关；正式交付前为 false（当前已关闭，无对外入口）。 */
const DIAG_ENABLED = false;

export interface PlanDiagnostics {
  providerId: string;
  originEqCarCurrent: boolean;
  carGoalEqCarCurrent: boolean;
  goalEqCarCurrent: boolean;
  goalEqOrigin: boolean;
  originGoalM: number;
  carCurrentToErrandM: number;
  hToErrandM: number;
  hEqualsD: boolean;
  hubs: number;
  transferHubs: number;
  ebikeParkingNearD: number;
  draftsDirect: number;
  draftsConnect: number;
  draftsCarBike: number;
  resolvedDirect: number;
  unresolvedDirect: number;
  simulatedOutDirect: number;
  dedupDroppedDirect: number;
  resolvedCarBike: number;
  unresolvedCarBike: number;
  simulatedOutCarBike: number;
  dedupDroppedCarBike: number;
  modeRequested: string;
  modeOk: string;
  modeFailed: string;
  failCodes: string;
  candidates: string;
  primaryKind: string;
  ebikePlans: number;
  ebikeKnownDurationLegs: number;
  ebikeRequestsOk: number;
  ebikeRequestsFail: number;
  ebikeFailCodes: string;
}

function bumpCount(map: Map<string, number>, key: string): void {
  const n = map.get(key);
  map.set(key, n === undefined ? 1 : n + 1);
}

function countOf(map: Map<string, number>, key: string): number {
  const n = map.get(key);
  return n === undefined ? 0 : n;
}

function mapText(map: Map<string, number>): string {
  const parts: string[] = [];
  map.forEach((value: number, key: string) => {
    parts.push(key + '=' + value.toString());
  });
  parts.sort();
  return parts.join(',');
}

export interface PlanOptions {
  /** 可选种子几何；缺省时候选退化到 D 与车辆点周边。 */
  seedGeometry?: Coord[];
  /** 可选注入当前时刻，便于确定性自审；缺省用系统时间。 */
  nowSec?: number;
}

interface MoveIntent {
  key: string;
  request: RouteLegRequest;
}

type DraftStepKind = 'personLink' | 'vehicleMove' | 'pickup' | 'park' | 'errand';

interface DraftStep {
  kind: DraftStepKind;
  fromPlaceId?: string;
  toPlaceId?: string;
  vehicleId?: string;
  placeId?: string;
  walk?: MoveIntent;
  transit?: MoveIntent;
  move?: MoveIntent;
}

interface DraftPlan {
  template: 'DIRECT' | 'CONNECT' | 'CAR_BIKE';
  hubId?: string;
  steps: DraftStep[];
}

interface ResolvedDraft {
  actions: Action[];
  legs: RouteLeg[];
}

interface BuiltPlan {
  template: 'DIRECT' | 'CONNECT' | 'CAR_BIKE';
  hubId?: string;
  actions: Action[];
  legs: RouteLeg[];
  metrics: Metrics;
  simulation: SimulationResult;
  sequenceKey: string;
}

export function routeRequestKey(req: RouteLegRequest): string {
  const vehicle = req.vehicleId === undefined ? '' : req.vehicleId;
  let departBucket = -1;
  if (req.departAtSec !== undefined) {
    departBucket = Math.floor(req.departAtSec / 300) * 300;
  }
  return [
    req.fromPlaceId,
    req.toPlaceId,
    req.from.lat.toFixed(6),
    req.from.lng.toFixed(6),
    req.from.system,
    req.to.lat.toFixed(6),
    req.to.lng.toFixed(6),
    req.to.system,
    req.mode,
    vehicle,
    departBucket.toString()
  ].join('|');
}

function legMatchesRequest(leg: RouteLeg, req: RouteLegRequest): boolean {
  return leg.fromPlaceId === req.fromPlaceId &&
    leg.toPlaceId === req.toPlaceId &&
    leg.mode === req.mode;
}

function legDurationSec(leg: RouteLeg): number | undefined {
  const d = leg.durationSec;
  if (d !== undefined && d.state === 'known') {
    return d.value;
  }
  return undefined;
}

/**
 * 同一规划会话内的有向算路会话。按 from/to/坐标系/mode/vehicle/出发时间档
 * 去重；各路段独立记录结果，失败的路段不会使已完成的请求整批重发。无持久缓存。
 */
class RouteQuerySession {
  private mapPort: MapPort;
  private cache: Map<string, RouteLeg> = new Map();
  private inFlight: Map<string, Promise<RouteLeg>> = new Map();
  private errors: Map<string, AppError> = new Map();
  private requested: Map<string, number> = new Map();
  private succeeded: Map<string, number> = new Map();
  private failed: Map<string, number> = new Map();
  private failCodes: string[] = [];

  constructor(mapPort: MapPort) {
    this.mapPort = mapPort;
  }

  async prefetch(reqs: RouteLegRequest[]): Promise<void> {
    const unique: Map<string, RouteLegRequest> = new Map();
    for (const req of reqs) {
      const key = routeRequestKey(req);
      if (this.cache.has(key) || this.errors.has(key) || unique.has(key)) {
        continue;
      }
      unique.set(key, req);
    }
    if (unique.size === 0) {
      return;
    }

    const batch: RouteLegRequest[] = [];
    for (const key of unique.keys()) {
      const req = unique.get(key);
      if (req !== undefined) {
        batch.push(req);
      }
    }

    for (let offset = 0; offset < batch.length; offset += 3) {
      await Promise.all(batch.slice(offset, offset + 3).map(async (req: RouteLegRequest) => {
        const key = routeRequestKey(req);
        try {
          await this.get(req);
        } catch (e) {
          this.errors.set(key, e instanceof Error
            ? asAppError(e)
            : new AppError('E_PROVIDER_UNAVAILABLE', '算路失败', true));
        }
      }));
    }
  }

  async get(req: RouteLegRequest): Promise<RouteLeg> {
    const key = routeRequestKey(req);
    const cached = this.cache.get(key);
    if (cached !== undefined) {
      return cached;
    }
    const err = this.errors.get(key);
    if (err !== undefined) {
      throw err;
    }
    const pending = this.inFlight.get(key);
    if (pending !== undefined) {
      return pending;
    }
    const promise = this.fetchOne(req);
    this.inFlight.set(key, promise);
    try {
      const leg = await promise;
      this.cache.set(key, leg);
      return leg;
    } finally {
      this.inFlight.delete(key);
    }
  }

  getCached(key: string): RouteLeg | undefined {
    return this.cache.get(key);
  }

  firstError(): AppError | undefined {
    for (const e of this.errors.values()) {
      return e;
    }
    return undefined;
  }

  private async fetchOne(req: RouteLegRequest): Promise<RouteLeg> {
    bumpCount(this.requested, req.mode);
    try {
      const legs = await this.mapPort.routeLegs([req]);
      for (const leg of legs) {
        if (legMatchesRequest(leg, req)) {
          bumpCount(this.succeeded, req.mode);
          return leg;
        }
      }
      throw new AppError('E_DATA_UNAVAILABLE', '算路无结果', true);
    } catch (e) {
      const err: AppError = e instanceof AppError ? e : asAppError(e as Error);
      // 只记录业务错误码，不带原始 message。
      this.failCodes.push(req.mode + ':' + err.code);
      bumpCount(this.failed, req.mode);
      throw err;
    }
  }

  modeStats(): string[] {
    return [
      mapText(this.requested),
      mapText(this.succeeded),
      mapText(this.failed),
      this.failCodes.join('|')
    ];
  }

  ebikeStats(): string[] {
    const codes: string[] = [];
    for (const code of this.failCodes) {
      if (code.startsWith('ebike:')) {
        codes.push(code);
      }
    }
    return [
      countOf(this.succeeded, 'ebike').toString(),
      countOf(this.failed, 'ebike').toString(),
      codes.join('|')
    ];
  }
}

function isEbikeCapable(caps: ProviderCapabilities): boolean {
  const c = caps.byCapability.ebike;
  if (c === undefined) {
    return false;
  }
  if (c.support !== 'supported') {
    return false;
  }
  if (c.availability === 'notActivated') {
    return false;
  }
  return true;
}

function hasActiveEbike(trip: TripContext): boolean {
  for (const v of trip.vehicles) {
    if (v.usableThisTrip && v.kind === 'ebike') {
      return true;
    }
  }
  return false;
}

function activeVehiclesOf(trip: TripContext): Vehicle[] {
  return trip.vehicles.filter((v: Vehicle) => v.usableThisTrip);
}

function findVehicleById(trip: TripContext, vehicleId: string): Vehicle {
  for (const v of trip.vehicles) {
    if (v.vehicleId === vehicleId) {
      return v;
    }
  }
  throw new AppError('E_INVALID_STATE', '车辆不存在: ' + vehicleId, false);
}

function findActiveByKind(vehicles: Vehicle[], kind: VehicleKind): Vehicle | undefined {
  for (const v of vehicles) {
    if (v.kind === kind) {
      return v;
    }
  }
  return undefined;
}

function selectPrimaryVehicle(trip: TripContext, activeVehicles: Vehicle[]): Vehicle {
  const primaryId = trip.primaryVehicleId;
  if (primaryId !== undefined) {
    const v = findVehicleById(trip, primaryId);
    if (!v.usableThisTrip) {
      throw new AppError('E_INVALID_STATE', '主车本次不可用: ' + primaryId, false);
    }
    return v;
  }
  const car = findActiveByKind(activeVehicles, 'car');
  if (car !== undefined) {
    return car;
  }
  const ebike = findActiveByKind(activeVehicles, 'ebike');
  if (ebike !== undefined) {
    return ebike;
  }
  throw new AppError('E_INVALID_STATE', '没有可用车辆', false);
}

function initialVehiclePlaces(trip: TripContext, index: PlaceIndex): Map<string, string> {
  const map: Map<string, string> = new Map();
  for (const v of trip.vehicles) {
    map.set(v.vehicleId, index.require(v.currentPlaceId).placeId);
  }
  return map;
}

function makeMoveIntent(
  mode: TravelMode,
  from: Place,
  to: Place,
  vehicleId: string | undefined,
  departAtSec: number
): MoveIntent {
  const request: RouteLegRequest = {
    fromPlaceId: from.placeId,
    toPlaceId: to.placeId,
    from: coordOf(from),
    to: coordOf(to),
    mode: mode,
    departAtSec: departAtSec
  };
  if (vehicleId !== undefined) {
    request.vehicleId = vehicleId;
  }
  return { key: routeRequestKey(request), request: request };
}

function pushPersonLink(
  steps: DraftStep[],
  index: PlaceIndex,
  fromPlaceId: string,
  toPlaceId: string,
  departAtSec: number,
  allowTransit: boolean
): boolean {
  if (index.sameLocation(fromPlaceId, toPlaceId)) {
    return false;
  }
  const from = index.require(fromPlaceId);
  const to = index.require(toPlaceId);
  const walk = makeMoveIntent('walk', from, to, undefined, departAtSec);
  const step: DraftStep = {
    kind: 'personLink',
    fromPlaceId: from.placeId,
    toPlaceId: to.placeId,
    walk: walk
  };
  if (allowTransit) {
    step.transit = makeMoveIntent('transit', from, to, undefined, departAtSec);
  }
  steps.push(step);
  return true;
}

function pushVehicleBlock(
  steps: DraftStep[],
  index: PlaceIndex,
  vehicle: Vehicle,
  fromPlaceId: string,
  toPlaceId: string,
  departAtSec: number
): boolean {
  if (index.sameLocation(fromPlaceId, toPlaceId)) {
    return false;
  }
  const from = index.require(fromPlaceId);
  const to = index.require(toPlaceId);
  // 从停放状态再次 drive/ebike 必须写 pickup，即使人车仍在同一地点
  // （例如办事点 D 停车后回程）。postErrandRetrievals 另行只计折返回取。
  steps.push({
    kind: 'pickup',
    vehicleId: vehicle.vehicleId,
    placeId: from.placeId
  });
  const mode: TravelMode = vehicle.kind === 'car' ? 'drive' : 'ebike';
  steps.push({
    kind: 'vehicleMove',
    vehicleId: vehicle.vehicleId,
    fromPlaceId: from.placeId,
    toPlaceId: to.placeId,
    move: makeMoveIntent(mode, from, to, vehicle.vehicleId, departAtSec)
  });
  steps.push({
    kind: 'park',
    vehicleId: vehicle.vehicleId,
    placeId: to.placeId
  });
  return true;
}

function finishOrders(vehicles: Vehicle[]): string[][] {
  const ids: string[] = [];
  for (const v of vehicles) {
    ids.push(v.vehicleId);
  }
  if (ids.length === 0) {
    const empty: string[] = [];
    return [empty];
  }
  if (ids.length === 1) {
    return [[ids[0]]];
  }
  if (ids.length === 2) {
    return [[ids[0], ids[1]], [ids[1], ids[0]]];
  }
  throw new AppError('E_INVALID_STATE', '收尾车辆超过两辆', false);
}

function appendFinishVariants(
  drafts: DraftPlan[],
  template: 'DIRECT' | 'CONNECT' | 'CAR_BIKE',
  hubId: string | undefined,
  prefix: DraftStep[],
  placesAfterPrefix: Map<string, string>,
  departAtSec: number,
  trip: TripContext,
  index: PlaceIndex,
  activeVehicles: Vehicle[]
): void {
  const unreturned: Vehicle[] = [];
  for (const v of activeVehicles) {
    const at = placesAfterPrefix.get(v.vehicleId);
    const goal = index.require(v.goalPlaceId).placeId;
    if (at !== undefined && !index.sameLocation(at, goal)) {
      unreturned.push(v);
    }
  }
  const orders = finishOrders(unreturned);
  for (const order of orders) {
    const steps = prefix.slice();
    let personAt = trip.errand.placeId;
    for (const vehicleId of order) {
      const v = findVehicleById(trip, vehicleId);
      const from = placesAfterPrefix.get(vehicleId);
      if (from === undefined) {
        continue;
      }
      // 去程已限定步行的停车/换车接驳，回程沿同一段取车也必须步行。
      const walkBack = prefix.some((step: DraftStep) =>
        step.kind === 'personLink' && step.fromPlaceId === from &&
        step.toPlaceId === personAt && step.transit === undefined);
      pushPersonLink(steps, index, personAt, from, departAtSec, !walkBack);
      const goal = index.require(v.goalPlaceId).placeId;
      pushVehicleBlock(steps, index, v, from, goal, departAtSec);
      personAt = goal;
    }
    pushPersonLink(steps, index, personAt, trip.personGoal.placeId, departAtSec, true);
    const draft: DraftPlan = {
      template: template,
      steps: steps
    };
    if (hubId !== undefined) {
      draft.hubId = hubId;
    }
    drafts.push(draft);
  }
}

function firstNonPublicHub(sorted: Hub[]): Hub | undefined {
  for (const hub of sorted) {
    if (hub.parkingEvidence !== 'carFacilityOnly') {
      return hub;
    }
  }
  return undefined;
}

function selectParkingHubsNearD(
  hubs: Hub[],
  kind: VehicleKind,
  errand: Place,
  index: PlaceIndex,
  limit: number
): Hub[] {
  const filtered: Hub[] = [];
  for (const hub of hubs) {
    if (!hub.parkingSupports.includes(kind)) {
      continue;
    }
    if (kind === 'ebike' && hub.parkingEvidence === 'carFacilityOnly') {
      // 汽车停车 POI 不得冒充电瓶车可停。
      continue;
    }
    const p = index.get(hub.parkingPlaceId);
    if (p === undefined) {
      continue;
    }
    if (distanceBetweenPlaces(p, errand) > NEAR_D_RADIUS_M) {
      continue;
    }
    filtered.push(hub);
  }
  filtered.sort((a: Hub, b: Hub) => {
    const ad = distanceBetweenPlaces(index.require(a.parkingPlaceId), errand);
    const bd = distanceBetweenPlaces(index.require(b.parkingPlaceId), errand);
    if (ad !== bd) {
      return ad < bd ? -1 : 1;
    }
    const ae = parkingEvidencePriority(a.parkingEvidence);
    const be = parkingEvidencePriority(b.parkingEvidence);
    if (ae !== be) {
      return ae - be;
    }
    return a.hubId < b.hubId ? -1 : (a.hubId > b.hubId ? 1 : 0);
  });
  const byPlace: Map<string, boolean> = new Map();
  const out: Hub[] = [];
  // 已知 current/goal/用户保存/本次确认的停车保留一个代表位，避免被公共
  // hub 或距离排序全部挤出；其余名额按距离/证据补足。
  const reserved = firstNonPublicHub(filtered);
  if (reserved !== undefined) {
    byPlace.set(reserved.parkingPlaceId, true);
    out.push(reserved);
  }
  for (const hub of filtered) {
    if (out.length >= limit) {
      break;
    }
    if (byPlace.has(hub.parkingPlaceId)) {
      continue;
    }
    byPlace.set(hub.parkingPlaceId, true);
    out.push(hub);
  }
  return out;
}

function selectTransferHubs(
  hubs: Hub[],
  ebike: Vehicle,
  index: PlaceIndex,
  limit: number
): Hub[] {
  const h = index.require(ebike.currentPlaceId);
  const filtered: Hub[] = [];
  for (const hub of hubs) {
    if (!hub.parkingSupports.includes('car')) {
      continue;
    }
    if (!hub.vehicleAccessSupports.includes('ebike')) {
      continue;
    }
    if (hub.vehicleAccessPlaceId !== h.placeId) {
      continue;
    }
    const p = index.require(hub.parkingPlaceId);
    if (distanceBetweenPlaces(p, h) > TRANSFER_RADIUS_M) {
      continue;
    }
    filtered.push(hub);
  }
  filtered.sort((a: Hub, b: Hub) => {
    const ad = distanceBetweenPlaces(index.require(a.parkingPlaceId), h);
    const bd = distanceBetweenPlaces(index.require(b.parkingPlaceId), h);
    if (ad !== bd) {
      return ad < bd ? -1 : 1;
    }
    const ae = parkingEvidencePriority(a.parkingEvidence);
    const be = parkingEvidencePriority(b.parkingEvidence);
    if (ae !== be) {
      return ae - be;
    }
    return a.hubId < b.hubId ? -1 : (a.hubId > b.hubId ? 1 : 0);
  });
  const byPlace: Map<string, boolean> = new Map();
  const out: Hub[] = [];
  // 已知取车点所需转停车（如学校停车场）保留一个代表位，不被公共池挤掉。
  const reserved = firstNonPublicHub(filtered);
  if (reserved !== undefined) {
    byPlace.set(reserved.parkingPlaceId, true);
    out.push(reserved);
  }
  for (const hub of filtered) {
    if (out.length >= limit) {
      break;
    }
    if (byPlace.has(hub.parkingPlaceId)) {
      continue;
    }
    byPlace.set(hub.parkingPlaceId, true);
    out.push(hub);
  }
  return out;
}

function findGoalHub(hubs: Hub[], primary: Vehicle, index: PlaceIndex): Hub | undefined {
  const goal = index.require(primary.goalPlaceId);
  let best: Hub | undefined = undefined;
  for (const hub of hubs) {
    if (hub.parkingPlaceId !== goal.placeId) {
      continue;
    }
    if (!hub.parkingSupports.includes(primary.kind)) {
      continue;
    }
    if (primary.kind === 'ebike' && hub.parkingEvidence === 'carFacilityOnly') {
      continue;
    }
    if (best === undefined ||
      parkingEvidencePriority(hub.parkingEvidence) < parkingEvidencePriority(best.parkingEvidence)) {
      best = hub;
    }
  }
  return best;
}

function choosePersonLeg(
  step: DraftStep,
  session: RouteQuerySession,
  index: PlaceIndex
): RouteLeg | undefined {
  const fromId = step.fromPlaceId;
  const toId = step.toPlaceId;
  if (fromId === undefined || toId === undefined) {
    return undefined;
  }
  let walk: RouteLeg | undefined = undefined;
  if (step.walk !== undefined) {
    walk = session.getCached(step.walk.key);
  }
  let transit: RouteLeg | undefined = undefined;
  if (step.transit !== undefined) {
    transit = session.getCached(step.transit.key);
  }
  if (walk !== undefined && transit !== undefined) {
    const walkSec = legDurationSec(walk);
    const transitSec = legDurationSec(transit);
    if (walkSec !== undefined && transitSec !== undefined) {
      return walkSec <= transitSec ? walk : transit;
    }
    if (walkSec !== undefined) {
      return walk;
    }
    if (transitSec !== undefined) {
      return transit;
    }
    const from = index.require(fromId);
    const to = index.require(toId);
    const straight = straightLineMeters(coordOf(from), coordOf(to));
    return straight <= 1200 ? walk : transit;
  }
  if (walk !== undefined) {
    return walk;
  }
  return transit;
}

function summarizeLegEstimates(legs: RouteLeg[]): LegEstimateSummary[] {
  const out: LegEstimateSummary[] = [];
  for (const leg of legs) {
    if (leg.mode === 'ebike' && leg.estimate !== undefined) {
      out.push({ legId: leg.legId, mode: leg.mode, estimate: leg.estimate });
    }
  }
  return out;
}

function buildPlanEstimate(legs: RouteLeg[]): PlanEstimate | undefined {
  let segments = 0;
  let rawSum = 0;
  let estimatedSum = 0;
  let rawKnown = true;
  let estimatedKnown = true;
  let factor = EBIKE_ESTIMATE_FACTOR;
  for (const leg of legs) {
    if (leg.mode !== 'ebike' || leg.estimate === undefined) {
      continue;
    }
    segments++;
    factor = leg.estimate.factor;
    if (leg.estimate.rawDurationSec.state === 'known') {
      rawSum += leg.estimate.rawDurationSec.value;
    } else {
      rawKnown = false;
    }
    if (leg.durationSec === undefined || leg.durationSec.state !== 'known') {
      estimatedKnown = false;
    } else {
      estimatedSum += leg.durationSec.value;
    }
  }
  if (segments === 0) {
    return undefined;
  }
  return {
    policyVersion: EBIKE_ESTIMATE_POLICY,
    source: 'navi.getCyclingRoutes',
    factor: factor,
    segments: segments,
    rawDurationSec: rawKnown ? knownNumber(rawSum) : unknownNumber('部分自行车原始时长未知'),
    estimatedDurationSec: estimatedKnown ? knownNumber(estimatedSum) : unknownNumber('电瓶车估算时长未知')
  };
}

function buildInputSignature(trip: TripContext, index: PlaceIndex): string {
  const parts: string[] = [];
  parts.push('trip=' + trip.tripId);
  parts.push('session=' + trip.sessionId);
  parts.push('provider=' + trip.providerId);
  parts.push('origin=' + trip.origin.placeId);
  parts.push('errand=' + trip.errand.placeId);
  parts.push('personGoal=' + trip.personGoal.placeId);
  parts.push('depart=' + trip.departureTimeSec.toString());
  parts.push('estimate=' + EBIKE_ESTIMATE_POLICY);
  if (trip.returnDepartureTimeSec !== undefined) {
    parts.push('return=' + trip.returnDepartureTimeSec.toString());
  }
  if (trip.primaryVehicleId !== undefined) {
    parts.push('primary=' + trip.primaryVehicleId);
  }

  const vehicleParts: string[] = [];
  for (const v of trip.vehicles) {
    vehicleParts.push(
      v.vehicleId + ':' + v.kind + ':' + v.currentPlaceId + ':' + v.goalPlaceId +
      ':' + (v.usableThisTrip ? '1' : '0')
    );
  }
  vehicleParts.sort();
  parts.push('vehicles=' + vehicleParts.join(';'));

  const buffer = trip.eventBuffer;
  if (buffer === undefined) {
    parts.push('buffer=-');
  } else {
    const pickup = buffer.pickupSec === undefined ? '-' : buffer.pickupSec.toString();
    const park = buffer.parkSec === undefined ? '-' : buffer.parkSec.toString();
    parts.push('buffer=' + pickup + '/' + park + '/' + buffer.sourceNote);
  }

  const confirmationParts: string[] = [];
  for (const c of trip.parkingConfirmations) {
    confirmationParts.push(c.vehicleId + ':' + c.placeId + ':' + c.confirmedAtSec.toString());
  }
  confirmationParts.sort();
  parts.push('confirmations=' + confirmationParts.join(';'));

  const knownIds = trip.knownParkingPlaceIds;
  if (knownIds !== undefined) {
    const copy = knownIds.slice();
    copy.sort();
    parts.push('knownParking=' + copy.join(';'));
  }

  const placeParts: string[] = [];
  for (const p of index.all()) {
    const c = p.coord;
    const coordText = c === null ? 'null' : c.lat.toFixed(6) + ',' + c.lng.toFixed(6) + ',' + c.system;
    const roles = p.roles.slice();
    roles.sort();
    placeParts.push(p.placeId + ':' + coordText + ':' + roles.join('_'));
  }
  placeParts.sort();
  parts.push('places=' + placeParts.join(';'));

  return 'sig-' + stableHash(parts.join('|'));
}

function stableHash(text: string): string {
  let h = 5381;
  for (let i = 0; i < text.length; i++) {
    h = ((h << 5) + h + text.charCodeAt(i)) | 0;
  }
  return (h >>> 0).toString(16);
}

function compareBuiltPlans(a: BuiltPlan, b: BuiltPlan): number {
  const tp = templatePriority(a.template) - templatePriority(b.template);
  if (tp !== 0) {
    return tp;
  }
  const mq = compareMetricsQuality(a.metrics, b.metrics);
  if (mq !== 0) {
    return mq;
  }
  return a.actions.length - b.actions.length;
}

export class TripPlanner {
  /** 最近一次 plan() 的脱敏内部诊断；DIAG_ENABLED=false 时始终为 null。 */
  lastDiagnostics: PlanDiagnostics | null = null;

  async plan(
    trip: TripContext,
    mapPort: MapPort,
    options?: PlanOptions
  ): Promise<PlanSet> {
    const baseIndex = new PlaceIndex(collectTripPlaces(trip));
    this.validateTrip(trip, baseIndex);

    const caps = await mapPort.getCapabilities();
    if (caps.providerId !== trip.providerId) {
      throw new AppError('E_INVALID_STATE', '端口供应商与会话不一致', false);
    }
    const ebikeUsable = isEbikeCapable(caps);
    if (hasActiveEbike(trip) && !ebikeUsable) {
      throw new AppError(
        'E_CAPABILITY_UNAVAILABLE',
        '当前会话未确认电瓶车能力，不能规划电瓶车行程',
        false
      );
    }

    let seedGeometry: Coord[] | undefined = undefined;
    if (options !== undefined) {
      seedGeometry = options.seedGeometry;
    }
    const discovery = await new CandidateFinder(mapPort).discover(trip, ebikeUsable, seedGeometry);
    const index = new PlaceIndex(discovery.places);
    const activeVehicles = activeVehiclesOf(trip);
    const primary = selectPrimaryVehicle(trip, activeVehicles);
    const car = findActiveByKind(activeVehicles, 'car');
    const ebike = findActiveByKind(activeVehicles, 'ebike');

    const departAtSec = trip.departureTimeSec;
    let returnDepartAtSec = trip.departureTimeSec;
    if (trip.returnDepartureTimeSec !== undefined) {
      returnDepartAtSec = trip.returnDepartureTimeSec;
    }

    const drafts: DraftPlan[] = [];
    this.buildDirectDrafts(
      trip, index, primary, discovery.hubs, departAtSec, returnDepartAtSec, drafts
    );
    this.buildConnectDrafts(
      trip, index, primary, discovery.hubs, departAtSec, returnDepartAtSec, drafts
    );
    if (car !== undefined && ebike !== undefined && ebikeUsable) {
      this.buildCarBikeDrafts(
        trip, index, car, ebike, discovery.hubs, departAtSec, returnDepartAtSec, drafts
      );
    }

    if (drafts.length === 0) {
      throw new AppError('E_INVALID_STATE', '没有可用模板：检查车辆、停车点与电瓶车能力', false);
    }

    const session = new RouteQuerySession(mapPort);
    const requests: RouteLegRequest[] = [];
    for (const draft of drafts) {
      for (const step of draft.steps) {
        if (step.walk !== undefined) {
          requests.push(step.walk.request);
        }
        if (step.transit !== undefined) {
          requests.push(step.transit.request);
        }
        if (step.move !== undefined) {
          requests.push(step.move.request);
        }
      }
    }
    await session.prefetch(requests);

    const builtAll: BuiltPlan[] = [];
    const resolvedByTemplate: Map<string, number> = new Map();
    const unresolvedByTemplate: Map<string, number> = new Map();
    const simulatedOutByTemplate: Map<string, number> = new Map();
    for (const draft of drafts) {
      const resolved = this.resolveDraft(draft, session, index);
      if (resolved === undefined) {
        bumpCount(unresolvedByTemplate, draft.template);
        continue;
      }
      bumpCount(resolvedByTemplate, draft.template);
      const simulation = simulatePlanActions(trip, resolved.actions);
      if (!simulation.feasible) {
        bumpCount(simulatedOutByTemplate, draft.template);
        continue;
      }
      const metrics = aggregateMetrics(trip, resolved.actions, resolved.legs);
      builtAll.push({
        template: draft.template,
        hubId: draft.hubId,
        actions: resolved.actions,
        legs: resolved.legs,
        metrics: metrics,
        simulation: simulation,
        sequenceKey: actionSequenceKey(resolved.actions)
      });
    }

    if (builtAll.length === 0) {
      const firstError = session.firstError();
      if (firstError !== undefined) {
        throw firstError;
      }
      throw new AppError('E_INVALID_STATE', '没有可行方案（检查地点、停车确认与路线能力）', false);
    }

    const built: BuiltPlan[] = [];
    const seen: Map<string, boolean> = new Map();
    const dedupDroppedByTemplate: Map<string, number> = new Map();
    for (const b of builtAll) {
      if (seen.has(b.sequenceKey)) {
        // 不把模板名不同当成两个案；完整动作序列相同只保留一条。
        bumpCount(dedupDroppedByTemplate, b.template);
        continue;
      }
      seen.set(b.sequenceKey, true);
      built.push(b);
    }
    built.sort(compareBuiltPlans);
    // 候选地点已限量。比较前保留所有走法，避免按模板顺序截断掉换车方案。
    const truncated = discovery.truncated;
    const selectedBuilt = built;

    const inputSignature = buildInputSignature(trip, baseIndex);
    const nowSec = (options !== undefined && options.nowSec !== undefined)
      ? options.nowSec
      : Math.floor(Date.now() / 1000);

    const plans: Plan[] = [];
    for (let i = 0; i < selectedBuilt.length; i++) {
      const b = selectedBuilt[i];
      const planId = 'pl-' + b.template.toLowerCase() + '-' + (i + 1).toString();
      const plan: Plan = {
        planId: planId,
        kind: 'alt',
        template: b.template,
        actions: b.actions,
        legs: b.legs,
        personFinalPlaceId: trip.personGoal.placeId,
        vehicleFinalPlaceIds: b.simulation.vehicleFinalPlaceIds,
        metrics: b.metrics,
        feasible: true,
        reason: { summary: '', gains: [], costs: [], basis: 'none' },
        signature: inputSignature + '|' + b.sequenceKey,
        computedAtSec: nowSec
      };
      if (b.hubId !== undefined) {
        plan.hubId = b.hubId;
      }
      const estimate = buildPlanEstimate(b.legs);
      if (estimate !== undefined) {
        plan.estimate = estimate;
      }
      const legEstimates = summarizeLegEstimates(b.legs);
      if (legEstimates.length > 0) {
        plan.legEstimates = legEstimates;
      }
      plans.push(plan);
    }

    const base = selectBasePlan(plans);
    if (base === undefined) {
      throw new AppError('E_INVALID_STATE', '没有基础方案', false);
    }
    base.kind = 'base';
    for (const p of plans) {
      if (p.planId === base.planId) {
        p.reason = reasonForBase(p);
      } else {
        p.reason = reasonAgainstBase(base, p);
      }
    }

    const ordered: Plan[] = [base];
    for (const p of plans) {
      if (p.planId !== base.planId) {
        ordered.push(p);
      }
    }
    const suggestions = buildSuggestions(base, ordered, trip.sessionId);

    const planSet: PlanSet = {
      basePlanId: base.planId,
      sessionId: trip.sessionId,
      providerId: trip.providerId,
      places: index.all(),
      candidatePlans: ordered,
      visiblePlanIds: [base.planId],
      suggestions: suggestions,
      inputSignature: inputSignature,
      truncated: truncated,
      computedAtSec: nowSec,
      estimatePolicyVersion: EBIKE_ESTIMATE_POLICY
    };
    if (discovery.parkingConfirmation !== undefined) {
      planSet.parkingConfirmation = discovery.parkingConfirmation;
    }

    if (DIAG_ENABLED) {
      const carPlace = car === undefined ? undefined : index.get(car.currentPlaceId);
      const errandPlace = index.require(trip.errand.placeId);
      const hPlace = ebike === undefined ? undefined : index.get(ebike.currentPlaceId);
      let transferCount = 0;
      if (car !== undefined && ebike !== undefined) {
        transferCount = selectTransferHubs(discovery.hubs, ebike, index, MAX_TRANSFER_HUBS).length;
      }
      const ebikeParkingCount = selectParkingHubsNearD(
        discovery.hubs, 'ebike', errandPlace, index, MAX_CAR_BIKE_D_PARKING_HUBS
      ).length;
      const draftCount: Map<string, number> = new Map();
      for (const d of drafts) {
        bumpCount(draftCount, d.template);
      }
      const modeStats = session.modeStats();
      let carCurrentToErrandM = -1;
      if (carPlace !== undefined) {
        carCurrentToErrandM = Math.round(distanceBetweenPlaces(carPlace, errandPlace));
      }
      let hToErrandM = -1;
      if (hPlace !== undefined) {
        hToErrandM = Math.round(distanceBetweenPlaces(hPlace, errandPlace));
      }
      const explanations = explainPlans(base, ordered, suggestions);
      const ebikeStats = session.ebikeStats();
      const ebikeOk = Number.parseInt(ebikeStats[0]);
      const ebikeFail = Number.parseInt(ebikeStats[1]);
      const ebikeCodes = ebikeStats[2];
      let ebikePlanCount = 0;
      let ebikeKnownLegs = 0;
      for (const p of plans) {
        let hasEbike = false;
        for (const leg of p.legs) {
          if (leg.mode === 'ebike') {
            hasEbike = true;
            if (leg.durationSec !== undefined && leg.durationSec.state === 'known') {
              ebikeKnownLegs++;
            }
          }
        }
        if (hasEbike) {
          ebikePlanCount++;
        }
      }
      const candidateParts: string[] = [];
      for (const e of explanations) {
        candidateParts.push(
          e.planId + '|' + e.template + '|t' + e.durationSec + '|w' + e.walkingM +
          '|e' + e.ebikeM + '|g' + e.knownGains.toString() + '|c' + e.knownCosts.toString() +
          '|dom' + (e.dominatedBy.length > 0 ? e.dominatedBy : '-') + '|' + e.reason
        );
      }
      this.lastDiagnostics = {
        providerId: trip.providerId,
        originEqCarCurrent: carPlace !== undefined && trip.origin.placeId === carPlace.placeId,
        carGoalEqCarCurrent: car !== undefined && car.goalPlaceId === car.currentPlaceId,
        goalEqCarCurrent: carPlace !== undefined && trip.personGoal.placeId === carPlace.placeId,
        goalEqOrigin: trip.personGoal.placeId === trip.origin.placeId,
        originGoalM: Math.round(distanceBetweenPlaces(trip.origin, trip.personGoal)),
        carCurrentToErrandM: carCurrentToErrandM,
        hToErrandM: hToErrandM,
        hEqualsD: hPlace !== undefined && hPlace.placeId === errandPlace.placeId,
        hubs: discovery.hubs.length,
        transferHubs: transferCount,
        ebikeParkingNearD: ebikeParkingCount,
        draftsDirect: countOf(draftCount, 'DIRECT'),
        draftsConnect: countOf(draftCount, 'CONNECT'),
        draftsCarBike: countOf(draftCount, 'CAR_BIKE'),
        resolvedDirect: countOf(resolvedByTemplate, 'DIRECT'),
        unresolvedDirect: countOf(unresolvedByTemplate, 'DIRECT'),
        simulatedOutDirect: countOf(simulatedOutByTemplate, 'DIRECT'),
        dedupDroppedDirect: countOf(dedupDroppedByTemplate, 'DIRECT'),
        resolvedCarBike: countOf(resolvedByTemplate, 'CAR_BIKE'),
        unresolvedCarBike: countOf(unresolvedByTemplate, 'CAR_BIKE'),
        simulatedOutCarBike: countOf(simulatedOutByTemplate, 'CAR_BIKE'),
        dedupDroppedCarBike: countOf(dedupDroppedByTemplate, 'CAR_BIKE'),
        modeRequested: modeStats[0],
        modeOk: modeStats[1],
        modeFailed: modeStats[2],
        failCodes: modeStats[3],
        candidates: candidateParts.join('; '),
        primaryKind: primary.kind,
        ebikePlans: ebikePlanCount,
        ebikeKnownDurationLegs: ebikeKnownLegs,
        ebikeRequestsOk: ebikeOk,
        ebikeRequestsFail: ebikeFail,
        ebikeFailCodes: ebikeCodes
      };
    } else {
      this.lastDiagnostics = null;
    }
    return planSet;
  }

  private validateTrip(trip: TripContext, index: PlaceIndex): void {
    if (trip.sessionId.length === 0) {
      throw new AppError('E_INVALID_STATE', '缺少会话 id', false);
    }
    coordOf(trip.origin);
    coordOf(trip.errand);
    coordOf(trip.personGoal);
    if (trip.vehicles.length > 2) {
      throw new AppError('E_INVALID_STATE', '最多一辆汽车和一辆电瓶车', false);
    }

    const ids: Map<string, boolean> = new Map();
    let carCount = 0;
    let ebikeCount = 0;
    for (const v of trip.vehicles) {
      if (ids.has(v.vehicleId)) {
        throw new AppError('E_INVALID_STATE', '车辆 id 重复: ' + v.vehicleId, false);
      }
      ids.set(v.vehicleId, true);
      if (v.kind === 'car') {
        carCount++;
      } else {
        ebikeCount++;
      }
    }
    if (carCount > 1 || ebikeCount > 1) {
      throw new AppError('E_INVALID_STATE', '最多一辆汽车和一辆电瓶车', false);
    }

    const active = activeVehiclesOf(trip);
    if (active.length === 0) {
      throw new AppError('E_INVALID_STATE', '本次没有可用车辆', false);
    }
    // places 必须覆盖 Trip.vehicles 中每一辆车的 current/goal，包括本次
    // 未使用的车；缺失时 PlaceIndex 抛出带 placeId 的明确错误。
    for (const v of trip.vehicles) {
      index.require(v.currentPlaceId);
      index.require(v.goalPlaceId);
    }
    for (const v of active) {
      coordOf(index.require(v.currentPlaceId));
      coordOf(index.require(v.goalPlaceId));
    }

    const primaryId = trip.primaryVehicleId;
    if (primaryId !== undefined) {
      let found = false;
      for (const v of active) {
        if (v.vehicleId === primaryId) {
          found = true;
          break;
        }
      }
      if (!found) {
        throw new AppError('E_INVALID_STATE', '主车不在本次可用车辆中: ' + primaryId, false);
      }
    }

    // 电瓶车不再要求锁定腾讯：新规划用华为官方自行车路线 + 应用系数估算，
    // 旧的“含电瓶车必须 tencent”限制已被产品规则取代。
  }

  private buildDirectDrafts(
    trip: TripContext,
    index: PlaceIndex,
    primary: Vehicle,
    hubs: Hub[],
    departAtSec: number,
    returnDepartAtSec: number,
    drafts: DraftPlan[]
  ): void {
    const origin = index.require(trip.origin.placeId);
    const errand = index.require(trip.errand.placeId);
    const primaryFrom = index.require(primary.currentPlaceId);
    const parkingHubs = selectParkingHubsNearD(
      hubs, primary.kind, errand, index, MAX_DIRECT_HUBS
    );
    for (const hub of parkingHubs) {
      const parking = index.require(hub.parkingPlaceId);
      const steps: DraftStep[] = [];
      pushPersonLink(steps, index, origin.placeId, primaryFrom.placeId, departAtSec, true);
      pushVehicleBlock(
        steps, index, primary, primaryFrom.placeId, parking.placeId, departAtSec
      );
      pushPersonLink(steps, index, parking.placeId, errand.placeId, departAtSec, false);
      steps.push({ kind: 'errand', placeId: errand.placeId });

      const placesAfter = initialVehiclePlaces(trip, index);
      placesAfter.set(primary.vehicleId, parking.placeId);
      appendFinishVariants(
        drafts, 'DIRECT', hub.hubId, steps, placesAfter, returnDepartAtSec,
        trip, index, activeVehiclesOf(trip)
      );
    }
  }

  private buildConnectDrafts(
    trip: TripContext,
    index: PlaceIndex,
    primary: Vehicle,
    hubs: Hub[],
    departAtSec: number,
    returnDepartAtSec: number,
    drafts: DraftPlan[]
  ): void {
    const origin = index.require(trip.origin.placeId);
    const errand = index.require(trip.errand.placeId);
    const primaryFrom = index.require(primary.currentPlaceId);
    const goalHub = findGoalHub(hubs, primary, index);
    const parkingHubs: Hub[] = goalHub === undefined ? [] : [goalHub];
    for (const hub of hubs) {
      if (hub.parkingSupports.includes(primary.kind) &&
        !parkingHubs.some((existing: Hub) => existing.parkingPlaceId === hub.parkingPlaceId)) {
        parkingHubs.push(hub);
      }
    }
    for (const hub of parkingHubs) {
      const parking = index.require(hub.parkingPlaceId);
      const steps: DraftStep[] = [];
      pushPersonLink(steps, index, origin.placeId, primaryFrom.placeId, departAtSec, true);
      pushVehicleBlock(steps, index, primary, primaryFrom.placeId, parking.placeId, departAtSec);
      pushPersonLink(steps, index, parking.placeId, errand.placeId, departAtSec, true);
      steps.push({ kind: 'errand', placeId: errand.placeId });

      const placesAfter = initialVehiclePlaces(trip, index);
      placesAfter.set(primary.vehicleId, parking.placeId);
      appendFinishVariants(
        drafts, 'CONNECT', hub.hubId, steps, placesAfter, returnDepartAtSec,
        trip, index, activeVehiclesOf(trip)
      );
    }
  }

  private buildCarBikeDrafts(
    trip: TripContext,
    index: PlaceIndex,
    car: Vehicle,
    ebike: Vehicle,
    hubs: Hub[],
    departAtSec: number,
    returnDepartAtSec: number,
    drafts: DraftPlan[]
  ): void {
    const origin = index.require(trip.origin.placeId);
    const errand = index.require(trip.errand.placeId);
    const carFrom = index.require(car.currentPlaceId);

    const transferHubs = selectTransferHubs(hubs, ebike, index, MAX_TRANSFER_HUBS);
    const ebikeParkingHubs = selectParkingHubsNearD(
      hubs, 'ebike', errand, index, MAX_CAR_BIKE_D_PARKING_HUBS
    );
    if (transferHubs.length === 0 || ebikeParkingHubs.length === 0) {
      return;
    }
    const ebikeParking = index.require(ebikeParkingHubs[0].parkingPlaceId);

    for (const transfer of transferHubs) {
      const carParking = index.require(transfer.parkingPlaceId);
      const ebikeAccess = index.require(transfer.vehicleAccessPlaceId);

      const steps: DraftStep[] = [];
      pushPersonLink(steps, index, origin.placeId, carFrom.placeId, departAtSec, true);
      pushVehicleBlock(
        steps, index, car, carFrom.placeId, carParking.placeId, departAtSec
      );
      pushPersonLink(
        steps, index, carParking.placeId, ebikeAccess.placeId, departAtSec, false
      );
      pushVehicleBlock(
        steps, index, ebike, ebikeAccess.placeId, ebikeParking.placeId, departAtSec
      );
      pushPersonLink(
        steps, index, ebikeParking.placeId, errand.placeId, departAtSec, false
      );
      steps.push({ kind: 'errand', placeId: errand.placeId });

      const placesAfter = initialVehiclePlaces(trip, index);
      placesAfter.set(car.vehicleId, carParking.placeId);
      placesAfter.set(ebike.vehicleId, ebikeParking.placeId);
      appendFinishVariants(
        drafts, 'CAR_BIKE', transfer.hubId, steps, placesAfter, returnDepartAtSec,
        trip, index, activeVehiclesOf(trip)
      );
    }
  }

  private resolveDraft(
    draft: DraftPlan,
    session: RouteQuerySession,
    index: PlaceIndex
  ): ResolvedDraft | undefined {
    const actions: Action[] = [];
    const legMap: Map<string, RouteLeg> = new Map();

    for (const step of draft.steps) {
      if (step.kind === 'personLink') {
        const leg = choosePersonLeg(step, session, index);
        if (leg === undefined) {
          return undefined;
        }
        actions.push({
          type: leg.mode,
          fromPlaceId: step.fromPlaceId,
          toPlaceId: step.toPlaceId,
          legId: leg.legId
        });
        legMap.set(leg.legId, leg);
      } else if (step.kind === 'vehicleMove') {
        const move = step.move;
        if (move === undefined) {
          return undefined;
        }
        const leg = session.getCached(move.key);
        if (leg === undefined) {
          return undefined;
        }
        actions.push({
          type: leg.mode,
          fromPlaceId: step.fromPlaceId,
          toPlaceId: step.toPlaceId,
          vehicleId: step.vehicleId,
          legId: leg.legId
        });
        legMap.set(leg.legId, leg);
      } else if (step.kind === 'pickup') {
        actions.push({
          type: 'pickup',
          vehicleId: step.vehicleId,
          placeId: step.placeId
        });
      } else if (step.kind === 'park') {
        actions.push({
          type: 'park',
          vehicleId: step.vehicleId,
          placeId: step.placeId
        });
      } else if (step.kind === 'errand') {
        actions.push({
          type: 'errand',
          placeId: step.placeId
        });
      } else {
        return undefined;
      }
    }

    const legs: RouteLeg[] = [];
    for (const leg of legMap.values()) {
      legs.push(leg);
    }
    return { actions: actions, legs: legs };
  }
}
