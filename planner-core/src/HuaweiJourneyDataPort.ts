import { JourneyDataPort, MapRequestEvent, ParkingPoint, Point, ProviderIssue, RouteQuote, RouteRequest, Station,
  VehicleKind, checkPlanningActive, restrictedCarFacility } from './contracts';
import { HuaweiCoordinate, HuaweiRoadRoute, normalizeHuaweiRoadRoute } from './HuaweiRoadNormalizer';
import { HuaweiTransitRoute, normalizeHuaweiTransitRoute, TransitPointResolver } from './HuaweiTransitNormalizer';
import { distanceM } from './location';

export interface HuaweiRoadParams { origins: HuaweiCoordinate[]; destination: HuaweiCoordinate; departAt?: number }
export interface HuaweiTransitParams {
  origin: HuaweiCoordinate; destination: HuaweiCoordinate; departureTime?: number; preference: number;
}
export interface HuaweiNearbyParams { query: string; location: HuaweiCoordinate; radius: number; pageSize: number; pageIndex: number }
export interface HuaweiSite { siteId: string; name?: string; formatAddress?: string; location?: HuaweiCoordinate }

interface RoadSnapshot { routes: HuaweiRoadRoute[]; queriedAtSec: number }
interface TransitSnapshot { routes: HuaweiTransitRoute[]; queriedAtSec: number; departureTimeSec?: number }
interface RouteSession {
  roads: Map<string, RoadSnapshot>;
  pendingRoads: Map<string, Promise<void>>;
  pendingTransit: Map<string, Promise<TransitSnapshot>>;
}

/** The only platform boundary. A native wrapper binds these methods to @kit.MapKit and its Context. */
export interface HuaweiSdkGateway {
  getWalkingRoutes(params: HuaweiRoadParams): Promise<{ routes: HuaweiRoadRoute[] }>;
  getCyclingRoutes(params: HuaweiRoadParams): Promise<{ routes: HuaweiRoadRoute[] }>;
  getDrivingRoutes(params: HuaweiRoadParams): Promise<{ routes: HuaweiRoadRoute[] }>;
  getTransitRoutes(params: HuaweiTransitParams): Promise<{ routes?: HuaweiTransitRoute[] }>;
  nearbySearch(params: HuaweiNearbyParams): Promise<{ sites?: HuaweiSite[] }>;
}

const SDK_OUTCOMES: ReadonlyMap<number, MapRequestEvent['outcome']> = new Map([
  [1002600001, 'other'], [1002600002, 'network'], [1002600003, 'access'], [1002600004, 'access'],
  [1002600005, 'network'], [1002600006, 'quota'], [1002600007, 'limited'], [1002600008, 'access'],
  [1002600009, 'access'], [1002600010, 'limited'], [1002603001, 'empty']
]);

export class HuaweiJourneyDataPort implements JourneyDataPort {
  readonly providerId = 'huaweimapkit';
  private readonly waiting: Array<() => void> = [];
  private lastSiteQuery: Promise<void> = Promise.resolve();
  private active = 0;
  private limit = 4;
  private resumeAt = 0;
  private resumeTimer?: ReturnType<typeof setTimeout>;
  sdkCalls = 0;
  get requestCount(): number { return this.sdkCalls; }
  private observer?: (event: MapRequestEvent) => void;
  private owner?: HuaweiJourneyDataPort;
  private readonly stopped = new Map<MapRequestEvent['api'], number>();
  private issue?: ProviderIssue;
  get providerIssue(): ProviderIssue | undefined { return this.issue; }
  constructor(private readonly sdk: HuaweiSdkGateway, private readonly nowSec = () => Math.floor(Date.now() / 1000),
    private readonly isCancelled?: () => boolean) {}

  setRequestObserver(observer: (event: MapRequestEvent) => void): void { this.observer = observer; }
  createPlanningSession(): JourneyDataPort {
    const session = new HuaweiJourneyDataPort(this.sdk, this.nowSec, this.isCancelled);
    session.observer = this.observer;
    session.owner = this;
    return session;
  }
  private observe(event: MapRequestEvent): void {
    try { this.observer?.(event); } catch { /* Diagnostic failures cannot change the route. */ }
  }

