/**
 * 带车出行 · 领域模型
 *
 * 本文件是 API-SPEC §3/§4 的本应用侧类型镜像，供 domain、ports、UI/Native
 * 共同导入。单位固定：时间秒、距离米、次数次；坐标为十进制度。
 *
 * 说明：TripContext 按 CORE 评审决策正式包含：
 *   - places：含 origin/errand/personGoal、所有车辆 current/goal、用户保存
 *     可停点与本次停车确认引用的完整 Place 列表；
 *   - knownParkingPlaceIds：用户档案里声明的已保存可停点 id。
 * 集成层在冻结快照时填充；数组可为空，但被引用的 Place 缺失时规划器明确报错。
 */

export type CoordSystem = 'WGS84' | 'GCJ02';

export interface Coord {
  capturedAtMs?: number;
  accuracyM?: number;
  lat: number;
  lng: number;
  system: CoordSystem;
}

export interface CoordConversion {
  input: Coord;
  output: Coord;
  method: 'provider' | 'native';
}

export type PlaceRole =
  | 'home'
  | 'work'
  | 'vehicleHome'
  | 'parking'
  | 'vehicleAccess'
  | 'errand'
  | 'personGoal';

export interface ProviderRef {
  provider: string;
  providerId: string;
  sessionId?: string;
  queriedAtSec: number;
}

export interface DataLifetime {
  acquiredAtMs?: number;
  expiresAtMs?: number;
  source?: 'manual' | 'location' | 'map' | 'mixed';
}

export interface Place extends DataLifetime {
  nearNameProvider?: 'huaweimapkit';
  placeId: string;
  label: string;
  address?: string;
  coord: Coord | null;
  roles: PlaceRole[];
  origin: 'user' | 'provider';
  providerRef?: ProviderRef;
}

export interface PlaceSuggestion extends DataLifetime {
  suggestionKey: string;
  title: string;
  address?: string;
  coord?: Coord;
  adcode?: string;
  kind: 'poi' | 'transitStop' | 'transitLine' | 'district';
  selectable: boolean;
}

export type VehicleKind = 'car' | 'ebike';

export interface Vehicle {
  vehicleId: string;
  kind: VehicleKind;
  currentPlaceId: string;
  goalPlaceId: string;
  usableThisTrip: boolean;
}

export type ProviderId = 'huaweimapkit' | 'tencent';

export interface PlanningSession {
  sessionId: string;
  providerId: ProviderId;
  vehicleKinds: VehicleKind[];
  status: 'active' | 'invalidated';
  startedAtSec: number;
}

export interface EventBufferConfig {
  pickupSec?: number;
  parkSec?: number;
  sourceNote: string;
}

export interface ParkingConfirmation {
  vehicleId: string;
  placeId: string;
  confirmedAtSec: number;
}

/**
 * 冻结快照。places / knownParkingPlaceIds 为正式契约字段：
 * - places 必须包含 origin/errand/personGoal、所有车辆 current/goal 以及
 *   knownParkingPlaceIds / parkingConfirmations 引用的 Place；
 * - 数组可为空，但任何被引用的 placeId 缺失时规划器明确抛 E_INVALID_STATE；
 * - 规划器不读档案、不读存储，TripContext 是唯一输入。
 */
export interface TripContext {
  tripId: string;
  sessionId: string;
  providerId: ProviderId;
  origin: Place;
  errand: Place;
  personGoal: Place;
  vehicles: Vehicle[];
  primaryVehicleId?: string;
  departureTimeSec: number;
  returnDepartureTimeSec?: number;
  eventBuffer?: EventBufferConfig;
  parkingConfirmations: ParkingConfirmation[];
  places: Place[];
  knownParkingPlaceIds: string[];
}

export type TravelMode = 'walk' | 'transit' | 'drive' | 'ebike';
export type ActionType = TravelMode | 'pickup' | 'park' | 'errand';

export interface Action {
  type: ActionType;
  fromPlaceId?: string;
  toPlaceId?: string;
  legId?: string;
  vehicleId?: string;
  placeId?: string;
}

export interface LegProvenance {
  provider: string;
  sessionId: string;
  source: string;
  queriedAtSec: number;
  retention: 'session' | 'persisted' | 'unknown';
}

/** 电瓶车估算口径：官方自行车路线 + 应用系数（用户已批准的近似）。 */
export const EBIKE_ESTIMATE_FACTOR: number = 0.6;
export const EBIKE_ESTIMATE_POLICY: string = 'huawei-cycling-x0.6-v1';

