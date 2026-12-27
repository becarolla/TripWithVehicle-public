import {
  ActionStateSnapshot, CandidatePolicy, CandidateSet, DataGap, JourneyAction, JourneyDataPort, JourneyInput, JourneyPlan, JourneyResult,
  ParkingClaim, ParkingPoint, Phase, Point, PositionState, Quantity, RouteQuote, RouteRequest, SearchPolicy,
  SeedCoverage, Station, Totals, Vehicle, canPlanParking, checkPlanningActive
} from './contracts';
import { add, distanceM, maxKnown, samePlace } from './location';
import { chooseTimeBasis, comparisonTime, decisionKind, dominates, excessiveWalking, preferenceVector, selectRepresentatives } from './Comparison';
import { auditJourney } from './auditJourney';
import { coversRouteEndpoint } from './RouteEndpoints';
import { validQuote } from './RouteIntegrity';
import { INITIAL_CANDIDATE_POLICY } from './CandidateDiscovery';
import { validateJourneyScope } from './Input';

/** Initial bounded-computation configuration, not a measured phone-performance promise. */
export const INITIAL_SEARCH_POLICY: SearchPolicy = {
  maxRouteQueries: 160,
  maxSeedRouteQueries: 64,
  maxExpansions: 2000,
  maxLabels: 3000,
  maxActions: 32,
  maxVehicleMoves: 8,
  maxRouteAlternatives: 3,
  seedGatewaysPerVehicle: 4,
  maxSeedPrefixes: 12
};

/** A resource state. Vehicles remain parked until a specific pickup/move/park transition. */
interface Label {
  personId: string;
  vehicleAt: Record<string, string>;
  phase: Phase;
  // Known travel and event estimates give the earliest query time. An omitted duration
  // makes this a lower bound until the user supplies a new departure time.
  earliestSec: Quantity;
  uncertainClock: boolean;
  actions: JourneyAction[];
  actionStates: ActionStateSnapshot[];
  totals: Totals;
  claims: ParkingClaim[];
  timingNotes: string[];
  visited: Set<string>;
  vehicleMoves: number;
  walkTailM: Quantity;
  transitJourneysInPhase: number;
}

type DirectStep = (label: Label) => Promise<Label | undefined>;

interface WalkShape {
  leadingM: Quantity;
  trailingM: Quantity;
  longestM: Quantity;
  allWalking: boolean;
}

function walkShape(quote: RouteQuote): WalkShape {
  let run: Quantity = 0;
  let leading: Quantity = 0;
  let longest: Quantity = 0;
  let nonWalkingSeen = false;
  for (const section of quote.sections) {
    if (section.mode === 'walk') {
      run = add(run, section.distanceM);
      longest = maxKnown(longest, run);
    } else {
      if (!nonWalkingSeen) leading = run;
      nonWalkingSeen = true;
      run = 0;
    }
  }
  return { leadingM: nonWalkingSeen ? leading : run, trailingM: run,
    longestM: longest, allWalking: !nonWalkingSeen };
}

function zeros(): Totals {
  return { travelSec: 0, eventSec: 0, walkingM: 0, longestWalkM: 0,
    transitTransfers: 0, vehicleOperations: 0, cyclingM: 0, drivingM: 0 };
}

function copy(label: Label): Label {
  return { ...label, vehicleAt: { ...label.vehicleAt }, actions: label.actions.slice(),
    actionStates: label.actionStates.slice(),
    totals: { ...label.totals }, claims: label.claims.slice(), timingNotes: label.timingNotes.slice(),
    visited: new Set(label.visited) };
}

function note(label: Label, value: string): void {
  if (!label.timingNotes.includes(value)) label.timingNotes.push(value);
}

function actionsKey(actions: JourneyAction[]): string {
  return JSON.stringify(actions.map(a => a.kind === 'travel'
    ? [a.kind, a.mode, a.vehicleId, a.quote.from.id, a.quote.to.id, a.quote.id]
    : a.kind === 'errand' ? [a.kind, a.at.id] : [a.kind, a.vehicleId, a.at.id]));
}

function isSubset(a: Set<string>, b: Set<string>): boolean {
  for (const value of a) if (!b.has(value)) return false;
  return true;
}

function sameCosts(a: Totals, b: Totals): boolean {
  const av = preferenceVector(a);
  const bv = preferenceVector(b);
  return av.every((v, i) => v !== null && bv[i] !== null && v === bv[i]);
}

// Match a station for access planning. Parking, routes and separately located entrances keep their own IDs.
export function sameAccessStation(a: Station, b: Station): boolean {
  if (a.id === b.id) return true;
  if (a.mode !== b.mode) return false;
  if (samePlace(a.point, b.point)) return true;
  if (a.mode !== 'subway') return false;
  const metroName = (point: Point): string =>
    point.name.trim().replace(/(?:[（(]地铁站[）)]|地铁站|站)$/, '').trim();
  const name = metroName(a.point);
  return name.length > 0 && name === metroName(b.point) &&
    distanceM(a.point, b.point) <= INITIAL_CANDIDATE_POLICY.stationParkingRadiusM;
}

/** Platform-independent solver. All real data comes through JourneyDataPort. */
export class JourneyPlanner {
  async plan(input: JourneyInput, candidates: CandidateSet, port: JourneyDataPort,
    policy: SearchPolicy, controls?: SearchControls): Promise<JourneyResult> {
    validateJourneyScope(input);
    return new Search(input, candidates, port, policy, controls).run();
  }
}

type SeedListener = (plans: readonly JourneyPlan[], coverage: readonly SeedCoverage[],
  routeQueries: number, candidates: CandidateSet) => boolean;
interface SearchControls {
  onSeed?: SeedListener;
  candidatePolicy?: CandidatePolicy;
  /** A single vehicle can leave the station search running during the first full round trip. */
  remainingCandidates?: Promise<CandidateSet>;
  destinationCandidates?: Promise<CandidateSet>;
  stationBatch?: Promise<CandidateSet | undefined>;
  carFacilities?: Promise<CandidateSet>;
  isCancelled?: () => boolean;
}

class Search {
  private readonly points = new Map<string, Point>();
  private readonly permissions = new Map<string, Map<Vehicle['kind'], boolean>>();
  private readonly stateKeys = new WeakMap<Label, string>();
  private readonly cache = new Map<string, Promise<RouteQuote[]>>();
  private readonly labels = new Map<string, Label[]>();
  private readonly agenda: Label[] = [];
  private readonly completed: JourneyPlan[] = [];
  private readonly planKeys = new Set<string>();
  private readonly gapGroups: DataGap[][];
  private readonly coverage: SeedCoverage[] = [];
  private routeQueries = 0;
  private seedQueries = 0;
  private expansions = 0;
  private acceptedLabels = 0;
  private seeding = false;
  private currentSeedTruncated = false;
  private truncated: boolean;
  private onSeed?: SeedListener;

  constructor(private readonly input: JourneyInput, private candidates: CandidateSet,
    private readonly port: JourneyDataPort, private readonly policy: SearchPolicy,
    private readonly controls?: SearchControls) {
    this.onSeed = controls?.onSeed;
    this.gapGroups = [candidates.gaps];
    this.truncated = false;
    this.useCandidates(candidates);
  }

