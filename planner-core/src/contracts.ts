/** V2 contracts. No platform, storage, UI, credentials or invented map data. */
export type Quantity = number | null;
export type VehicleKind = 'car' | 'ebike';
export type QueryMode = 'walk' | 'transit' | 'drive' | 'cycling';
export type Phase = 'outbound' | 'return';

export interface Point {
  id: string;
  name: string;
  lat: number;
  lng: number;
  system: 'GCJ02';
}

export interface Vehicle {
  id: string;
  kind: VehicleKind;
  currentPointId: string;
  goalPointId: string;
}

export interface TransitLine {
  mode: 'bus' | 'subway' | 'rail' | 'other';
  lineName: string;
  /** This ride's headsign or an explicit direction on the line label. */
  direction?: string;
  /** First intermediate stop after boarding, for orientation when no headsign is known. */
  nextStopName?: string;
  boarding: Point;
  alighting: Point;
  entrance?: Point;
  exit?: Point;
  stopCount?: number;
}

export interface RouteSection {
  mode: QueryMode;
  from: Point;
  to: Point;
  durationSec: Quantity;
  distanceM: Quantity;
  transit?: TransitLine;
}

/** Parent duration includes its own child sections; never sum both. */
export interface RouteQuote {
  id: string;
  mode: QueryMode;
  from: Point;
  to: Point;
  durationSec: Quantity;
  distanceM: Quantity;
  walkingM: Quantity;
  longestWalkM: Quantity;
  transfers: Quantity;
  sections: RouteSection[];
  detailComplete: boolean;
  missingDetails: string[];
  includesAccessEgress: boolean;
  providerId: string;
  queriedAtSec: number;
  departureTimeSec?: number;
  /** Provider's road/access-point match for a requested place; not a new walking leg. */
  endpointMatches?: EndpointMatch[];
}

export interface EndpointMatch {
  side: 'from' | 'to';
  requested: Point;
  matched: Point;
  offsetM: number;
  source: 'huawei-route-endpoint';
}

export interface RouteRequest {
  mode: QueryMode;
  from: Point;
  to: Point;
  phase: Phase;
  departureTimeSec?: number;
  transitPreference?: 'recommended' | 'subway';
}

export interface Station {
  id: string;
  point: Point;
  entrances: Point[];
  source: 'transit-route' | 'nearby';
  mode?: TransitLine['mode'];
  /** First boarding on any of the provider's outbound transit alternatives. */
  outboundBoarding?: boolean;
}

export interface ParkingPermission {
  kind: VehicleKind;
  confirmed: boolean;
  evidence: 'vehicle-current' | 'vehicle-goal' | 'user-confirmed' | 'provider-car' | 'candidate' | 'ebike-roadside';
}

/** Roadside access uses a mapped reference for the round trip without asserting a verified parking facility. */
export function canPlanParking(permission: ParkingPermission): boolean {
  return permission.confirmed || (permission.kind === 'ebike' && permission.evidence === 'ebike-roadside');
}

export interface ParkingPoint {
  point: Point;
  permissions: ParkingPermission[];
  stationIds: string[];
  source: 'known' | 'station' | 'destination';
}

/** A named private facility is a location, but it does not establish permission to enter. */
export function restrictedCarFacility(name: string): boolean {
  return /内部|专用|专属|仅限|谢绝外来|禁止外来/.test(name);
}

export interface DataGap {
  kind: 'stations' | 'parking' | 'route' | 'transit-details' | 'time' | 'budget' | 'integrity';
  pointId?: string;
  stationId?: string;
  vehicleKind?: VehicleKind;
  fromPointId?: string;
  toPointId?: string;
  phase?: Phase;
  mode?: QueryMode;
  departureTimeSec?: number;
  detail: string;
}

export type ProviderIssue = 'access' | 'quota' | 'network' | 'limited';
/** Only the actual SDK request and outcome, never request parameters or error text. */
export interface MapRequestEvent {
  api: QueryMode | 'nearby';
  outcome: ProviderIssue | 'ok' | 'empty' | 'other';
  code?: number;
  retry: boolean;
}

/** The data port supplies mapped coordinates and car facilities. Ebike access is a planner policy. */
export interface JourneyDataPort {
  readonly providerId: string;
  readonly providerIssue?: ProviderIssue;
  setRequestObserver?(observer: (event: MapRequestEvent) => void): void;
  /** Isolates failures and throttling from other calculations using the same provider. */
  createPlanningSession?(): JourneyDataPort;
  /** Optional actual provider-call counter, separate from logical cached requests. */
  readonly requestCount?: number;
  routes(request: RouteRequest): Promise<RouteQuote[]>;
  /** Optional provider-specific loader with a cache confined to one planning invocation. */
  createRouteSession?(): (request: RouteRequest) => Promise<RouteQuote[]>;
  stationsNear(point: Point, radiusM: number, limit: number): Promise<Station[]>;
  parkingNear(point: Point, kind: VehicleKind, radiusM: number, limit: number): Promise<ParkingPoint[]>;
}

