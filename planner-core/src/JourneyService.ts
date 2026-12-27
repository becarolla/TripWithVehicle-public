import { CandidatePolicy, CandidateSet, DirectDriveReference, JourneyDataPort, JourneyInput, JourneyPlan, JourneyResult, ParkingPermission, RouteQuote, RouteRequest,
  Point, SearchPolicy, SeedCoverage, checkPlanningActive, restrictedCarFacility } from './contracts';
import { discoverForPlanning, INITIAL_CANDIDATE_POLICY } from './CandidateDiscovery';
import { INITIAL_SEARCH_POLICY, JourneyPlanner, sameAccessStation } from './JourneyPlanner';
import { addDecisionChoices, addRoundTripTradeoff, chooseTimeBasis, decisionKind, directBikeRoundTrip,
  directDriveReference, selectRepresentatives } from './Comparison';
import { prepareJourneyInput } from './Input';
import { auditJourney } from './auditJourney';
import { presentJourneys, PlanPresentation } from './JourneyPresentation';
import { INITIAL_QUERY_BUDGET, QueryBudget, QueryCounts, SessionDataPort } from './SessionDataPort';
import { samePlace } from './location';
import { coversRouteEndpoint } from './RouteEndpoints';
import { validQuote } from './RouteIntegrity';

export type DrivingReferenceLookup = () => Promise<DirectDriveReference | undefined>;

export interface PlanningOptions {
  candidatePolicy?: CandidatePolicy;
  searchPolicy?: SearchPolicy;
  queryBudget?: QueryBudget;
  onStage?: (stage: 'input' | 'discovery' | 'search' | 'audit' | 'presentation') => void;
  /** First audited, executable round trip from this search. */
  onFirstReady?: (journey: PlannedJourney) => void | Promise<void>;
  /** Once, when a distinct decision is available alongside the original first choice. */
  onComparisonReady?: (journey: PlannedJourney) => void | Promise<void>;
  /** Publishes the audited representative set before optional direct-drive lookup. */
  onPrimaryReady?: (journey: PlannedJourney) => void | Promise<void>;
  /** The application starts this optional lookup only after publishing its usable, saved result. */
  deferDrivingReference?: (lookup: DrivingReferenceLookup) => void;
  isCancelled?: () => boolean;
}
export interface PlannedJourney {
  version: 2;
  preview?: true;
  choiceVersion?: number;
  input: JourneyInput;
  candidates: CandidateSet;
  result: JourneyResult;
  presentations: PlanPresentation[];
  queries: QueryCounts;
  audit: { checked: number; accepted: number; rejected: Array<{ planId: string; reasons: string[] }> };
}

const CHOICE_VERSION = 3;

function updateChoices(result: JourneyResult): void {
  result.representatives = selectRepresentatives(result.plans, result.comparisonTimeBasis);
  if (result.plans.length && !result.representatives.length) {
    result.recommendationNotice = '目前算出的走法都包含较长步行（连续至少 5 公里或整趟至少 10 公里），暂无适合日常出行的推荐方案。';
  } else {
    delete result.recommendationNotice;
  }
}

function updateRoundTripChoices(result: JourneyResult, input: JourneyInput): void {
  result.representatives = addRoundTripTradeoff(result, input, result.comparisonTimeBasis);
  result.representatives = addDecisionChoices(result, input, result.comparisonTimeBasis);
  result.directDrive = directDriveReference(result.plans, result.representatives, input, result.comparisonTimeBasis);
}

function validDrivingQuote(quote: RouteQuote, request: RouteRequest, providerId: string): boolean {
  if (quote.mode !== 'drive' || quote.providerId !== providerId || quote.from.id !== request.from.id ||
    quote.to.id !== request.to.id || quote.durationSec === null || quote.durationSec <= 0 ||
    !Number.isFinite(quote.durationSec) || !quote.detailComplete || quote.includesAccessEgress !== true) return false;
  const points = new Map<string, Point>([[request.from.id, request.from], [request.to.id, request.to]]);
  if (!validQuote(quote, points) || !coversRouteEndpoint(quote, 'from', request.from) ||
    !coversRouteEndpoint(quote, 'to', request.to) || quote.sections.some(section => section.mode !== 'drive')) return false;
  if (request.departureTimeSec !== undefined && (quote.departureTimeSec ?? quote.queriedAtSec) < request.departureTimeSec) return false;
  for (let i = 1; i < quote.sections.length; i++) {
    if (!samePlace(quote.sections[i - 1].to, quote.sections[i].from)) return false;
  }
  return true;
}