  private useCandidates(candidates: CandidateSet): void {
    this.candidates = candidates;
    this.permissions.clear();
    for (const p of candidates.parking) {
      let kinds = this.permissions.get(p.point.id);
      if (!kinds) {
        kinds = new Map();
        this.permissions.set(p.point.id, kinds);
      }
      for (const permission of p.permissions) {
        kinds.set(permission.kind, kinds.get(permission.kind) === true || canPlanParking(permission));
      }
    }
    for (const point of [...candidates.points, ...this.input.points, this.input.origin, this.input.errand, this.input.personGoal]) {
      this.points.set(point.id, point);
    }
    this.gapGroups[0] = candidates.gaps;
    this.truncated ||= candidates.truncated;
  }

  private point(id: string): Point {
    const point = this.points.get(id);
    if (point === undefined) throw new Error('The route snapshot is missing a referenced point');
    return point;
  }

  private at(a: string, b: string): boolean { return samePlace(this.point(a), this.point(b)); }

  private initialState(): PositionState {
    return { phase: this.input.startPhase ?? 'outbound', personPointId: this.input.origin.id,
      vehiclePointIds: Object.fromEntries(this.input.vehicles.map(v => [v.id, v.currentPointId])) };
  }

  private snapshot(label: Label): void {
    label.actionStates.push({ actionIndex: label.actions.length - 1, phase: label.phase,
      personPointId: label.personId, vehiclePointIds: { ...label.vehicleAt } });
  }

  private markTruncated(): void {
    this.truncated = true;
    if (this.seeding) this.currentSeedTruncated = true;
  }

  private structuralKey(label: Label, personId = label.personId): string {
    return JSON.stringify([label.phase, personId,
      this.input.vehicles.map(v => [v.id, label.vehicleAt[v.id]])]);
  }

  private comparableKey(label: Label): string {
    // Only completed transitions reach the frontier/queue. Further moves copy
    // the label, so pruning and dequeue can safely reuse its exact state key.
    const cached = this.stateKeys.get(label);
    if (cached !== undefined) return cached;
    const key = JSON.stringify([this.structuralKey(label), label.earliestSec, label.uncertainClock,
      label.transitJourneysInPhase,
      label.claims.map(c => c.vehicleId + ':' + c.point.id).sort()]);
    this.stateKeys.set(label, key);
    return key;
  }

  private canPrune(a: Label, b: Label): boolean {
    const tailNoWorse = a.walkTailM === b.walkTailM ||
      (a.walkTailM !== null && b.walkTailM !== null && a.walkTailM <= b.walkTailM);
    return a.vehicleMoves <= b.vehicleMoves && a.actions.length <= b.actions.length &&
      tailNoWorse && isSubset(a.visited, b.visited) &&
      (dominates(a.totals, b.totals) || sameCosts(a.totals, b.totals));
  }

  private enqueue(label: Label): void {
    if (label.actions.length > this.policy.maxActions || label.vehicleMoves > this.policy.maxVehicleMoves) {
      this.markTruncated();
      return;
    }
    if (this.isGoal(label)) { this.record(label); return; }
    const key = this.comparableKey(label);
    const old = this.labels.get(key) ?? [];
    if (old.some(other => this.canPrune(other, label))) return;
    if (this.acceptedLabels >= this.policy.maxLabels) { this.markTruncated(); return; }
    this.labels.set(key, old.filter(other => !this.canPrune(label, other)).concat(label));
    this.agenda.push(label);
    this.acceptedLabels++;
  }

  private finishTransition(previous: Label, next: Label): Label | undefined {
    const key = this.structuralKey(next);
    if (previous.visited.has(key)) return undefined;
    if (next.actions.length > this.policy.maxActions || next.vehicleMoves > this.policy.maxVehicleMoves) {
      this.markTruncated();
      return undefined;
    }
    next.visited.add(key);
    return next;
  }

  private vehiclesHome(label: Label): boolean {
    return this.input.vehicles.every(v => this.at(label.vehicleAt[v.id], v.goalPointId));
  }

  private isGoal(label: Label): boolean {
    return label.phase === 'return' && this.at(label.personId, this.input.personGoal.id) && this.vehiclesHome(label);
  }

  private record(label: Label): void {
    const key = actionsKey(label.actions);
    if (this.planKeys.has(key)) return;
    this.planKeys.add(key);
    this.completed.push({ id: 'journey-' + (this.completed.length + 1),
      status: label.claims.length === 0 ? 'ready' : 'needsParkingConfirmation',
      actions: label.actions, totals: label.totals, parkingClaims: label.claims,
      timingNotes: label.timingNotes, personFinalPointId: label.personId,
      initialState: this.initialState(), actionStates: label.actionStates,
      vehicleFinalPointIds: { ...label.vehicleAt } });
  }

  private validQuote(quote: RouteQuote, request: RouteRequest): boolean {
    if (quote.providerId !== this.port.providerId || quote.mode !== request.mode) return false;
    // Reject malformed alternatives before truncation or ranking can hide a valid sibling.
    try {
      const points = new Map([[request.from.id, request.from], [request.to.id, request.to]]);
      if (!validQuote(quote, points) || quote.from.id !== request.from.id || quote.to.id !== request.to.id) return false;
    } catch { return false; }
    // A transit label cannot hide the walk from the actual origin to its boarding stop.
    if (!coversRouteEndpoint(quote, 'from', request.from) || !coversRouteEndpoint(quote, 'to', request.to)) return false;
    for (let i = 1; i < quote.sections.length; i++) {
      if (!samePlace(quote.sections[i - 1].to, quote.sections[i].from)) return false;
    }
    if (quote.mode === 'transit') {
      if (quote.sections.some(s => s.mode !== 'walk' && s.mode !== 'transit')) return false;
      return quote.includesAccessEgress === true && quote.sections.some(s => s.mode === 'transit');
    }
    return quote.sections.every(s => s.mode === request.mode);
  }

  private async routes(label: Label, to: Point, mode: RouteRequest['mode'],
    transitPreference?: RouteRequest['transitPreference']): Promise<RouteQuote[]> {
    const from = this.point(label.personId);
    const request: RouteRequest = { mode, from, to, phase: label.phase };
    if (mode === 'transit') request.transitPreference = transitPreference ?? 'recommended';
    if (label.earliestSec !== null) request.departureTimeSec = label.earliestSec;
    const key = JSON.stringify([this.port.providerId, mode, from.id, to.id,
      label.phase, label.earliestSec, request.transitPreference, 'cycling-x0.6-v1']);
    const cached = this.cache.get(key);
    if (cached !== undefined) return cached;
    if (this.routeQueries >= this.policy.maxRouteQueries ||
      (this.seeding && this.seedQueries >= this.policy.maxSeedRouteQueries)) {
      this.markTruncated();
      return [];
    }
    this.routeQueries++;
    if (this.seeding) this.seedQueries++;
    // Reserve both the budget and the diagnostic position before another branch can request the same leg.
    const gaps: DataGap[] = [];
    this.gapGroups.push(gaps);
    const response = this.fetchQuotes(request, gaps);
    this.cache.set(key, response);
    return response;
  }

