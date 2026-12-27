import {
  CandidatePolicy, CandidateSet, DataGap, JourneyDataPort, JourneyInput, ParkingPoint,
  Point, RouteQuote, RouteRequest, Station, restrictedCarFacility
} from './contracts';
import { distanceM, samePlace } from './location';

export const INITIAL_CANDIDATE_POLICY: CandidatePolicy = {
  stationRadiusM: 3000,
  stationsPerAnchor: 4,
  stationParkingRadiusM: 500,
  destinationParkingRadiusM: 1000,
  parkingPerStationAndKind: 2,
  destinationParkingPerKind: 3,
  maxStations: 20
};

function uniqueAnchors(points: Point[]): Point[] {
  const result: Point[] = [];
  for (const point of points) if (!result.some(p => samePlace(p, point))) result.push(point);
  return result;
}

function routeStations(quotes: RouteQuote[], outbound: boolean): Station[] {
  const result: Station[] = [];
  for (const quote of quotes) {
    const rides = quote.sections.filter(s => s.mode === 'transit' && s.transit !== undefined);
    if (rides.length === 0) continue;
    const first = rides[0].transit!;
    const last = rides[rides.length - 1].transit!;
    result.push({ id: first.boarding.id, point: first.boarding, mode: first.mode, outboundBoarding: outbound,
      entrances: first.entrance === undefined ? [] : [first.entrance], source: 'transit-route' });
    result.push({ id: last.alighting.id, point: last.alighting, mode: last.mode,
      entrances: last.exit === undefined ? [] : [last.exit], source: 'transit-route' });
  }
  return result;
}

function providerCarParking(candidate: ParkingPoint): ParkingPoint {
  const publiclyAccessible = !restrictedCarFacility(candidate.point.name);
  return { ...candidate, permissions: candidate.permissions.filter(p => p.kind === 'car').map(permission => {
    const facility = permission.evidence === 'provider-car' && publiclyAccessible;
    return { kind: permission.kind, confirmed: facility, evidence: facility ? 'provider-car' : 'candidate' };
  }) };
}

function bikeRoadside(point: Point, source: 'station' | 'destination', stationIds: string[]): ParkingPoint {
  return { point, source, stationIds, permissions: [{ kind: 'ebike', confirmed: false, evidence: 'ebike-roadside' }] };
}

// Read independent results concurrently, then merge in request order. An empty
// provider result and a failed call carry different gap messages.
async function readList<T>(read: () => Promise<T[]>): Promise<T[] | undefined> {
  try { return await read(); } catch { return undefined; }
}

function addParking(points: Map<string, Point>, parking: Map<string, ParkingPoint>, candidate: ParkingPoint): void {
  if (!points.has(candidate.point.id)) points.set(candidate.point.id, candidate.point);
  const old = parking.get(candidate.point.id);
  if (old === undefined) {
    parking.set(candidate.point.id, { ...candidate,
      permissions: candidate.permissions.map(permission => ({ ...permission })),
      stationIds: candidate.stationIds.slice() });
    return;
  }
  for (const permission of candidate.permissions) {
    const existing = old.permissions.find(p => p.kind === permission.kind);
    if (existing === undefined) old.permissions.push({ ...permission });
    else if (existing.evidence !== 'user-confirmed' &&
      (permission.confirmed || (!existing.confirmed && permission.evidence === 'ebike-roadside'))) {
      existing.confirmed = permission.confirmed;
      existing.evidence = permission.evidence;
    }
  }
  for (const id of candidate.stationIds) if (!old.stationIds.includes(id)) old.stationIds.push(id);
}

interface CandidateDiscovery {
  available: CandidateSet;
  carFacilities?: Promise<CandidateSet>;
  destinationCandidates?: Promise<CandidateSet>;
  stationBatch?: Promise<CandidateSet | undefined>;
  remainingCandidates?: Promise<CandidateSet>;
}

/** Full discovery for callers that need every transport mode immediately. */
export async function discoverCandidates(input: JourneyInput, port: JourneyDataPort,
  policy: CandidatePolicy = INITIAL_CANDIDATE_POLICY): Promise<CandidateSet> {
  return (await discoverCandidateStages(input, port, policy)).available;
}