function canCompareDriving(input: JourneyInput, result: JourneyResult): boolean {
  if (input.resuming || input.startPhase === 'return' || result.directDrive ||
    !result.representatives.length || samePlace(input.origin, input.errand) ||
    samePlace(input.errand, input.personGoal)) return false;
  const points = new Map(input.points.map(p => [p.id, p]));
  const at = (id: string, point: Point): boolean => {
    const actual = points.get(id);
    return actual !== undefined && samePlace(actual, point);
  };
  return input.vehicles.some(car => car.kind === 'car' && at(car.currentPointId, input.origin) &&
    at(car.goalPointId, input.personGoal) && input.vehicles.every(vehicle => vehicle.id === car.id ||
      vehicle.currentPointId === vehicle.goalPointId));
}

async function drivingOnlyReference(input: JourneyInput, port: SessionDataPort): Promise<DirectDriveReference | undefined> {
  try {
    const outboundRequest: RouteRequest = { mode: 'drive', from: input.origin, to: input.errand, phase: 'outbound',
      departureTimeSec: input.outboundDepartureSec };
    const outbound = await port.optionalRoutes(outboundRequest);
    const first = outbound.filter(quote => validDrivingQuote(quote, outboundRequest, port.providerId))
      .sort((a, b) => (a.durationSec ?? Infinity) - (b.durationSec ?? Infinity))[0];
    if (!first || first.durationSec === null) return undefined;
    const earliest = (first.departureTimeSec ?? first.queriedAtSec) + first.durationSec;
    const returnDepartureSec = input.returnDepartureSec ?? earliest;
    if (returnDepartureSec < earliest) return undefined;
    const returnRequest: RouteRequest = { mode: 'drive', from: input.errand, to: input.personGoal, phase: 'return',
      departureTimeSec: returnDepartureSec };
    const returnQuotes = await port.optionalRoutes(returnRequest);
    const second = returnQuotes.filter(quote => validDrivingQuote(quote, returnRequest, port.providerId))
      .sort((a, b) => (a.durationSec ?? Infinity) - (b.durationSec ?? Infinity))[0];
    if (!second || second.durationSec === null) return undefined;
    return { roundTripSec: first.durationSec + second.durationSec, drivingSec: first.durationSec + second.durationSec,
      walkingM: 0, complete: false, parkingConfirmed: false };
  } catch {
    return undefined;
  }
}

function firstBoardingAtBikeStop(plan: JourneyPlan, candidates: CandidateSet): boolean {
  if (!directBikeRoundTrip(plan)) return false;
  const park = plan.actions[2];
  const firstTransit = plan.actions.find(a => a.kind === 'travel' && a.mode === 'transit');
  if (park.kind !== 'park' || firstTransit?.kind !== 'travel') return false;
  const line = firstTransit.quote.sections.find(s => s.mode === 'transit')?.transit;
  if (!line || line.mode !== 'subway') return false;
  const parking = candidates.parking.find(p => p.point.id === park.at.id);
  if (!parking) return false;
  // A transit quote can start at a different station after an access walk.
  // Promise a bike-to-metro connection only when this parking point is linked to its boarding station.
  return parking.stationIds.includes(line.boarding.id) || samePlace(park.at, line.boarding) ||
    (line.entrance !== undefined && samePlace(park.at, line.entrance)) ||
    candidates.stations.some(station => parking.stationIds.includes(station.id) && sameAccessStation(station, {
      id: line.boarding.id, point: line.boarding, mode: line.mode, source: 'transit-route', entrances: []
    }));
}