  private async fetchQuotes(request: RouteRequest, gaps: DataGap[]): Promise<RouteQuote[]> {
    const { mode, from, to, phase } = request;
    let accepted: RouteQuote[] = [];
    try {
      const quotes = await this.port.routes(request);
      for (const quote of quotes) {
        if ((mode === 'transit' || mode === 'drive') && request.departureTimeSec !== undefined &&
          (quote.departureTimeSec ?? quote.queriedAtSec) < request.departureTimeSec) {
          gaps.push({ kind: 'time', fromPointId: from.id, toPointId: to.id, mode, phase,
            departureTimeSec: request.departureTimeSec, detail: '地图按更早的时刻返回估计，无法核实到达后的衔接。' });
          continue;
        }
        if (this.validQuote(quote, request)) accepted.push(quote);
        else gaps.push({ kind: mode === 'transit' ? 'transit-details' : 'route', pointId: to.id,
          fromPointId: from.id, toPointId: to.id, mode, phase, departureTimeSec: request.departureTimeSec,
          detail: '路线端点或必要分段资料不完整，不能作为已算完的门到门走法。' });
      }
      if (accepted.length > this.policy.maxRouteAlternatives) this.markTruncated();
      accepted = accepted.slice(0, this.policy.maxRouteAlternatives);
      if (accepted.length === 0) gaps.push({ kind: 'route', pointId: to.id,
        fromPointId: from.id, toPointId: to.id, mode, phase, departureTimeSec: request.departureTimeSec,
        detail: '该分支没有取得完整路线。' });
    } catch {
      gaps.push({ kind: 'route', pointId: to.id, fromPointId: from.id, toPointId: to.id,
        mode, phase, departureTimeSec: request.departureTimeSec,
        detail: '该分支的地图查询失败；未用模拟路段代替。' });
    }
    return accepted;
  }

  private appendTravel(next: Label, quote: RouteQuote, to: Point, vehicle?: Vehicle): void {
    const ebike = vehicle?.kind === 'ebike';
    const duration = quote.durationSec === null ? null : ebike ? Math.round(quote.durationSec * 0.6) : quote.durationSec;
    const shape = walkShape(quote);
    next.totals.travelSec = add(next.totals.travelSec, duration);
    next.totals.walkingM = add(next.totals.walkingM, quote.walkingM);
    next.totals.longestWalkM = maxKnown(next.totals.longestWalkM,
      maxKnown(shape.longestM, add(next.walkTailM, shape.leadingM)));
    next.walkTailM = shape.allWalking ? add(next.walkTailM, shape.trailingM) : shape.trailingM;
    if (quote.mode === 'transit') {
      next.totals.transitTransfers = add(next.totals.transitTransfers,
        add(quote.transfers, next.transitJourneysInPhase > 0 ? 1 : 0));
      next.transitJourneysInPhase++;
    }
    if (ebike) next.totals.cyclingM = add(next.totals.cyclingM, quote.distanceM);
    if (vehicle?.kind === 'car') next.totals.drivingM = add(next.totals.drivingM, quote.distanceM);
    const earliestDepartureOnly = next.uncertainClock && next.earliestSec !== null &&
      quote.departureTimeSec === next.earliestSec &&
      (quote.mode === 'transit' || quote.mode === 'drive');
    if (duration !== null) next.earliestSec = add(next.earliestSec, duration);
    else next.uncertainClock = true;
    if (duration === null) note(next, '行进时长存在未知，后续班次时间无法精确确定。');
    for (const match of quote.endpointMatches ?? []) {
      note(next, match.requested.name + '：地图匹配的道路/入口与选点相距约' +
        Math.round(match.offsetM) + '米（直线偏移，不是额外步行距离）；路线估时以地图返回为准。');
    }
    if (quote.mode === 'transit' && quote.departureTimeSec === undefined) {
      note(next, '公共交通为未指定准确出发时刻的查询估计，不保证具体班次。');
    }
    next.actions.push({ kind: 'travel', mode: vehicle === undefined ? quote.mode as 'walk' | 'transit' : ebike ? 'ebike' : 'drive',
      quote, durationSec: duration, vehicleId: vehicle?.id, earliestDepartureOnly: earliestDepartureOnly || undefined,
      estimate: ebike ? { source: 'cycling', factor: 0.6, rawDurationSec: quote.durationSec } : undefined });
    next.personId = to.id;
    if (vehicle !== undefined) next.vehicleAt[vehicle.id] = to.id;
    this.snapshot(next);
  }

  private async personMoves(label: Label, to: Point, mode: 'walk' | 'transit',
    transitPreference?: RouteRequest['transitPreference']): Promise<Label[]> {
    if (samePlace(this.point(label.personId), to)) return [label];
    const results: Label[] = [];
    for (const quote of await this.routes(label, to, mode, transitPreference)) {
      const next = copy(label);
      this.appendTravel(next, quote, to);
      const accepted = this.finishTransition(label, next);
      if (accepted !== undefined) results.push(accepted);
    }
    return results;
  }

  private permission(parking: ParkingPoint, vehicle: Vehicle): { allowed: boolean; needsConfirmation: boolean } {
    // Co-location removes unnecessary movement; it does not transfer parking consent to another point.
    const permitted = this.permissions.get(parking.point.id)?.get(vehicle.kind);
    return { allowed: permitted !== undefined, needsConfirmation: permitted !== true };
  }

  private async vehicleMoves(label: Label, vehicle: Vehicle, parking: ParkingPoint): Promise<Label[]> {
    if (!this.at(label.personId, label.vehicleAt[vehicle.id])) return [];
    // With no intervening personal trip or errand, parking and immediately taking the
    // same vehicle adds no task. The map provider handles that continuous road trip.
    const last = label.actions[label.actions.length - 1];
    if (last?.kind === 'park' && last.vehicleId === vehicle.id) return [];
    if (this.at(label.vehicleAt[vehicle.id], parking.point.id)) return [label];
    const permission = this.permission(parking, vehicle);
    if (!permission.allowed) return [];
    if (label.vehicleMoves >= this.policy.maxVehicleMoves) { this.markTruncated(); return []; }
    const ready = copy(label);
    ready.personId = label.vehicleAt[vehicle.id];
    if (this.input.pickupBufferSec === undefined) ready.uncertainClock = true;
    else ready.earliestSec = add(ready.earliestSec, this.input.pickupBufferSec);
    const mode = vehicle.kind === 'ebike' ? 'cycling' : 'drive';
    const results: Label[] = [];
    for (const quote of await this.routes(ready, parking.point, mode)) {
      const next = copy(ready);
      next.actions.push({ kind: 'pickup', vehicleId: vehicle.id, at: this.point(label.vehicleAt[vehicle.id]) });
      this.snapshot(next);
      this.appendTravel(next, quote, parking.point, vehicle);
      next.actions.push({ kind: 'park', vehicleId: vehicle.id, at: parking.point });
      this.snapshot(next);
      next.vehicleMoves++;
      next.totals.vehicleOperations += 2;
      const events = add(this.input.pickupBufferSec ?? null, this.input.parkBufferSec ?? null);
      next.totals.eventSec = add(next.totals.eventSec, events);
      if (this.input.parkBufferSec === undefined) next.uncertainClock = true;
      else next.earliestSec = add(next.earliestSec, this.input.parkBufferSec);
      if (events === null) note(next, '取停车耗时未定，行进估时未计入这些操作。');
      if (permission.needsConfirmation && !next.claims.some(c => c.vehicleId === vehicle.id && c.point.id === parking.point.id)) {
        next.claims.push({ vehicleId: vehicle.id, kind: vehicle.kind, point: parking.point });
      }
      const accepted = this.finishTransition(label, next);
      if (accepted !== undefined) results.push(accepted);
    }
    return results;
  }

