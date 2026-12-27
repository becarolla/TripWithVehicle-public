import { JourneyDataPort, ParkingPoint, Point, RouteQuote, RouteRequest, Station, VehicleKind, checkPlanningActive } from './contracts';

export interface QueryCounts { routes: number; stations: number; parking: number; providerCalls?: number }
export interface QueryBudget { routes: number; nearby: number }
export const INITIAL_QUERY_BUDGET: QueryBudget = { routes: 180, nearby: 110 };

/** One planning invocation owns the cache. Never keep stale routes across separate trips. */
export class SessionDataPort implements JourneyDataPort {
  readonly providerId: string;
  readonly counts: QueryCounts = { routes: 0, stations: 0, parking: 0 };
  exhausted = false;
  private readonly routeCache = new Map<string, Promise<RouteQuote[]>>();
  private readonly stationCache = new Map<string, Promise<Station[]>>();
  private readonly parkingCache = new Map<string, Promise<ParkingPoint[]>>();
  private readonly loadRoutes: (request: RouteRequest) => Promise<RouteQuote[]>;
  constructor(private readonly source: JourneyDataPort, private readonly budget = INITIAL_QUERY_BUDGET,
    private readonly isCancelled?: () => boolean) {
    this.providerId = source.providerId;
    this.loadRoutes = source.createRouteSession?.() ?? (request => source.routes(request));
  }
  routes(request: RouteRequest): Promise<RouteQuote[]> {
    return this.lookupRoutes(request, false);
  }
  /** Optional comparisons may reuse cached legs but cannot mark the main search incomplete. */
  optionalRoutes(request: RouteRequest): Promise<RouteQuote[]> {
    return this.lookupRoutes(request, true);
  }
  private lookupRoutes(request: RouteRequest, optional: boolean): Promise<RouteQuote[]> {
    checkPlanningActive(this.isCancelled);
    const key = JSON.stringify([request.mode, request.from.id, request.from.lat, request.from.lng,
      request.to.id, request.to.lat, request.to.lng, request.phase, request.departureTimeSec,
      request.mode === 'transit' ? request.transitPreference ?? 'recommended' : null]);
    const old = this.routeCache.get(key);
    if (old) return old;
    if (this.counts.routes >= this.budget.routes) {
      if (optional) return Promise.resolve([]);
      this.exhausted = true;
      throw new Error('路线查询达到本次预算');
    }
    this.counts.routes++;
    const result = this.loadRoutes(request);
    this.routeCache.set(key, result);
    return result;
  }
  private reserveNearby(kind: 'stations' | 'parking'): void {
    checkPlanningActive(this.isCancelled);
    if (this.counts.stations + this.counts.parking >= this.budget.nearby) {
      this.exhausted = true; throw new Error('地点发现达到本次预算');
    }
    this.counts[kind]++;
  }
  stationsNear(point: Point, radiusM: number, limit: number): Promise<Station[]> {
    const key = JSON.stringify([point, radiusM, limit]);
    const old = this.stationCache.get(key);
    if (old) return old;
    this.reserveNearby('stations');
    const result = this.source.stationsNear(point, radiusM, limit);
    this.stationCache.set(key, result);
    return result;
  }
  parkingNear(point: Point, kind: VehicleKind, radiusM: number, limit: number): Promise<ParkingPoint[]> {
    const key = JSON.stringify([point, kind, radiusM, limit]);
    const old = this.parkingCache.get(key);
    if (old) return old;
    this.reserveNearby('parking');
    const result = this.source.parkingNear(point, kind, radiusM, limit);
    this.parkingCache.set(key, result);
    return result;
  }
}