/** Rerank the saved choices once using only their original map data. Do not replan or write to storage. */
export function refreshJourneyChoices(journey: PlannedJourney): PlannedJourney {
  if ((journey.choiceVersion ?? 0) >= CHOICE_VERSION) return journey;
  const { input } = journey;
  const carIds = new Set(input.vehicles.filter(v => v.kind === 'car').map(v => v.id));
  const unconfirmed = new Set<string>();
  const parking = journey.candidates.parking.map(stop => {
    if (!restrictedCarFacility(stop.point.name) || !stop.permissions.some(p => p.kind === 'car' && p.evidence === 'provider-car')) return stop;
    const id = stop.point.id;
    const known = input.knownParking.find(p => p.point.id === id)?.permissions.find(p =>
      p.kind === 'car' && p.confirmed && p.evidence === 'user-confirmed');
    // In older snapshots the provider's fact could overwrite a current/goal fact at the same point ID.
    const car = input.vehicles.find(v => v.kind === 'car' && (v.currentPointId === id || v.goalPointId === id));
    const replacement: ParkingPermission = known ?? (car
      ? { kind: 'car', confirmed: true, evidence: car.currentPointId === id ? 'vehicle-current' : 'vehicle-goal' }
      : { kind: 'car', confirmed: false, evidence: 'candidate' });
    const permissions = stop.permissions.map(p => p.kind === 'car' && p.evidence === 'provider-car' ? replacement : p);
    if (!permissions.some(p => p.kind === 'car' && p.confirmed)) unconfirmed.add(id);
    return { ...stop, permissions };
  });
  const savedIds = new Set(journey.result.representatives.map(p => p.id));
  for (const view of journey.presentations) if (view.referencePlanId) savedIds.add(view.referencePlanId);
  const plans = journey.result.plans.filter(p => savedIds.has(p.id)).map(plan => {
    const parkingClaims = plan.parkingClaims.slice();
    for (const action of plan.actions) {
      if (action.kind === 'park' && carIds.has(action.vehicleId) && unconfirmed.has(action.at.id) &&
        !parkingClaims.some(c => c.vehicleId === action.vehicleId && c.point.id === action.at.id)) {
        parkingClaims.push({ vehicleId: action.vehicleId, kind: 'car', point: action.at });
      }
    }
    return parkingClaims.length === plan.parkingClaims.length ? plan :
      { ...plan, status: 'needsParkingConfirmation' as const, parkingClaims };
  });
  const result: JourneyResult = { ...journey.result, plans };
  updateChoices(result);
  updateRoundTripChoices(result, input);
  return { ...journey, choiceVersion: CHOICE_VERSION, candidates: { ...journey.candidates, parking },
    result, presentations: presentJourneys(result, input) };
}