  private errand(label: Label): Label | undefined {
    if (label.phase !== 'outbound' || !this.at(label.personId, this.input.errand.id)) return undefined;
    if (label.earliestSec !== null && this.input.returnDepartureSec !== undefined &&
      this.input.returnDepartureSec < label.earliestSec) {
      this.gapGroups.push([{ kind: 'time', pointId: this.input.errand.id, phase: 'return',
        departureTimeSec: this.input.returnDepartureSec,
        detail: '指定返程时刻早于这条走法到达办事点的时刻，不能倒拨时间生成返程。' }]);
      return undefined;
    }
    const next = copy(label);
    next.phase = 'return';
    next.personId = this.input.errand.id;
    if (this.input.returnDepartureSec !== undefined) {
      next.earliestSec = this.input.returnDepartureSec;
      next.uncertainClock = false;
      if (label.earliestSec === null || label.uncertainClock) note(next, '去程到达时刻仍不确定，请核对能否按指定时间返程。');
    } else {
      next.uncertainClock = true;
      note(next, '办事耗时未定，返程班次需在办完时核对。');
    }
    next.walkTailM = 0;
    next.transitJourneysInPhase = 0;
    next.actions.push({ kind: 'errand', at: this.input.errand });
    this.snapshot(next);
    return this.finishTransition(label, next);
  }

  private async personOptions(label: Label, to: Point, transitOnly = false): Promise<Label[]> {
    if (this.at(label.personId, to.id)) return [label];
    const queries = [this.personMoves(label, to, 'transit'), this.personMoves(label, to, 'transit', 'subway')];
    if (!transitOnly) queries.push(this.personMoves(label, to, 'walk'));
    return (await Promise.all(queries)).flat();
  }

  /** Keep multiple prefixes until the return and vehicle finish are actually attached. */
  private seedFrontier(candidates: Label[], limit = this.policy.maxSeedPrefixes, keepModes = false): Label[] {
    let frontier: Label[] = [];
    const exact = new Set<string>();
    for (const label of candidates) {
      const stateKey = this.comparableKey(label);
      const exactKey = stateKey + '/' + actionsKey(label.actions);
      if (exact.has(exactKey)) continue;
      exact.add(exactKey);
      if (frontier.some(other => this.comparableKey(other) === stateKey && this.canPrune(other, label))) continue;
      frontier = frontier.filter(other => this.comparableKey(other) !== stateKey || !this.canPrune(label, other));
      frontier.push(label);
    }
    if (frontier.length <= limit) return frontier;
    this.markTruncated();
    // A capacity limit is explicit approximation, not proof that a partial fastest path is best.
    const basis = chooseTimeBasis(frontier.map(label => label.totals));
    const axes: Array<(label: Label) => Quantity> = [
      label => comparisonTime(label.totals, basis),
      label => label.totals.walkingM,
      label => label.totals.longestWalkM,
      label => label.totals.transitTransfers,
      label => label.totals.vehicleOperations
    ];
    const ranked = axes.map(axis => frontier.slice().sort((a, b) => {
      const av = axis(a) ?? Infinity;
      const bv = axis(b) ?? Infinity;
      return av === bv ? 0 : av - bv;
    }));
    const selected: Label[] = [];
    if (keepModes && limit > 0) {
      // Many departures with the same modes must not crowd out the only
      // walking connection or the only transfer via the person's goal.
      const modes = new Set<string>();
      for (const label of ranked[0]) {
        const key = label.actions.map(a => a.kind === 'travel' ? a.mode : a.kind).join('/');
        if (modes.has(key)) continue;
        modes.add(key);
        selected.push(label);
        if (selected.length === limit) break;
      }
    }
    for (let rank = 0; rank < frontier.length && selected.length < limit; rank++) {
      for (const order of ranked) {
        const label = order[rank];
        if (!selected.includes(label)) selected.push(label);
        if (selected.length === limit) break;
      }
    }
    return selected;
  }

  private async extendSeed(frontier: Label[], operation: (label: Label) => Promise<Label[]>, keepModes = false): Promise<Label[]> {
    return this.seedFrontier((await Promise.all(frontier.map(operation))).flat(), this.policy.maxSeedPrefixes, keepModes);
  }

  /** Prioritize one continuation without pruning the other quotes from the ordinary search. */
  private quickest(labels: Label[]): Label | undefined {
    let best: Label | undefined;
    for (const label of labels) {
      if (!best || (label.totals.travelSec ?? Infinity) < (best.totals.travelSec ?? Infinity)) best = label;
    }
    return best;
  }

  /** Only the two direct moves are prescribed. Use normal requests, transition checks and clocks. */
  private directOrder(order: Vehicle[], errandAfter: number, walkOnly: boolean): DirectStep[] {
    const approach = async (from: Label, to: Point): Promise<Label | undefined> =>
      this.quickest(walkOnly ? await this.personMoves(from, to, 'walk') : await this.personOptions(from, to));
    const steps: DirectStep[] = [];
    for (let i = 0; i <= order.length; i++) {
      if (i === errandAfter) {
        steps.push(label => approach(label, this.input.errand));
        steps.push(async label => this.errand(label));
      }
      if (i === order.length) break;
      const vehicle = order[i];
      steps.push(async label => {
        const start = label.vehicleAt[vehicle.id];
        // An order that reaches the errand here must process it before picking up a car or bike.
        if (label.phase === 'outbound' &&
          (this.at(label.personId, this.input.errand.id) || this.at(start, this.input.errand.id))) return undefined;
        return approach(label, this.point(start));
      });
      steps.push(async label => {
        const goal = this.candidates.parking.find(p => p.point.id === vehicle.goalPointId);
        return goal && this.quickest(await this.vehicleMoves(label, vehicle, goal));
      });
    }
    steps.push(label => approach(label, this.input.personGoal));
    return steps;
  }

  /** Reserve requests in stable rounds. A fast response must not buy a branch more of the shared budget. */
  private async followOrders(initial: Label, orders: DirectStep[][]): Promise<void> {
    let labels: Array<Label | undefined> = orders.map(() => initial);
    for (let i = 0; i < orders[0].length; i++) {
      checkPlanningActive(this.controls?.isCancelled);
      labels = await Promise.all(labels.map((label, k) => label && orders[k][i](label)));
    }
    checkPlanningActive(this.controls?.isCancelled);
    for (const label of labels) if (label && this.isGoal(label)) this.enqueue(label);
  }