export interface JourneyInput {
  /** Recovery may have no vehicle left to move. An already completed errand starts at return. */
  resuming?: boolean;
  startPhase?: 'return';
  origin: Point;
  /** For a return-only journey this aliases origin and is never a stop. */
  errand: Point;
  personGoal: Point;
  points: Point[];
  vehicles: Vehicle[];
  knownParking: ParkingPoint[];
  outboundDepartureSec?: number;
  returnDepartureSec?: number;
  pickupBufferSec?: number;
  parkBufferSec?: number;
}

export interface CandidatePolicy {
  stationRadiusM: number;
  stationsPerAnchor: number;
  stationParkingRadiusM: number;
  destinationParkingRadiusM: number;
  parkingPerStationAndKind: number;
  destinationParkingPerKind: number;
  maxStations: number;
}

export interface CandidateSet {
  points: Point[];
  parking: ParkingPoint[];
  stations: Station[];
  gaps: DataGap[];
  truncated: boolean;
}

export interface SearchPolicy {
  maxRouteQueries: number;
  maxSeedRouteQueries: number;
  maxExpansions: number;
  maxLabels: number;
  maxActions: number;
  maxVehicleMoves: number;
  maxRouteAlternatives: number;
  seedGatewaysPerVehicle: number;
  maxSeedPrefixes: number;
}

export interface ParkingClaim {
  vehicleId: string;
  kind: VehicleKind;
  point: Point;
}

export interface Totals {
  travelSec: Quantity;
  eventSec: Quantity;
  walkingM: Quantity;
  longestWalkM: Quantity;
  transitTransfers: Quantity;
  vehicleOperations: number;
  cyclingM: Quantity;
  drivingM: Quantity;
}

export interface TravelAction {
  kind: 'travel';
  mode: 'walk' | 'transit' | 'drive' | 'ebike';
  quote: RouteQuote;
  durationSec: Quantity;
  /** This transit or drive quote used the earliest estimated departure. Actual departure may be later. */
  earliestDepartureOnly?: true;
  vehicleId?: string;
  estimate?: { source: 'cycling'; factor: 0.6; rawDurationSec: Quantity };
}

export interface VehicleEvent {
  kind: 'pickup' | 'park';
  vehicleId: string;
  at: Point;
}

export interface ErrandAction {
  kind: 'errand';
  at: Point;
}

export type JourneyAction = TravelAction | VehicleEvent | ErrandAction;

export type TimeComparisonBasis = 'travelOnly' | 'travelWithEvents';

export interface PositionState {
  phase: Phase;
  personPointId: string;
  vehiclePointIds: Record<string, string>;
}

export interface ActionStateSnapshot extends PositionState {
  actionIndex: number;
}

export interface JourneyPlan {
  id: string;
  status: 'ready' | 'needsParkingConfirmation';
  actions: JourneyAction[];
  totals: Totals;
  parkingClaims: ParkingClaim[];
  timingNotes: string[];
  initialState: PositionState;
  actionStates: ActionStateSnapshot[];
  personFinalPointId: string;
  vehicleFinalPointIds: Record<string, string>;
}

export interface SeedCoverage {
  vehicleId: string;
  parkingPointId: string;
  outcome: 'complete' | 'needs-other-vehicle-finish' | 'missing-route' | 'budget';
  completePlans: number;
  continuations: number;
  truncated: boolean;
}

export interface JourneyResult {
  providerIssue?: ProviderIssue;
  /** Explanation when complete routes exist but none are suitable for a normal recommendation. */
  recommendationNotice?: string;
  plans: JourneyPlan[];
  representatives: JourneyPlan[];
  gaps: DataGap[];
  seedCoverage: SeedCoverage[];
  routeQueries: number;
  expansions: number;
  truncated: boolean;
  comparisonTimeBasis: TimeComparisonBasis;
  /** A verified direct-car comparison, including a read-only driving reference when available. */
  directDrive?: DirectDriveReference;
}

export interface RoundTripTimes {
  outboundSec: Quantity;
  returnSec: Quantity;
}

export interface DirectDriveReference {
  planId?: string;
  roundTripSec: number;
  drivingSec: number;
  walkingM: Quantity;
  /** A complete two-way route exists, rather than two road-time estimates. */
  complete: boolean;
  parkingConfirmed: boolean;
}
/** Cancellation stops new work; the map SDK may already be serving an earlier request. */
export function checkPlanningActive(isCancelled?: () => boolean): void {
  if (isCancelled?.()) throw new Error('本次规划已取消');
}