function localStops(input: JourneyInput) {
  const points = new Map<string, Point>();
  for (const p of [...input.points, input.origin, input.errand, input.personGoal]) points.set(p.id, p);
  const parking = new Map<string, ParkingPoint>();

  for (const p of input.knownParking) {
    // A previously saved place is also a possible bike stop, even without a facility lookup.
    addParking(points, parking, { ...p, permissions: p.permissions.map(rule =>
      rule.kind === 'ebike' && rule.evidence === 'candidate' && !rule.confirmed
        ? { ...rule, evidence: 'ebike-roadside' } : rule) });
  }
  const vehiclePoints: Point[] = [];
  for (const vehicle of input.vehicles) {
    for (const role of ['current', 'goal'] as const) {
      const id = role === 'current' ? vehicle.currentPointId : vehicle.goalPointId;
      const point = points.get(id);
      if (point === undefined) throw new Error('Vehicle position is missing from the input snapshot');
      vehiclePoints.push(point);
      addParking(points, parking, { point, stationIds: [], source: 'known', permissions: [{ kind: vehicle.kind,
        confirmed: true, evidence: role === 'current' ? 'vehicle-current' : 'vehicle-goal' }] });
    }
  }

  return { points, parking, vehiclePoints };
}

/** Direct riding and leaving a car in place require no station or car-park evidence.
 * Keep this snapshot separate: asynchronous discovery merges permissions in place. */
function immediateCandidates(input: JourneyInput): CandidateSet | undefined {
  if (input.resuming || input.startPhase === 'return' || input.vehicles.length !== 1 ||
    samePlace(input.origin, input.errand) || samePlace(input.errand, input.personGoal)) return;
  const { points, parking } = localStops(input);
  const vehicle = input.vehicles[0];
  const current = points.get(vehicle.currentPointId)!;
  const goal = points.get(vehicle.goalPointId)!;
  if (vehicle.kind === 'ebike') {
    if (!samePlace(current, input.origin) || !samePlace(goal, input.personGoal)) return;
    addParking(points, parking, bikeRoadside(input.errand, 'destination', []));
  } else if (!samePlace(current, goal) &&
    !(samePlace(current, input.origin) && samePlace(goal, input.personGoal))) return;
  return { points: [...points.values()], parking: [...parking.values()], stations: [], gaps: [], truncated: false };
}

function addDestinationLots(points: Map<string, Point>, parking: Map<string, ParkingPoint>,
  lots: ParkingPoint[], policy: CandidatePolicy): void {
  for (const p of lots.slice(0, policy.destinationParkingPerKind)) {
    if (p.permissions.some(v => v.kind === 'car')) addParking(points, parking, { ...providerCarParking(p), source: 'destination' });
  }
}

/** The destination lookup is independent of station discovery. Reserve it once,
 * only when all possible station slots still fit the caller's nearby budget. */
export async function discoverForPlanning(input: JourneyInput, port: JourneyDataPort, policy: CandidatePolicy,
  nearbyBudget: number): Promise<CandidateDiscovery> {
  const available = immediateCandidates(input);
  if (!available) return discoverCandidateStages(input, port, policy, true);
  const car = input.vehicles[0];
  let destination: Promise<ParkingPoint[] | undefined> | undefined;
  if (car.kind === 'car' && nearbyBudget >= 2 * policy.maxStations + 6 &&
    samePlace(input.origin, input.points.find(p => p.id === car.currentPointId)!) &&
    samePlace(input.personGoal, input.points.find(p => p.id === car.goalPointId)!)) {
    destination = readList(() => port.parkingNear(input.errand, 'car',
      policy.destinationParkingRadiusM, policy.destinationParkingPerKind));
  }
  const destinationCandidates = destination?.then(lots => {
    const { points, parking } = localStops(input);
    if (lots) addDestinationLots(points, parking, lots, policy);
    return { ...available, points: [...points.values()], parking: [...parking.values()] };
  });
  const discovery = discoverCandidateStages(input, port, policy, false, destination, destination ? available : undefined);
  const stationBatch = destination ? discovery.then(d => d.stationBatch) : undefined;
  const remainingCandidates = discovery.then(d => d.carFacilities ?? d.available);
  return { available, destinationCandidates, stationBatch, remainingCandidates };
}