  /** Keep both pickup orders reachable before optional stops consume the query budget. */
  private async seedVehicleOrders(initial: Label): Promise<void> {
    const moving = this.input.vehicles.filter(v => !this.at(v.currentPointId, v.goalPointId));
    if (moving.length !== 2) return;
    const orders = [moving, moving.slice().reverse()];
    const split = (order: Vehicle[]): number => {
      if (initial.phase === 'return') return -1;
      return this.at(initial.personId, this.input.errand.id) || this.at(order[0].currentPointId, this.input.errand.id) ? 0 : 1;
    };
    // Two vehicles and one errand bound this to at most 6 walk-only chains (6 requests each)
    // and 2 multimodal chains (14 each) before cache hits. All use the existing seed limits.
    this.seeding = true;
    await this.followOrders(initial, orders.map(order => this.directOrder(order, split(order), true)));
    const alternatives = orders.map(order => this.directOrder(order, split(order), false));
    for (const order of orders) {
      if (split(order) !== 1) continue;
      alternatives.push(this.directOrder(order, 0, true), this.directOrder(order, 2, true));
    }
    await this.followOrders(initial, alternatives);
    this.seeding = false;
  }

  private gatewayChoices(vehicle: Vehicle, firstId?: string): ParkingPoint[] {
    const start = this.point(vehicle.currentPointId);
    const gateways = this.candidates.parking.filter(p => p.stationIds.length > 0 &&
      this.permission(p, vehicle).allowed && !samePlace(p.point, start));
    const chosen = (p: ParkingPoint): boolean => p.permissions.some(rule =>
      rule.kind === vehicle.kind && rule.confirmed && rule.evidence === 'user-confirmed');
    const priority = (p: ParkingPoint): number => {
      if (chosen(p)) return 0;
      // A home address linked by proximity shouldn't displace the actual station entrance.
      return vehicle.kind === 'ebike' && p.source === 'known' ? 2 : 1;
    };
    gateways.sort((a, b) => priority(a) - priority(b) || distanceM(start, a.point) - distanceM(start, b.point));
    const selected: ParkingPoint[] = [];
    const served = new Set<string>();
    const byId = new Map(this.candidates.stations.map(station => [station.id, station]));
    const stationMatch = (p: ParkingPoint, test: (station: Station) => boolean): boolean =>
      p.stationIds.some(id => {
        const station = byId.get(id);
        return station !== undefined && test(station);
      });
    const distinct = (p: ParkingPoint): boolean => !p.stationIds.every(id => served.has(id)) &&
      !selected.some(other => samePlace(other.point, p.point));
    const take = (p: ParkingPoint | undefined): void => {
      if (p === undefined || selected.includes(p) || selected.length >= this.policy.seedGatewaysPerVehicle) return;
      selected.push(p);
      for (const id of p.stationIds) {
        served.add(id);
        const station = byId.get(id);
        if (station) {
          for (const alias of byId.values()) {
            if (sameAccessStation(station, alias)) served.add(alias.id);
          }
        }
      }
    };
    if (firstId) take(gateways.find(p => p.point.id === firstId));
    take(gateways.find(chosen));
    // Preserve the boarding points found by outbound transit and a nearby metro
    // alternative even when several bus stops are closer in straight-line distance.
    if (vehicle.kind === 'ebike') {
      const cover = (matches: (station: Station) => boolean): void => {
        if (!selected.some(p => stationMatch(p, matches))) take(gateways.find(p => distinct(p) && stationMatch(p, matches)));
      };
      cover(station => station.outboundBoarding === true);
      cover(station => station.outboundBoarding === true && station.mode === 'subway');
      cover(station => station.source === 'nearby' && station.mode === 'subway');
    }
    for (const parking of gateways) if (distinct(parking)) take(parking);
    // Spare slots can compare distinct parking locations at the same station.
    for (const parking of gateways) take(parking);
    if (gateways.length > selected.length) this.markTruncated();
    return selected;
  }

  /** Station seeds combine outbound and return alternatives while retaining the same parked vehicle. */
  private async seedGateways(initial: Label, firstId?: string): Promise<void> {
    const remaining = (v: Vehicle): ParkingPoint[] => this.gatewayChoices(v, firstId)
      .filter(p => p.point.id !== firstId);
    const vehicleOrder = this.input.vehicles.slice().sort((a, b) =>
      distanceM(this.input.origin, this.point(a.currentPointId)) -
      distanceM(this.input.origin, this.point(b.currentPointId)));
    // The vehicle in hand gets its normal seed budget before any vehicle already at its goal.
    const preferred = vehicleOrder.find(v => this.at(initial.personId, v.currentPointId) &&
      !this.at(v.currentPointId, v.goalPointId) &&
      vehicleOrder.every(other => other.id === v.id || this.at(other.currentPointId, other.goalPointId)));
    this.seeding = true;
    if (vehicleOrder.length === 1 && !this.input.resuming && this.input.returnDepartureSec === undefined) {
      const vehicle = vehicleOrder[0];
      const stops = remaining(vehicle);
      while (stops.length) {
        const room = Math.min(this.policy.maxRouteQueries - this.routeQueries,
          this.policy.maxSeedRouteQueries - this.seedQueries);
        const goal = this.candidates.parking.find(p => p.point.id === vehicle.goalPointId);
        // Give the first usable connection its own latency path. Only then
        // batch independent approaches to other stops under the SDK cap.
        if (stops.length > 1 && room >= 12 * stops.length && goal && this.coverage.some(s => s.outcome === 'complete') &&
          this.at(initial.personId, vehicle.currentPointId) && goal.point.id === this.input.personGoal.id &&
          stops.every(p => !this.at(p.point.id, goal.point.id) && !this.at(p.point.id, this.input.errand.id))) {
          await this.connectStops(initial, vehicle, stops, goal);
          break;
        }
        const next = stops.shift()!;
        await this.seedGateway(initial, vehicle, next, stops.length + 1);
      }
      this.seeding = false;
      return;
    }
    if (preferred) {
      const stops = remaining(preferred);
      for (const [i, parking] of stops.entries()) await this.seedGateway(initial, preferred, parking, stops.length - i);
    }
    if (this.controls?.carFacilities) {
      this.useCandidates(await this.controls.carFacilities);
      checkPlanningActive(this.controls.isCancelled);
    }
    const groups = vehicleOrder.filter(vehicle => vehicle !== preferred)
      .map(vehicle => remaining(vehicle).map(parking => ({ vehicle, parking })));
    for (let row = 0; row < this.policy.seedGatewaysPerVehicle; row++) {
      for (const group of groups) {
        if (group[row]) await this.seedGateway(initial, group[row].vehicle, group[row].parking, group.length - row);
      }
    }
    this.seeding = false;
  }

  /** Each wave reserves in station order before observing any replies. Divide
   * the next wave's capacity among live stops, giving unused slots back to
   * stops with alternatives. Never swap the vehicle between two branches. */
  private async connectStops(initial: Label, vehicle: Vehicle, stops: ParkingPoint[], goal: ParkingPoint): Promise<void> {
    const room = (): number => Math.min(this.policy.maxRouteQueries - this.routeQueries,
      this.policy.maxSeedRouteQueries - this.seedQueries);
    const divide = (groups: Label[][], cost: number): Label[][] => {
      const slots = groups.map(() => 0);
      let budget = Math.floor(room() / cost);
      for (let row = 0; budget > 0 && row < this.policy.maxSeedPrefixes; row++) {
        for (let i = 0; i < groups.length && budget > 0; i++) {
          if (groups[i].length > row) { slots[i]++; budget--; }
        }
      }
      return groups.map((group, i) => group.length <= slots[i] ? group : this.seedFrontier(group, slots[i]));
    };
    this.currentSeedTruncated = false;
    checkPlanningActive(this.controls?.isCancelled);
    const rides = await Promise.all(stops.map(stop => this.extendSeed([initial], w => this.vehicleMoves(w, vehicle, stop))));
    checkPlanningActive(this.controls?.isCancelled);
    const arrivals = await Promise.all(divide(rides, 5).map(group => this.extendSeed(group,
      w => this.personOptions(w, this.input.errand, true))));
    const returns = arrivals.map(group => this.seedFrontier(group.flatMap(w => {
      const next = this.errand(w);
      return next ? [next] : [];
    })));
    checkPlanningActive(this.controls?.isCancelled);
    const pickups = await Promise.all(divide(returns, 4).map((group, i) => this.extendSeed(group,
      w => this.personOptions(w, stops[i].point, true))));
    checkPlanningActive(this.controls?.isCancelled);
    const finishes = await Promise.all(divide(pickups, 1).map(group => this.extendSeed(group,
      w => this.vehicleMoves(w, vehicle, goal))));
    for (const [i, labels] of finishes.entries()) this.recordGateway(vehicle, stops[i], labels);
  }