/** End-to-end entry, with no platform, user-profile writes or synthetic map fallback. */
export async function planJourney(rawInput: JourneyInput, source: JourneyDataPort,
  options: PlanningOptions = {}): Promise<PlannedJourney> {
  checkPlanningActive(options.isCancelled);
  options.onStage?.('input');
  const input = prepareJourneyInput(rawInput);
  source = source.createPlanningSession?.() ?? source;
  const initialProviderCalls = source.requestCount;
  const port = new SessionDataPort(source, options.queryBudget ?? INITIAL_QUERY_BUDGET, options.isCancelled);
  options.onStage?.('discovery');
  const candidatePolicy = options.candidatePolicy ?? INITIAL_CANDIDATE_POLICY;
  const discovery = await discoverForPlanning(input, port, candidatePolicy, (options.queryBudget ?? INITIAL_QUERY_BUDGET).nearby);
  const { remainingCandidates, destinationCandidates, stationBatch } = discovery;
  checkPlanningActive(options.isCancelled);
  options.onStage?.('search');
  const queryCounts = (): QueryCounts => {
    const counts: QueryCounts = { ...port.counts };
    if (initialProviderCalls !== undefined && source.requestCount !== undefined) {
      counts.providerCalls = source.requestCount - initialProviderCalls;
    }
    return counts;
  };
  let first: JourneyPlan | undefined;
  let checkedUntil = 0;
  const single = input.vehicles.length === 1;
  const onSeed = (options.onFirstReady || options.onComparisonReady) && ((completed: readonly JourneyPlan[], coverage: readonly SeedCoverage[], routeQueries: number,
    candidates: CandidateSet): boolean => {
    const previousKind = first ? decisionKind(first, input) : '';
    const added = completed.slice(checkedUntil);
    checkedUntil = completed.length;
    const plans = added.filter(plan => {
      if (!single) return firstBoardingAtBikeStop(plan, candidates);
      const kind = decisionKind(plan, input);
      return kind !== '' && kind !== previousKind && (kind !== 'bikeTransfer' || firstBoardingAtBikeStop(plan, candidates));
    }).filter(plan => auditJourney(input, candidates, plan).passed);
    const selected = selectRepresentatives(plans)[0];
    if (!selected) return false;
    if (first && !auditJourney(input, candidates, first).passed) return false;
    const choices = first ? [first, selected] : [selected];
    const comparisonTimeBasis = chooseTimeBasis(choices.map(p => p.totals));
    const previewResult: JourneyResult = { plans: choices, representatives: choices, comparisonTimeBasis,
      seedCoverage: coverage.slice(), routeQueries, expansions: 0, gaps: candidates.gaps.slice(), truncated: true };
    previewResult.directDrive = directDriveReference(choices, choices, input, comparisonTimeBasis);
    const preview: PlannedJourney = { version: 2, choiceVersion: CHOICE_VERSION, preview: true,
      input, candidates, result: previewResult, presentations: presentJourneys(previewResult, input), queries: queryCounts(),
      audit: { checked: choices.length, accepted: choices.length, rejected: [] } };
    if (preview.presentations.some(view => !view.canStart)) return false;
    const notify = first ? options.onComparisonReady : options.onFirstReady;
    first = first ?? selected;
    // The application may save or start this snapshot immediately. No observer
    // can mutate or abort the live search through its references or a rejected UI write.
    if (notify) {
      const detached: PlannedJourney = JSON.parse(JSON.stringify(preview));
      try { Promise.resolve(notify(detached)).catch(() => {}); } catch { /* Final delivery is independent. */ }
    }
    return !single || !options.onComparisonReady || choices.length === 2;
  });
  const [result, candidates] = await Promise.all([
    new JourneyPlanner().plan(input, discovery.available, port, options.searchPolicy ?? INITIAL_SEARCH_POLICY,
      { onSeed, candidatePolicy, remainingCandidates, destinationCandidates, stationBatch,
        carFacilities: discovery.carFacilities, isCancelled: options.isCancelled }),
    remainingCandidates ?? discovery.carFacilities ?? discovery.available
  ]);
  checkPlanningActive(options.isCancelled);
  options.onStage?.('audit');
  const checked = result.plans.length;
  const rejected: PlannedJourney['audit']['rejected'] = [];
  result.plans = result.plans.filter(plan => {
    const audit = auditJourney(input, candidates, plan);
    if (!audit.passed) rejected.push({ planId: plan.id, reasons: audit.reasons });
    return audit.passed;
  });
  if (rejected.length > 0) result.gaps.push({ kind: 'integrity', detail: '部分计算结果未通过人车状态与全程指标审查，已排除。' });
  if (port.exhausted) {
    result.truncated = true;
    result.gaps.push({ kind: 'budget', detail: '本次地点与路线查询达到总预算，结果覆盖不完整。' });
  }
  result.comparisonTimeBasis = chooseTimeBasis(result.plans.map(p => p.totals));
  updateChoices(result);
  updateRoundTripChoices(result, input);
  const primaryProviderIssue = source.providerIssue;
  if (options.onPrimaryReady && result.representatives.length > 0) {
    const primary: PlannedJourney = { version: 2, choiceVersion: CHOICE_VERSION, preview: true, input,
      candidates, result: JSON.parse(JSON.stringify(result)),
      presentations: presentJourneys(result, input), queries: queryCounts(),
      audit: { checked, accepted: result.plans.length, rejected } };
    const detached: PlannedJourney = JSON.parse(JSON.stringify(primary));
    try { Promise.resolve(options.onPrimaryReady(detached)).catch(() => {}); } catch { /* Final delivery is independent. */ }
  }
  if (canCompareDriving(input, result)) {
    if (options.deferDrivingReference) {
      // Keep the original per-run cache, budget and cancellation check. No request
      // is made here, even when there was an earlier, single bike preview.
      let pending: Promise<DirectDriveReference | undefined> | undefined;
      options.deferDrivingReference(() => pending ?? (pending = drivingOnlyReference(input, port)));
    } else {
      result.directDrive = await drivingOnlyReference(input, port);
    }
  }
  checkPlanningActive(options.isCancelled);
  if (primaryProviderIssue) {
    result.providerIssue = primaryProviderIssue;
    if (!result.representatives.length) {
      result.recommendationNotice = {
        access: '地图服务暂时无法访问，请稍后再试。',
        quota: '地图服务本期额度已用完，请稍后再试。',
        limited: '地图服务繁忙，请稍后再试。',
        network: '暂时连不上地图服务，请检查网络后重试。'
      }[primaryProviderIssue];
    }
  }
  options.onStage?.('presentation');
  return { version: 2, choiceVersion: CHOICE_VERSION, input, candidates, result, presentations: presentJourneys(result, input),
    queries: queryCounts(), audit: { checked, accepted: result.plans.length, rejected } };
}

/** User confirms only the exact parking claims actually used by their selected plan. Replan afterwards. */
export function confirmPlanParking(journey: PlannedJourney, planId: string): JourneyInput {
  const plan = journey.result.plans.find(p => p.id === planId);
  if (!plan) throw new Error('请选择本次计算中的方案');
  const input = prepareJourneyInput(journey.input);
  const points = new Map<string, Point>(input.points.map(p => [p.id, p]));
  for (const claim of plan.parkingClaims) {
    points.set(claim.point.id, { ...claim.point });
    let parking = input.knownParking.find(p => p.point.id === claim.point.id);
    if (!parking) {
      const candidate = journey.candidates.parking.find(p => p.point.id === claim.point.id);
      parking = { point: { ...claim.point }, source: 'known', stationIds: candidate?.stationIds.slice() ?? [], permissions: [] };
      input.knownParking.push(parking);
    }
    parking.permissions = parking.permissions.filter(p => p.kind !== claim.kind);
    parking.permissions.push({ kind: claim.kind, confirmed: true, evidence: 'user-confirmed' });
  }
  input.points = [...points.values()];
  return input;
}