/** 单段的估算来源；不声称官方电动车路权或电动车路线。 */
export interface LegEstimate {
  policyVersion: string;
  source: 'navi.getCyclingRoutes';
  factor: number;
  /** 官方自行车原始时长；缺失时保持 unknown，不当 0。 */
  rawDurationSec: Known<number>;
}

/** 持久化用的每段估算摘要（不含几何与 SDK 原始响应）。 */
export interface LegEstimateSummary {
  legId: string;
  mode: TravelMode;
  estimate: LegEstimate;
}

/** 按段查估算：先查内存 leg，再查持久化摘要；两者都没有才算无标记。 */
export function legEstimateFor(plan: Plan, legId: string | undefined): LegEstimate | undefined {
  if (legId === undefined) {
    return undefined;
  }
  for (const leg of plan.legs) {
    if (leg.legId === legId) {
      return leg.estimate;
    }
  }
  if (plan.legEstimates !== undefined) {
    for (const summary of plan.legEstimates) {
      if (summary.legId === legId) {
        return summary.estimate;
      }
    }
  }
  return undefined;
}

/** 方案级估算摘要，随方案持久化，界面据此标注。 */
export interface PlanEstimate {
  policyVersion: string;
  source: 'navi.getCyclingRoutes';
  factor: number;
  segments: number;
  rawDurationSec: Known<number>;
  estimatedDurationSec: Known<number>;
}

export interface RouteLeg {
  legId: string;
  fromPlaceId: string;
  toPlaceId: string;
  mode: TravelMode;
  vehicleId?: string;
  distanceM?: Known<number>;
  walkingM?: Known<number>;
  durationSec?: Known<number>;
  trafficDurationSec?: Known<number>;
  transfers?: Known<number>;
  waitIncluded: boolean | 'unknown';
  departureTimeSec?: number;
  parentLegId?: string;
  includedInParent: boolean;
  geometry?: Coord[];
  provenance: LegProvenance;
  /** 仅电瓶车估算段存在；原始自行车时长与系数一并保留。 */
  estimate?: LegEstimate;
}

export type HubSource =
  | 'vehicle_current'
  | 'vehicle_goal'
  | 'user_parking'
  | 'direct_parking'
  | 'public_poi';

export type ParkingEvidence =
  | 'vehicleCurrent'
  | 'vehicleGoal'
  | 'userSaved'
  | 'confirmedThisTrip'
  | 'providerVehicleType'
  | 'carFacilityOnly';

export interface Hub {
  hubId: string;
  parkingPlaceId: string;
  vehicleAccessPlaceId: string;
  parkingSupports: VehicleKind[];
  vehicleAccessSupports: VehicleKind[];
  walkLinkLegId?: string;
  source: HubSource;
  parkingEvidence: ParkingEvidence;
  detourScoreM: Known<number>;
}

export interface Metrics {
  travelDurationSec: Known<number>;
  totalDurationSec: Known<number>;
  walkingM: Known<number>;
  ebikeDistanceM: Known<number>;
  transitTransfers: Known<number>;
  modeChanges: Known<number>;
  postErrandRetrievals: Known<number>;
}

export interface PlanReason {
  summary: string;
  gains: string[];
  costs: string[];
  basis: 'metrics' | 'none';
}

export interface Plan {
  planId: string;
  kind: 'base' | 'alt';
  template: 'DIRECT' | 'CONNECT' | 'CAR_BIKE';
  hubId?: string;
  actions: Action[];
  legs: RouteLeg[];
  personFinalPlaceId: string;
  vehicleFinalPlaceIds: Record<string, string>;
  metrics: Metrics;
  feasible: boolean;
  reason: PlanReason;
  signature: string;
  computedAtSec: number;
  /** 含电瓶车估算段时的方案级摘要；没有估算段则不存在。 */
  estimate?: PlanEstimate;
  /** 持久化恢复用的每段估算摘要；legs 不落盘时仍能标注/交接。 */
  legEstimates?: LegEstimateSummary[];
}

export type MetricField =
  | 'travelDurationSec'
  | 'totalDurationSec'
  | 'walkingM'
  | 'ebikeDistanceM'
  | 'transitTransfers'
  | 'modeChanges'
  | 'postErrandRetrievals';

export interface MetricDiff {
  field: MetricField;
  delta: number;
  unit: 's' | 'm' | 'count';
  direction: 'better' | 'worse';
}

export interface HubSuggestion {
  suggestionId: string;
  hubId: string;
  template: 'CONNECT' | 'CAR_BIKE';
  candidatePlanId: string;
  diffs: MetricDiff[];
  summary: string;
  status: 'new' | 'accepted' | 'dismissed';
}

export interface ParkingConfirmationRequest {
  vehicleId: string;
  nearPlaceId: string;
  candidates: Place[];
  reason: string;
}