/** A bike station seed can run once station evidence is complete, while car facilities are still loading. */
export async function discoverCandidateStages(input: JourneyInput, port: JourneyDataPort,
  policy: CandidatePolicy, overlapBike = false, destination?: Promise<ParkingPoint[] | undefined>,
  earlyCar?: CandidateSet): Promise<CandidateDiscovery> {
  const { points, parking, vehiclePoints } = localStops(input);
  const gaps: DataGap[] = [];
  let truncated = false;
  const hasEbike = input.vehicles.some(v => v.kind === 'ebike');
  const hasCar = input.vehicles.some(v => v.kind === 'car');
  const returning = input.startPhase === 'return';
  // No parking discovery is needed for a person-only continuation or an already finished trip.
  if (!input.vehicles.length || (returning && samePlace(input.origin, input.personGoal) &&
    input.vehicles.every(v => samePlace(points.get(v.currentPointId)!, points.get(v.goalPointId)!)))) {
    return { available: { points: [...points.values()], parking: [...parking.values()], stations: [], gaps, truncated } };
  }
  const transitSeeds: RouteRequest[] = [];
  for (const phase of ['outbound', 'return'] as const) {
    if (returning && phase === 'outbound') continue;
    const firstLeg = returning || phase === 'outbound';
    const from = firstLeg ? input.origin : input.errand;
    const to = phase === 'outbound' ? input.errand : input.personGoal;
    if (samePlace(from, to)) continue;
    for (const transitPreference of ['recommended', 'subway'] as const) {
      transitSeeds.push({ mode: 'transit', from, to, phase, transitPreference,
        departureTimeSec: firstLeg ? input.outboundDepartureSec : input.returnDepartureSec });
    }
  }
  const origins = uniqueAnchors([input.origin, input.personGoal, ...(returning ? [] : [input.errand]), ...vehiclePoints]);
  const [seedRoutes, nearbyStations] = await Promise.all([
    Promise.all(transitSeeds.map(request => readList(() => port.routes(request)))),
    Promise.all(origins.map(anchor => readList(() => port.stationsNear(anchor, policy.stationRadiusM, policy.stationsPerAnchor))))
  ]);
  const stationGroups: Station[][] = [];
  for (const [i, routes] of seedRoutes.entries()) {
    const request = transitSeeds[i];
    if (!routes) {
      gaps.push({ kind: 'route', pointId: request.from.id, detail: '公共交通种子行程未取得；继续独立发现附近车站。' });
      continue;
    }
    stationGroups.push(routeStations(routes, request.phase === 'outbound'));
    if (routes.length === 0) gaps.push({ kind: 'route', pointId: request.from.id,
      detail: '未取得公共交通种子行程，附近车站搜索仍会继续。' });
  }
  for (const [i, found] of nearbyStations.entries()) {
    const pointId = origins[i].id;
    if (!found) {
      gaps.push({ kind: 'stations', pointId, detail: '该锚点附近车站查询失败，接驳候选覆盖不完整。' });
      continue;
    }
    if (found.length > policy.stationsPerAnchor) truncated = true;
    stationGroups.push(found.slice(0, policy.stationsPerAnchor));
    if (found.length === 0) gaps.push({ kind: 'stations', pointId, detail: '该锚点附近未取得车站候选。' });
  }

  // Round-robin across sources: one long provider result cannot evict every station near O.
  const byStation = new Map<string, Station>();
  const largest = Math.max(0, ...stationGroups.map(g => g.length));
  for (let row = 0; row < largest; row++) {
    for (const group of stationGroups) {
      const station = group[row];
      if (station === undefined) continue;
      let saved = byStation.get(station.id);
      if (!saved) {
        if (byStation.size === policy.maxStations) { truncated = true; continue; }
        saved = { ...station, entrances: [] };
        byStation.set(station.id, saved);
      }
      if (station.outboundBoarding) saved.outboundBoarding = true;
      if (!saved.mode || saved.mode === 'other') saved.mode = station.mode ?? saved.mode;
      points.set(station.point.id, station.point);
      for (const entrance of station.entrances) {
        if (saved.entrances.some(p => samePlace(p, entrance))) continue;
        saved.entrances.push(entrance);
        points.set(entrance.id, entrance);
      }
    }
  }

  const stations = [...byStation.values()];
  const accessByStation = stations.map(station => station.entrances.length > 0 ? station.entrances : [station.point]);
  const anchorsByStation = accessByStation.map(points => points.slice(0, 2));
  const stationLots = (anchors: Point[]) => Promise.all(anchors.map(anchor => readList(() =>
    port.parkingNear(anchor, 'car', policy.stationParkingRadiusM, policy.parkingPerStationAndKind))));
  // For the single-car case only, move three nearby stops to the head of the
  // SDK's serial site queue. Each lookup is shared by the preview and final
  // merge; the array index preserves the original station/entrance ordering.
  const first: number[] = [];
  const pending: Array<ReturnType<typeof stationLots>> = [];
  if (earlyCar) {
    const car = points.get(input.vehicles[0].currentPointId)!;
    const ranked = anchorsByStation.map((anchors, i) => ({ i,
      distance: Math.min(...anchors.map(p => distanceM(car, p))) }));
    ranked.sort((a, b) => a.distance - b.distance || a.i - b.i);
    for (const { i } of ranked) {
      if (first.length === 3) break;
      if (first.some(j => samePlace(stations[i].point, stations[j].point))) continue;
      first.push(i);
      pending[i] = stationLots(anchorsByStation[i]);
    }
    first.sort((a, b) => a - b);
  }
  if (hasCar) for (const [i, anchors] of anchorsByStation.entries()) {
    if (!pending[i]) pending[i] = stationLots(anchors);
  }
  const stationCandidates = (groups: Array<ParkingPoint[] | undefined>): ParkingPoint[] => {
    const candidates: ParkingPoint[] = [];
    for (const found of groups) {
      for (const p of found ?? []) {
        if (p.permissions.some(v => v.kind === 'car') && !candidates.some(v => v.point.id === p.point.id)) candidates.push(p);
      }
    }
    return candidates;
  };
  const addStationAccess = (i: number, targetPoints: Map<string, Point>, targetParking: Map<string, ParkingPoint>): void => {
    const station = stations[i];
    const accessPoints = accessByStation[i];
    for (const known of targetParking.values()) {
      if (known.source === 'known' && accessPoints.some(p => distanceM(p, known.point) <= policy.stationParkingRadiusM) &&
        !known.stationIds.includes(station.id)) known.stationIds.push(station.id);
    }
    const anchors = anchorsByStation[i];
    if (hasEbike) {
      for (const anchor of anchors) addParking(targetPoints, targetParking, bikeRoadside(anchor, 'station', [station.id]));
    }
  };
  const earlyStations = async (): Promise<CandidateSet | undefined> => {
    if (!earlyCar || !first.length) return;
    const earlyPoints = new Map(points);
    const earlyParking = new Map<string, ParkingPoint>();
    for (const known of earlyCar.parking) addParking(earlyPoints, earlyParking, known);
    const [groups, lots] = await Promise.all([Promise.all(first.map(i => pending[i])), destination]);
    for (const [k, i] of first.entries()) {
      addStationAccess(i, earlyPoints, earlyParking);
      for (const p of stationCandidates(groups[k]).slice(0, policy.parkingPerStationAndKind)) {
        const pin = earlyPoints.get(p.point.id);
        if (pin && (pin.lat !== p.point.lat || pin.lng !== p.point.lng || pin.system !== p.point.system)) continue;
        const candidate = providerCarParking(p);
        if (candidate.permissions.some(v => v.confirmed)) {
          addParking(earlyPoints, earlyParking, { ...candidate, source: 'station', stationIds: [...p.stationIds, stations[i].id] });
        }
      }
    }
    // A direct-drive preview may already have been delivered. Keep its evidence
    // so the same route passes independent replay alongside the new transfer.
    if (lots) addDestinationLots(earlyPoints, earlyParking, lots, policy);
    const car = input.vehicles[0];
    const stops = [...earlyParking.values()];
    // Keep other points for replay, but expose only confirmed, distinct
    // intermediate parking as an eligible station in this first batch.
    for (const p of stops) {
      if (samePlace(p.point, earlyPoints.get(car.currentPointId)!) ||
        samePlace(p.point, earlyPoints.get(car.goalPointId)!) ||
        !p.permissions.some(v => v.kind === 'car' && v.confirmed)) p.stationIds = [];
    }
    if (!stops.some(p => p.stationIds.length)) return;
    return JSON.parse(JSON.stringify({ points: [...earlyPoints.values()], parking: stops, stations,
      gaps: [], truncated: false })) as CandidateSet;
  };
  const complete = async (): Promise<CandidateSet> => {
    const [lotsByStation, destinationLots] = hasCar ? await Promise.all([
      Promise.all(pending),
      returning ? undefined : destination ??
        readList(() => port.parkingNear(input.errand, 'car', policy.destinationParkingRadiusM, policy.destinationParkingPerKind))
    ]) : [[], undefined] as const;
    for (const [i, station] of stations.entries()) {
      addStationAccess(i, points, parking);
      if (accessByStation[i].length > anchorsByStation[i].length) truncated = true;
      if (hasCar) {
        for (const found of lotsByStation[i]) {
          if (!found) gaps.push({ kind: 'parking', stationId: station.id, vehicleKind: 'car',
            detail: '站旁汽车停车场查询失败。' });
        }
        const candidates = stationCandidates(lotsByStation[i]);
        if (candidates.length > policy.parkingPerStationAndKind) truncated = true;
        for (const p of candidates.slice(0, policy.parkingPerStationAndKind)) {
          addParking(points, parking, { ...providerCarParking(p), source: 'station', stationIds: [...p.stationIds, station.id] });
        }
        const knownForStation = [...parking.values()].some(p => p.stationIds.includes(station.id) &&
          p.permissions.some(permission => permission.kind === 'car'));
        if (candidates.length === 0 && !knownForStation) gaps.push({ kind: 'parking', stationId: station.id,
          vehicleKind: 'car', detail: '该站缺少有明确位置的汽车停车点。' });
      }
    }

    if (hasEbike && !returning) addParking(points, parking, bikeRoadside(input.errand, 'destination', []));
    if (hasCar && !returning) {
      if (destinationLots) {
        if (destinationLots.length > policy.destinationParkingPerKind) truncated = true;
        addDestinationLots(points, parking, destinationLots, policy);
      } else {
        gaps.push({ kind: 'parking', pointId: input.errand.id, vehicleKind: 'car',
          detail: '办事点附近汽车停车场资料未取得，驾车直达候选覆盖不完整。' });
      }
    }
    if (truncated) gaps.push({ kind: 'budget', detail: '候选召回达到配置上限，未覆盖全部车站/停车点。' });
    return { points: [...points.values()], parking: [...parking.values()], stations, gaps, truncated };
  };

  if (earlyCar) return { available: earlyCar, stationBatch: earlyStations(), carFacilities: complete() };
  const bike = input.vehicles.find(v => v.kind === 'ebike');
  const car = input.vehicles.find(v => v.kind === 'car');
  if (!returning && overlapBike && bike && car && samePlace(input.origin, points.get(bike.currentPointId)!) &&
    !samePlace(input.origin, points.get(bike.goalPointId)!) && samePlace(points.get(car.currentPointId)!, points.get(car.goalPointId)!)) {
    // A facility can describe several car access points. Only the station's own entrance
    // and the user's known bike parking establish which stations this bike can use.
    const bikePoints = new Map(points);
    const bikeParking = new Map<string, ParkingPoint>();
    for (const known of parking.values()) addParking(bikePoints, bikeParking, known);
    for (let i = 0; i < stations.length; i++) addStationAccess(i, bikePoints, bikeParking);
    addParking(bikePoints, bikeParking, bikeRoadside(input.errand, 'destination', []));
    const available = { points: [...bikePoints.values()], parking: [...bikeParking.values()], stations, gaps: gaps.slice(), truncated };
    return { available, carFacilities: complete() };
  }
  return { available: await complete() };
}