  private async seedGateway(initial: Label, vehicle: Vehicle, parking: ParkingPoint, stopsLeft: number): Promise<void> {
    checkPlanningActive(this.controls?.isCancelled);
    // As in the main search, handle the errand on arrival, before leaving for another stop.
    if (this.at(initial.personId, this.input.errand.id) || this.at(vehicle.currentPointId, this.input.errand.id)) return;
    this.currentSeedTruncated = false;
    const start = this.point(vehicle.currentPointId);
    // Divide unused station queries among the remaining stops. Recompute after
    // each stop so cache hits and empty responses benefit subsequent stations.
    const fair = this.input.vehicles.length === 1 && !this.input.resuming &&
      this.at(initial.personId, start.id) && this.at(vehicle.goalPointId, this.input.personGoal.id) &&
      !this.at(parking.point.id, vehicle.goalPointId);
    const share = Math.floor(Math.min(this.policy.maxSeedRouteQueries - this.seedQueries,
      this.policy.maxRouteQueries - this.routeQueries) / stopsLeft);
    const end = this.seedQueries + share;
    const reserve = (labels: Label[], perPrefix: number): Label[] => {
      if (!fair || share < 6) return labels;
      const capacity = Math.max(1, Math.floor((end - this.seedQueries) / perPrefix));
      return labels.length <= capacity ? labels : this.seedFrontier(labels, capacity);
    };
    let frontier = await this.extendSeed([initial], label => this.personOptions(label, start));
    frontier = await this.extendSeed(frontier, label => this.vehicleMoves(label, vehicle, parking));
    // Each prefix needs two transit preferences per direction plus a ride home.
    frontier = reserve(frontier, 5);
    frontier = await this.extendSeed(frontier, label => this.personOptions(label, this.input.errand, true));
    frontier = this.seedFrontier(frontier.flatMap(label => {
      const after = this.errand(label);
      return after === undefined ? [] : [after];
    }));
    if (this.input.returnDepartureSec === undefined) frontier = reserve(frontier, 4);
    frontier = await this.extendSeed(frontier, async label => {
      if (this.at(label.vehicleAt[vehicle.id], vehicle.goalPointId)) return [label];
      return this.personOptions(label, this.point(label.vehicleAt[vehicle.id]), true);
    });
    frontier = reserve(frontier, 1);
    frontier = await this.extendSeed(frontier, async label => {
      if (this.at(label.vehicleAt[vehicle.id], vehicle.goalPointId)) return [label];
      const goal = this.candidates.parking.find(p => p.point.id === vehicle.goalPointId);
      if (goal === undefined) {
        this.gapGroups.push([{ kind: 'parking', pointId: vehicle.goalPointId, vehicleKind: vehicle.kind,
          detail: '车辆归处未列入可停候选，不能完成返程收尾。' }]);
        return [];
      }
      return this.vehicleMoves(label, vehicle, goal);
    });
    frontier = await this.extendSeed(frontier, async label => this.vehiclesHome(label)
      ? this.personOptions(label, this.input.personGoal) : [label]);
    this.recordGateway(vehicle, parking, frontier);
  }

  private recordGateway(vehicle: Vehicle, parking: ParkingPoint, frontier: Label[]): void {
    const complete = frontier.filter(label => this.isGoal(label)).length;
    const previousCount = this.completed.length;
    for (const label of frontier) this.enqueue(label);
    this.coverage.push({ vehicleId: vehicle.id, parkingPointId: parking.point.id,
      outcome: complete > 0 ? 'complete' : frontier.length > 0 ? 'needs-other-vehicle-finish'
        : this.currentSeedTruncated ? 'budget' : 'missing-route',
      completePlans: complete, continuations: frontier.length - complete,
      truncated: this.currentSeedTruncated });
    // IDs and final positions exist at this point. The rest of this run still
    // uses the same queue, budget and candidate order, whether anyone listens or not.
    checkPlanningActive(this.controls?.isCancelled);
    this.publishNew(previousCount);
  }

  private publishNew(previousCount: number): void {
    checkPlanningActive(this.controls?.isCancelled);
    if (this.onSeed && this.completed.length > previousCount &&
      this.onSeed(this.completed, this.coverage, this.routeQueries, this.candidates)) this.onSeed = undefined;
    checkPlanningActive(this.controls?.isCancelled);
  }

  /** Consume the first station slot while the remaining sites are still being
   * retrieved. The full merge later reuses this exact parking ID and budget. */
  private async firstStation(initial: Label, car: Vehicle): Promise<string | undefined> {
    if (!this.controls?.stationBatch || !this.controls.remainingCandidates ||
      this.policy.seedGatewaysPerVehicle < 1 || this.policy.maxSeedRouteQueries < 6 * this.policy.seedGatewaysPerVehicle ||
      this.policy.maxRouteQueries < this.policy.maxSeedRouteQueries + 16) return;
    const early = await this.controls.stationBatch;
    checkPlanningActive(this.controls.isCancelled);
    if (!early) return;
    this.useCandidates(early);
    const first = this.gatewayChoices(car).find(p => !this.permission(p, car).needsConfirmation &&
      !this.at(p.point.id, car.goalPointId));
    if (!first) return;
    this.seeding = true;
    await this.seedGateway(initial, car, first, this.policy.seedGatewaysPerVehicle);
    this.seeding = false;
    return first.point.id;
  }

  /** Only a well covered, ordinary single-vehicle search may skip the open
   * ended expansion. Count actual, replayable journeys, not raw map replies. */
  private coveredStops(vehicle: Vehicle): boolean {
    if (this.coverage.length < INITIAL_SEARCH_POLICY.seedGatewaysPerVehicle ||
      this.coverage.some(stop => stop.outcome !== 'complete') || this.input.returnDepartureSec !== undefined ||
      this.input.knownParking.some(p => p.point.id !== vehicle.currentPointId && p.point.id !== vehicle.goalPointId &&
        p.permissions.some(rule => rule.kind === vehicle.kind && rule.confirmed) &&
        !this.coverage.some(stop => stop.parkingPointId === p.point.id))) return false;
    const transfer = new Set<string>();
    const direct = new Set<string>();
    let transit = false;
    for (const plan of this.completed) {
      if (plan.status !== 'ready' || excessiveWalking(plan) || plan.totals.travelSec === null ||
        !auditJourney(this.input, this.candidates, plan).passed) continue;
      const park = plan.actions.find(a => a.kind === 'park');
      if (park?.kind === 'park' && this.coverage.some(s => s.parkingPointId === park.at.id) &&
        plan.actions.some(a => a.kind === 'travel' && a.mode === 'transit')) transfer.add(park.at.id);
      const kind = decisionKind(plan, this.input);
      if (kind === 'noMoveTransit') transit = true;
      if ((kind === 'carRoad' || kind === 'bikeRoad') && park?.kind === 'park') direct.add(park.at.id);
    }
    return transfer.size >= 3 && (vehicle.kind === 'ebike' ? direct.size > 0 :
      direct.size >= 3 && (!this.at(vehicle.currentPointId, vehicle.goalPointId) || transit));
  }