export interface PlanSet extends DataLifetime {
  basePlanId: string;
  sessionId: string;
  providerId: ProviderId;
  /** 本次规划涉及的地点，包括自动发现的停车点，供展示、导航和恢复引用。 */
  places: Place[];
  candidatePlans: Plan[];
  visiblePlanIds: string[];
  selectedPlanId?: string;
  suggestions: HubSuggestion[];
  parkingConfirmation?: ParkingConfirmationRequest;
  inputSignature: string;
  truncated: boolean;
  computedAtSec: number;
  /** 生成该方案集时使用的估算口径；用于避免复用旧口径缓存。 */
  estimatePolicyVersion?: string;
}

export type Support = 'supported' | 'unsupported' | 'unverified';
export type Availability = 'available' | 'notActivated' | 'unknown';
export type CapabilitySource = 'officialDoc' | 'publicPolicy' | 'appConfig' | 'callResult';

export interface Capability {
  support: Support;
  availability: Availability;
  source: CapabilitySource;
  providerId: string;
  /** 补充说明，例如“应用估算支持（非官方电动车路线）”。 */
  note?: string;
}

export type CapabilityKey =
  | 'placeSearch'
  | 'nearby'
  | 'suggestion'
  | 'geocode'
  | 'coord'
  | 'drive'
  | 'walk'
  | 'transit'
  | 'ebike'
  | 'parkingPoi';

export interface ProviderLimits {
  nearbyRadiusMinM: number;
  nearbyRadiusMaxM: number;
  pageSizeMax: number;
  countMax: number;
  qps: number;
}

export type QuotaService = 'placeSearch' | 'placeDetail' | 'suggestion' | 'geocode' | 'route' | 'coord';

export interface QuotaState {
  state: 'ok' | 'exhausted' | 'unknown';
  source: 'callResult' | 'appConfig' | 'none';
  note: string;
}

export interface QuotaSnapshot {
  service: QuotaService;
  source: 'x-limit-header';
  observedAtSec: number;
  currentQps?: number;
  limitQps?: number;
  currentPv?: number;
  limitPv?: number;
}

/**
 * 公共个人档日额度。API-SPEC 用 Partial<Record<QuotaService, number>>，
 * ArkTS 不支持 utility types，这里用可选字段的显式接口承载同一形状。
 */
export interface PublicDailyQuota {
  placeSearch?: number;
  placeDetail?: number;
  suggestion?: number;
  geocode?: number;
  route?: number;
  coord?: number;
}

export interface ProviderCapabilities {
  providerId: string;
  byCapability: Record<CapabilityKey, Capability>;
  limits: ProviderLimits;
  publicDailyQuota: PublicDailyQuota;
  quota: QuotaState;
  quotaSnapshot?: QuotaSnapshot;
  transitHandoff: 'uri' | 'system' | 'manualText';
  ebikeHandoff: 'system' | 'manualText';
  keyInjected: boolean;
  checkedAtSec: number;
}

export interface PlaceSearchResult {
  query: string;
  totalCount: number;
  places: Place[];
}

export interface KnownValue<T> {
  state: 'known';
  value: T;
}

export interface UnknownValue {
  state: 'unknown';
  reason: string;
}

export type Known<T> = KnownValue<T> | UnknownValue;

export function knownNumber(value: number): KnownValue<number> {
  return { state: 'known', value: value };
}

export function unknownNumber(reason: string): UnknownValue {
  return { state: 'unknown', reason: reason };
}

export type AppErrorCode =
  | 'E_PERMISSION_DENIED'
  | 'E_PROVIDER_UNAVAILABLE'
  | 'E_QUOTA_UNAVAILABLE'
  | 'E_DATA_UNAVAILABLE'
  | 'E_CAPABILITY_UNAVAILABLE'
  | 'E_INVALID_STATE';

/**
 * 规格 §2 给出 interface AppError，§8 又使用 E_CAPABILITY_UNAVAILABLE。
 * 这里用 Error 子类承载同一组字段，便于 throw/catch 与 instanceOf 判断。
 */
export class AppError extends Error {
  code: AppErrorCode;
  retryable: boolean;

  constructor(code: AppErrorCode, message: string, retryable: boolean) {
    super(message);
    this.name = 'AppError';
    this.code = code;
    this.retryable = retryable;
  }
}

export interface ResultOk<T> {
  ok: true;
  data: T;
}

export interface ResultError {
  ok: false;
  error: AppError;
}

export type Result<T> = ResultOk<T> | ResultError;

export function asAppError(e: Error): AppError {
  if (e instanceof AppError) {
    return e;
  }
  return new AppError('E_PROVIDER_UNAVAILABLE', e.message, true);
}