  private dispatch(): void {
    if (!this.waiting.length || this.active >= this.limit) return;
    const delay = this.resumeAt - Date.now();
    if (delay > 0) {
      if (this.resumeTimer === undefined) this.resumeTimer = setTimeout(() => {
        this.resumeTimer = undefined;
        this.dispatch();
      }, delay);
      return;
    }
    while (this.waiting.length && this.active < this.limit) {
      this.active++;
      this.waiting.shift()!();
    }
  }
  private call<T extends { routes?: unknown[]; sites?: unknown[] }>(
    api: MapRequestEvent['api'], operation: () => Promise<T>): Promise<T> {
    return new Promise<T>((resolve, reject) => {
      let retried = false;
      const run = async (): Promise<void> => {
        let sent = false;
        try {
          checkPlanningActive(this.isCancelled);
          // Work already in flight may complete. Queued requests for this API must recheck the stop.
          const stoppedCode = this.stopped.get(api);
          if (stoppedCode !== undefined) {
            reject({ code: stoppedCode });
            return;
          }
          sent = true;
          this.sdkCalls++;
          if (this.owner) this.owner.sdkCalls++;
          const response = await operation();
          const outcome = (response.routes ?? response.sites)?.length ? 'ok' : 'empty';
          this.observe({ api, outcome, retry: retried });
          resolve(response);
        } catch (error) {
          if (!sent) { reject(error); return; }
          const code = (error as { code?: number } | null)?.code;
          const outcome = code !== undefined ? SDK_OUTCOMES.get(code) ?? 'other' : 'other';
          const event: MapRequestEvent = { api, outcome, retry: retried };
          if (code !== undefined && SDK_OUTCOMES.has(code)) event.code = code;
          this.observe(event);
          // SDK 26: per-second limit or a busy server. Do not retry auth, billing or no-route errors.
          if (outcome === 'limited') {
            this.limit = 1;
            this.resumeAt = Date.now() + 1000;
            if (!retried) {
              retried = true;
              this.waiting.unshift(run);
              return;
            }
          }
          if (code !== undefined && (outcome === 'access' || outcome === 'quota')) {
            this.stopped.set(api, code);
            this.issue = outcome;
          } else if (!this.issue && (outcome === 'limited' || outcome === 'network')) {
            this.issue = outcome;
          }
          reject(error);
        } finally {
          this.active--;
          this.dispatch();
        }
      };
      this.waiting.push(run);
      this.dispatch();
    });
  }
  private coordinate(point: Point): HuaweiCoordinate { return { latitude: point.lat, longitude: point.lng }; }
  private resolve: TransitPointResolver = (coordinate, name, role) => ({
    // Application structural ID, not a fabricated Huawei POI ID.
    id: ['hw-route-point', role, coordinate.latitude, coordinate.longitude, name].join(':'),
    name, lat: coordinate.latitude, lng: coordinate.longitude, system: 'GCJ02'
  });
  createRouteSession(): (request: RouteRequest) => Promise<RouteQuote[]> {
    const session: RouteSession = { roads: new Map(), pendingRoads: new Map(), pendingTransit: new Map() };
    return request => this.routeQuotes(request, session);
  }
  routes(request: RouteRequest): Promise<RouteQuote[]> {
    return this.routeQuotes(request);
  }
  private async routeQuotes(request: RouteRequest, session?: RouteSession): Promise<RouteQuote[]> {
    const now = this.nowSec();
    // SDK accepts present/future departures. An immediate request can become past while
    // discovering candidates. Use an unscheduled estimate and preserve that distinction.
    const effective = { ...request };
    if (effective.departureTimeSec !== undefined && effective.departureTimeSec < now) delete effective.departureTimeSec;
    const origin = this.coordinate(effective.from), destination = this.coordinate(effective.to);
    if (effective.mode === 'transit') {
      const preference = effective.transitPreference === 'subway' ? 1 : 0;
      const key = JSON.stringify([origin, destination, preference, request.phase, request.departureTimeSec]);
      let pending = session?.pendingTransit.get(key);
      if (!pending) {
        pending = this.call('transit', async () => {
          const params: HuaweiTransitParams = { origin, destination, preference };
          if (effective.departureTimeSec !== undefined && effective.departureTimeSec >= this.nowSec()) {
            params.departureTime = effective.departureTimeSec;
          }
          const response = await this.sdk.getTransitRoutes(params);
          return { routes: response.routes ?? [], queriedAtSec: this.nowSec(), departureTimeSec: params.departureTime };
        });
        session?.pendingTransit.set(key, pending);
      }
      try {
        const snapshot = await pending;
        effective.departureTimeSec = snapshot.departureTimeSec;
        return snapshot.routes.map(raw => normalizeHuaweiTransitRoute(raw, effective, snapshot.queriedAtSec, this.resolve));
      } finally {
        if (session?.pendingTransit.get(key) === pending) session.pendingTransit.delete(key);
      }
    }
    const params: HuaweiRoadParams = { origins: [origin], destination };
    if (effective.mode === 'drive' && effective.departureTimeSec !== undefined) params.departAt = effective.departureTimeSec;
    // Walking and cycling SDK requests only carry coordinates. A quote still belongs to its
    // own logical request, including place IDs, departure time and endpoint-match evidence.
    const key = session && effective.mode !== 'drive' ? JSON.stringify([effective.mode, params]) : undefined;
    const load = async (): Promise<RouteQuote[]> => {
      let snapshot = key === undefined ? undefined : session?.roads.get(key);
      if (!snapshot) {
        const response = await this.call(effective.mode, () => {
          if (params.departAt !== undefined && params.departAt < this.nowSec()) {
            delete params.departAt;
            delete effective.departureTimeSec;
          }
          return effective.mode === 'cycling' ? this.sdk.getCyclingRoutes(params)
            : effective.mode === 'drive' ? this.sdk.getDrivingRoutes(params) : this.sdk.getWalkingRoutes(params);
        });
        snapshot = { routes: response.routes, queriedAtSec: this.nowSec() };
      }
      const { routes, queriedAtSec } = snapshot;
      const quotes = routes.map((raw, index) => normalizeHuaweiRoadRoute(raw, effective, queriedAtSec, index));
      if (session && key !== undefined && quotes.length > 0 &&
        quotes.every(q => q.detailComplete && q.durationSec !== null && q.distanceM !== null)) session.roads.set(key, snapshot);
      return quotes;
    };
    if (!session || key === undefined) return load();
    // Matching road coordinates share a successful raw response, but a later logical request can retry a missing leg.
    const previous = session.pendingRoads.get(key);
    const result = previous ? previous.then(load) : load();
    const settled = result.then(() => undefined, () => undefined);
    session.pendingRoads.set(key, settled);
    try { return await result; }
    finally { if (session.pendingRoads.get(key) === settled) session.pendingRoads.delete(key); }
  }
  private async nearby(point: Point, query: string, radiusM: number, limit: number): Promise<Point[]> {
    // Site searches are serialized with each other while independent route calls can use the other slots.
    const search = this.lastSiteQuery.then(() => this.call('nearby', () => this.sdk.nearbySearch({ query,
      location: this.coordinate(point), radius: Math.round(radiusM), pageSize: Math.min(20, limit + 1), pageIndex: 1 })));
    this.lastSiteQuery = search.then(() => undefined, () => undefined);
    let response: { sites?: HuaweiSite[] };
    try {
      response = await search;
    } catch (error) {
      // A zero-result keyword is valid, including when the other station keyword has hits.
      if ((error as { code?: number } | null)?.code === 1002603001) return [];
      throw error;
    }
    const result: Point[] = [];
    for (const site of response.sites ?? []) {
      if (!site.location || !site.name?.trim()) continue;
      const found: Point = { id: 'hw-site:' + site.siteId, name: site.name.trim(),
        lat: site.location.latitude, lng: site.location.longitude, system: 'GCJ02' };
      if (distanceM(point, found) <= radiusM && !result.some(p => p.id === found.id)) result.push(found);
    }
    return result;
  }
  async stationsNear(point: Point, radiusM: number, limit: number): Promise<Station[]> {
    const responses = await Promise.allSettled([this.nearby(point, '地铁站', radiusM, limit),
      this.nearby(point, '公交站', radiusM, limit)]);
    const [subway, bus] = responses.map(r => r.status === 'fulfilled' ? r.value : []);
    if (!subway.length && !bus.length) {
      for (const response of responses) if (response.status === 'rejected') throw response.reason;
    }
    const result: Station[] = [];
    // Preserve both transport families; don't let the first keyword consume all slots.
    for (let i = 0; i < Math.max(subway.length, bus.length); i++) {
      for (const [found, mode] of [[subway[i], 'subway'], [bus[i], 'bus']] as const) {
        if (found && !result.some(s => s.id === found.id)) result.push({ id: found.id, point: found,
          entrances: [], source: 'nearby', mode });
      }
    }
    return result.slice(0, limit + 1); // discovery owns truncation and reports it.
  }
  async parkingNear(point: Point, kind: VehicleKind, radiusM: number, limit: number): Promise<ParkingPoint[]> {
    if (kind !== 'car') return [];
    const sites = await this.nearby(point, '停车场', radiusM, limit);
    return sites.filter(found => /停车|停放/.test(found.name)).slice(0, limit + 1).map(found => {
      const publicFacility = !restrictedCarFacility(found.name);
      return { point: found, source: 'station', stationIds: [],
        permissions: [{ kind: 'car', confirmed: publicFacility, evidence: publicFacility ? 'provider-car' : 'candidate' }] };
    });
  }
}