  /** Close existing outbound prefixes in stable rounds. Keep distinct arrival
   * times: a later train may connect to a much better return service. */
  private async closeReturns(initial: Label, vehicle: Vehicle): Promise<boolean> {
    const goal = this.candidates.parking.find(p => p.point.id === vehicle.goalPointId);
    if (!goal) return false;
    const moving = !this.vehiclesHome(initial);
    const delivered = moving ? this.quickest(await this.vehicleMoves(initial, vehicle, goal)) : initial;
    if (!delivered) return false;
    const after = (ways: Label[]): Label[] =>
      this.seedFrontier(ways.flatMap(w => {
        const next = this.errand(w);
        return next ? [next] : [];
      }));
    const [deliveredWays, personalWays] = await Promise.all([
      this.personOptions(delivered, this.input.errand),
      moving ? this.personOptions(initial, this.input.errand) : []
    ]);
    const collect = after(personalWays);
    const origin = this.point(vehicle.currentPointId);
    const end = this.input.personGoal;
    const quickest = this.quickest(collect);
    checkPlanningActive(this.controls?.isCancelled);
    const [sent, back, viaEnd] = await Promise.all([
      this.extendSeed(after(deliveredWays), w => this.personOptions(w, end), true),
      this.extendSeed(collect, w => this.personOptions(w, origin), true),
      quickest ? this.personOptions(quickest, end) : []
    ]);
    // A transfer via the final destination can beat a long trip directly to
    // the parked vehicle. Reaching the person goal alone cannot finish a trip.
    const transfer = this.quickest(viaEnd);
    checkPlanningActive(this.controls?.isCancelled);
    const detour = transfer ? await this.personOptions(transfer, origin) : [];
    checkPlanningActive(this.controls?.isCancelled);
    const pickups = this.seedFrontier([...back, ...detour], this.policy.maxSeedPrefixes, true);
    const collected = await this.extendSeed(pickups, w => this.vehicleMoves(w, vehicle, goal), true);
    checkPlanningActive(this.controls?.isCancelled);
    const record = (paths: Label[]): boolean => {
      const start = this.completed.length;
      for (const w of paths) if (this.isGoal(w)) this.enqueue(w);
      return this.completed.slice(start).some(p => p.status === 'ready' && p.totals.travelSec !== null &&
        !excessiveWalking(p) && auditJourney(this.input, this.candidates, p).passed);
    };
    const deliveredOk = record(sent);
    const retrievedOk = record(collected);
    return moving ? deliveredOk && retrievedOk : true;
  }

  /** Spend the ordinary budget on a few complete alternatives before broadening the queue.
   * All paths go through the same transition checks, route cache and final plan ID allocator. */
  private async firstRoundTrip(initial: Label, vehicle: Vehicle): Promise<void> {
    const errand = this.input.errand;
    if (vehicle.kind === 'car') {
      if (!this.vehiclesHome(initial)) return;
      const first = this.quickest(await this.personOptions(initial, errand, true));
      const after = first && this.errand(first);
      checkPlanningActive(this.controls?.isCancelled);
      if (after) for (const next of await this.personOptions(after, this.input.personGoal, true)) {
        if (this.isGoal(next)) this.enqueue(next);
      }
    } else {
      if (!this.at(initial.personId, vehicle.currentPointId) || !this.at(vehicle.goalPointId, this.input.personGoal.id)) return;
      const stop = this.candidates.parking.find(p => p.point.id === errand.id);
      const goal = this.candidates.parking.find(p => p.point.id === vehicle.goalPointId);
      if (!stop || !goal) return;
      const first = this.quickest(await this.vehicleMoves(initial, vehicle, stop));
      const after = first && this.errand(first);
      checkPlanningActive(this.controls?.isCancelled);
      if (after) for (const next of await this.vehicleMoves(after, vehicle, goal)) {
        if (this.isGoal(next)) this.enqueue(next);
      }
    }
    this.publishNew(0);
  }

  /** Advance the same parking site through all four legs. Aim for one complete
   * itinerary per site before exploring different arrivals at the same site. */
  private async driveRoundTrips(initial: Label, car: Vehicle, attempted: Set<string>, confirmedOnly: boolean): Promise<void> {
    const errand = this.input.errand;
    if (!this.at(initial.personId, car.currentPointId) || !this.at(car.goalPointId, this.input.personGoal.id) ||
      this.at(car.currentPointId, errand.id)) return;
    const goal = this.candidates.parking.find(p => p.point.id === car.goalPointId);
    if (!goal) return;
    const policy = this.controls?.candidatePolicy ?? INITIAL_CANDIDATE_POLICY;
    const remaining = Math.min(policy.destinationParkingPerKind, INITIAL_CANDIDATE_POLICY.destinationParkingPerKind) - attempted.size;
    if (remaining <= 0) return;
    const lots = this.candidates.parking.filter(p => !attempted.has(p.point.id) && this.permission(p, car).allowed &&
      (!confirmedOnly || !this.permission(p, car).needsConfirmation) &&
      !this.at(p.point.id, car.currentPointId) && !this.at(p.point.id, car.goalPointId) &&
      (p.source === 'destination' || distanceM(p.point, errand) <= policy.destinationParkingRadiusM));
    lots.sort((a, b) => Number(this.permission(a, car).needsConfirmation) - Number(this.permission(b, car).needsConfirmation) ||
      Number(b.source === 'destination') - Number(a.source === 'destination') ||
      distanceM(a.point, errand) - distanceM(b.point, errand));
    const selected = lots.slice(0, remaining);
    if (!selected.length) return;
    for (const lot of selected) attempted.add(lot.point.id);
    const before = this.completed.length;
    const orders: DirectStep[][] = selected.map(lot => [
      async label => this.quickest(await this.vehicleMoves(label, car, lot)),
      async label => this.quickest(await this.personMoves(label, errand, 'walk')),
      async label => this.errand(label),
      async label => this.quickest(await this.personMoves(label, lot.point, 'walk')),
      async label => this.quickest(await this.vehicleMoves(label, car, goal))
    ]);
    await this.followOrders(initial, orders);
    this.publishNew(before);
  }

  private personalMoves(current: Label): Promise<Label[]>[] {
    // Leaving the only vehicle here would require coming back to precisely the
    // same person/vehicle state before the vehicle could reach its goal.
    if (current.phase === 'return' && this.input.vehicles.length === 1) {
      const only = this.input.vehicles[0];
      if (current.personId === current.vehicleAt[only.id] && !this.at(current.personId, only.goalPointId)) return [];
    }
    const destination = current.phase === 'outbound' ? this.input.errand : this.input.personGoal;
    const targets = new Map<string, Point>([[destination.id, destination]]);
    for (const vehicle of this.input.vehicles) {
      const position = this.point(current.vehicleAt[vehicle.id]);
      targets.set(position.id, position);
    }
    const moves: Promise<Label[]>[] = [];
    for (const target of targets.values()) {
      if (this.at(current.personId, target.id)) continue;
      // finishTransition would reject the same visit for every possible quote.
      if (current.visited.has(this.structuralKey(current, target.id))) continue;
      moves.push(this.personOptions(current, target));
    }
    return moves;
  }

  /** Only consecutive labels whose successors cannot supersede one another
   * in the pending block. Enqueue in input order, independent of reply timing. */
  private independentBlock(label: Label): 'approach' | 'retrieve' | 'finish' | undefined {
    if (this.input.vehicles.length !== 1 || this.input.resuming || this.input.startPhase === 'return') return;
    const vehicle = this.input.vehicles[0];
    const last = label.actions[label.actions.length - 1];
    if (label.phase === 'outbound') {
      if (last?.kind === 'park' && last.vehicleId === vehicle.id && !this.at(label.personId, this.input.errand.id)) return 'approach';
    } else if (last?.kind === 'errand' && !this.at(label.personId, label.vehicleAt[vehicle.id])) {
      return 'approach';
    } else if (label.personId === this.input.personGoal.id && !this.at(label.personId, label.vehicleAt[vehicle.id])) {
      // The only remaining personal target is the parked vehicle. Keep the
      // detour: a transfer through the goal can still be the fastest pickup.
      return 'retrieve';
    } else if (label.personId === label.vehicleAt[vehicle.id] && !this.at(label.personId, vehicle.goalPointId) &&
      vehicle.goalPointId === this.input.personGoal.id) return 'finish';
  }

  private nextMoves(current: Label, single: Vehicle | undefined): Promise<Label[]>[] {
    const moves = this.personalMoves(current);
    for (const vehicle of this.input.vehicles) {
      if (!this.at(current.personId, current.vehicleAt[vehicle.id])) continue;
      for (const parking of this.candidates.parking) {
        if (this.at(current.vehicleAt[vehicle.id], parking.point.id)) continue;
        // A lone vehicle parked elsewhere after the errand would have to be
        // picked up immediately or revisit the same parked state.
        if (single && current.phase === 'return' && !this.at(parking.point.id, vehicle.goalPointId)) continue;
        moves.push(this.vehicleMoves(current, vehicle, parking));
      }
    }
    return moves;
  }

  async run(): Promise<JourneyResult> {
    const initial: Label = { personId: this.input.origin.id,
      vehicleAt: Object.fromEntries(this.input.vehicles.map(v => [v.id, v.currentPointId])),
      phase: this.input.startPhase ?? 'outbound', earliestSec: this.input.outboundDepartureSec ?? null, uncertainClock: false,
      actions: [], actionStates: [], totals: zeros(), claims: [], timingNotes: [], visited: new Set(),
      vehicleMoves: 0, walkTailM: 0, transitJourneysInPhase: 0 };
    initial.visited.add(this.structuralKey(initial));
    const single = initial.phase === 'outbound' && !this.input.resuming && this.input.vehicles.length === 1 &&
      !this.at(initial.personId, this.input.errand.id) && !this.at(this.input.errand.id, this.input.personGoal.id)
      ? this.input.vehicles[0] : undefined;
    if (single) await this.firstRoundTrip(initial, single);
    const attempted = new Set<string>();
    if (single?.kind === 'car' && this.controls?.destinationCandidates) {
      this.useCandidates(await this.controls.destinationCandidates);
      checkPlanningActive(this.controls.isCancelled);
      await this.driveRoundTrips(initial, single, attempted, true);
    }
    const firstId = single?.kind === 'car' ? await this.firstStation(initial, single) : undefined;
    if (this.controls?.remainingCandidates) {
      this.useCandidates(await this.controls.remainingCandidates);
      checkPlanningActive(this.controls.isCancelled);
    }
    if (single?.kind === 'car') await this.driveRoundTrips(initial, single, attempted, false);
    await this.seedVehicleOrders(initial);
    if (initial.phase === 'outbound') await this.seedGateways(initial, firstId);
    const covered = single && this.at(initial.personId, single.currentPointId) &&
      this.at(this.input.personGoal.id, single.goalPointId) && this.coveredStops(single) &&
      await this.closeReturns(initial, single);
    if (!covered && single?.kind === 'ebike' && this.at(initial.personId, single.currentPointId) &&
      this.at(single.goalPointId, this.input.personGoal.id) && !this.at(single.currentPointId, single.goalPointId)) {
      await this.followOrders(initial, [this.directOrder([single], 1, false), this.directOrder([single], 0, false)]);
    }
    if (covered) this.markTruncated();
    else this.enqueue(initial);
    while (this.agenda.length > 0 && this.expansions < this.policy.maxExpansions) {
      checkPlanningActive(this.controls?.isCancelled);
      const current = this.agenda.shift()!;
      // A dominated label may still be in the queue; do not spend calls expanding it again.
      if (!(this.labels.get(this.comparableKey(current)) ?? []).includes(current)) continue;
      this.expansions++;
      const afterErrand = this.errand(current);
      if (current.phase === 'outbound' && this.at(current.personId, this.input.errand.id)) {
        if (afterErrand !== undefined) this.enqueue(afterErrand);
        // Reaching the sole errand point completes the outbound phase. Do not also
        // generate branches that leave it without doing the requested errand.
        continue;
      }
      const block = single && this.routeQueries < this.policy.maxRouteQueries && this.independentBlock(current);
      if (block) {
        const batch = [current];
        while (batch.length < 8 && this.agenda.length && this.expansions < this.policy.maxExpansions) {
          const upcoming = this.agenda[0];
          if (upcoming.phase !== current.phase || this.independentBlock(upcoming) !== block) break;
          this.agenda.shift();
          if (!(this.labels.get(this.comparableKey(upcoming)) ?? []).includes(upcoming)) continue;
          this.expansions++;
          batch.push(upcoming);
        }
        const blocks = await Promise.all(batch.map(label => Promise.all(this.nextMoves(label, single))));
        checkPlanningActive(this.controls?.isCancelled);
        for (const group of blocks) for (const siblings of group) for (const next of siblings) this.enqueue(next);
        continue;
      }
      const moves = this.nextMoves(current, single);
      for (const siblings of await Promise.all(moves)) for (const next of siblings) this.enqueue(next);
    }
    if (this.agenda.length > 0) this.markTruncated();
    if (this.truncated) this.gapGroups.push([{ kind: 'budget', detail: '候选或搜索达到预算，只代表已完成分支，不能宣称全局最优。' }]);
    const comparisonTimeBasis = chooseTimeBasis(this.completed.map(plan => plan.totals));
    return { plans: this.completed, representatives: selectRepresentatives(this.completed, comparisonTimeBasis),
      gaps: this.gapGroups.flat(), seedCoverage: this.coverage, routeQueries: this.routeQueries,
      expansions: this.expansions, truncated: this.truncated, comparisonTimeBasis };
  }
}
