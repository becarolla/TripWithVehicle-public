import { JourneyInput, JourneyPlan, TimeComparisonBasis, Totals, Quantity, RoundTripTimes, DirectDriveReference, JourneyAction, Point, TravelAction } from './contracts';
import { add, distanceM, samePlace } from './location';
import { nonnegative } from './RouteIntegrity';

/** Use one basis for the complete comparison set; never compare a partial time against a total. */
export function chooseTimeBasis(totals: Totals[]): TimeComparisonBasis {
  return totals.length > 0 && totals.every(t => t.travelSec !== null && t.eventSec !== null)
    ? 'travelWithEvents' : 'travelOnly';
}

export function comparisonTime(totals: Totals, basis: TimeComparisonBasis): number | null {
  return basis === 'travelWithEvents' ? add(totals.travelSec, totals.eventSec) : totals.travelSec;
}

/** Same start condition for the original cards and added comparisons. */
export function canStartPlan(plan: JourneyPlan): boolean {
  return plan.status === 'ready' && plan.parkingClaims.length === 0 && plan.actions.length > 0;
}

/** Split parent travel estimates once. On a return-only calculation there is no outbound segment. */
export function roundTripTimes(plan: JourneyPlan, input: JourneyInput,
  basis: TimeComparisonBasis): RoundTripTimes {
  const unknown: RoundTripTimes = { outboundSec: null, returnSec: null };
  const returnOnly = input.startPhase === 'return';
  let returning = returnOnly;
  const parts: Quantity[] = [0, 0];
  for (const action of plan.actions) {
    if (action.kind === 'errand') {
      if (returning) return unknown;
      returning = true;
      continue;
    }
    if (action.kind !== 'travel' && basis === 'travelOnly') continue;
    const seconds = action.kind === 'travel' ? action.durationSec :
      action.kind === 'pickup' ? input.pickupBufferSec : input.parkBufferSec;
    const side = returning ? 1 : 0;
    parts[side] = add(parts[side], nonnegative(seconds) ? seconds : null);
  }
  if (!returning) return unknown;
  const total = comparisonTime(plan.totals, basis);
  const sum = add(parts[0], parts[1]);
  if (sum !== null && (!nonnegative(total) || Math.abs(sum - total) > 0.000001)) return unknown;
  return { outboundSec: returnOnly ? null : parts[0], returnSec: parts[1] };
}

function parkingSignature(plan: JourneyPlan): string {
  // Moving a car home before the errand differs from picking it up afterwards,
  // even when the pickup, vehicle, parking point and their order are identical.
  return JSON.stringify(plan.actions.filter(a => a.kind !== 'travel').map(a =>
    a.kind === 'pickup' || a.kind === 'park' ? [a.kind, a.vehicleId, a.at.id] : ['errand']));
}

const MIN_LEG_GAIN_SEC = 300;
const MAX_ROUND_GAP_SEC = 600;

function comparableTrip(plan: JourneyPlan, input: JourneyInput, basis: TimeComparisonBasis) {
  if (input.resuming || input.startPhase === 'return' || !canStartPlan(plan) || excessiveWalking(plan)) return;
  const { outboundSec, returnSec } = roundTripTimes(plan, input, basis);
  const total = comparisonTime(plan.totals, basis);
  if (outboundSec === null || returnSec === null || total === null) return;
  return { id: plan.id, outboundSec, returnSec, total, parking: parkingSignature(plan) };
}

export function roundTripTradeoff(candidate: JourneyPlan, visible: JourneyPlan[], basis: TimeComparisonBasis,
  input: JourneyInput): { comparedPlanId: string; outbound: number; returning: number; total: number } | undefined {
  const c = comparableTrip(candidate, input, basis);
  if (!c) return;
  let chosen: { comparedPlanId: string; outbound: number; returning: number; total: number; score: number } | undefined;
  for (const plan of visible) {
    const p = comparableTrip(plan, input, basis);
    if (!p || p.id === c.id || p.parking === c.parking) continue;
    const outbound = c.outboundSec - p.outboundSec;
    const returning = c.returnSec - p.returnSec;
    const total = c.total - p.total;
    if (Math.abs(total) > MAX_ROUND_GAP_SEC || outbound * returning >= 0 ||
      Math.abs(outbound) < MIN_LEG_GAIN_SEC || Math.abs(returning) < MIN_LEG_GAIN_SEC) continue;
    const score = Math.max(-outbound, -returning);
    if (!chosen || score > chosen.score || (score === chosen.score && Math.abs(total) < Math.abs(chosen.total))) {
      chosen = { comparedPlanId: plan.id, outbound, returning, total, score };
    }
  }
  if (!chosen) return;
  return { comparedPlanId: chosen.comparedPlanId, outbound: chosen.outbound, returning: chosen.returning, total: chosen.total };
}

/** Keep the existing cards. Look for at most one new leg minimum before Pareto pruning. */
export function addRoundTripTradeoff(result: { plans: JourneyPlan[]; representatives: JourneyPlan[] },
  input: JourneyInput, basis: TimeComparisonBasis): JourneyPlan[] {
  const visible = result.representatives.slice(0, 3);
  if (input.resuming || input.startPhase === 'return' || visible.length >= 3 || visible.length === 0) return visible;
  let bestOut = Infinity, bestBack = Infinity;
  for (const plan of visible) {
    const current = comparableTrip(plan, input, basis);
    if (!current) continue;
    bestOut = Math.min(bestOut, current.outboundSec);
    bestBack = Math.min(bestBack, current.returnSec);
  }
  if (bestOut === Infinity) return visible;

  let chosen: { plan: JourneyPlan; gain: number; total: number } | undefined;
  for (const plan of practicalChoices(result.plans, basis)) {
    if (visible.some(p => p.id === plan.id)) continue;
    const trip = comparableTrip(plan, input, basis);
    if (!trip) continue;
    const gain = Math.max(bestOut - trip.outboundSec, bestBack - trip.returnSec);
    if (gain < MIN_LEG_GAIN_SEC || !roundTripTradeoff(plan, visible, basis, input)) continue;
    if (!chosen || gain > chosen.gain || (gain === chosen.gain && (trip.total < chosen.total ||
      (trip.total === chosen.total && plan.id.localeCompare(chosen.plan.id) < 0)))) {
      chosen = { plan, gain, total: trip.total };
    }
  }
  if (chosen) visible.push(chosen.plan);
  return visible;
}

/** An audited direct leg has one pickup, private ride and park, with optional access/egress walks. */
function directLeg(actions: JourneyAction[], from: Point, to: Point, mode: 'drive' | 'ebike'): TravelAction | undefined {
  const first = actions[0], last = actions[actions.length - 1];
  const access = first?.kind === 'travel' && first.mode === 'walk' ? first.quote : undefined;
  const egress = last?.kind === 'travel' && last.mode === 'walk' ? last.quote : undefined;
  const leg = actions.slice(access ? 1 : 0, actions.length - (egress ? 1 : 0));
  const [pickup, drive, park] = leg;
  if (leg.length !== 3 || pickup.kind !== 'pickup' || drive.kind !== 'travel' || drive.mode !== mode ||
    park.kind !== 'park' || drive.vehicleId !== pickup.vehicleId || drive.vehicleId !== park.vehicleId ||
    drive.quote.from.id !== pickup.at.id || drive.quote.to.id !== park.at.id ||
    !nonnegative(drive.durationSec) || drive.durationSec === 0) return;
  if (access ? access.from.id !== from.id || !samePlace(access.to, pickup.at) : !samePlace(from, pickup.at)) return;
  if (egress ? egress.from.id !== park.at.id || !samePlace(egress.to, to) : !samePlace(park.at, to)) return;
  return drive;
}

/** Both legs must use the same vehicle. Other vehicles stay where they started. */
function directRoadTime(plan: JourneyPlan, input: JourneyInput, mode: 'drive' | 'ebike'): Quantity {
  const split = plan.actions.findIndex(a => a.kind === 'errand' && a.at.id === input.errand.id);
  if (split < 0 || plan.initialState.personPointId !== input.origin.id) return null;
  const out = directLeg(plan.actions.slice(0, split), input.origin, input.errand, mode);
  const back = directLeg(plan.actions.slice(split + 1), input.errand, input.personGoal, mode);
  if (!out || !back || out.vehicleId !== back.vehicleId || out.quote.to.id !== back.quote.from.id) return null;
  const moved = input.vehicles.find(v => v.id === out.vehicleId && v.kind === (mode === 'drive' ? 'car' : 'ebike'));
  if (!moved || moved.currentPointId !== out.quote.from.id) return null;
  const last = plan.actions[plan.actions.length - 1];
  if (plan.personFinalPointId !== (last.kind === 'travel' ? last.quote.to.id : last.at.id)) return null;
  for (const vehicle of input.vehicles) {
    const final = vehicle.id === moved.id ? back.quote.to : input.points.find(p => p.id === vehicle.currentPointId);
    const goal = input.points.find(p => p.id === vehicle.goalPointId);
    if (!final || !goal || !samePlace(final, goal) || plan.vehicleFinalPointIds[vehicle.id] !== final.id ||
      plan.initialState.vehiclePointIds[vehicle.id] !== vehicle.currentPointId) return null;
  }
  return add(out.durationSec, back.durationSec);
}

export function directDriveReference(plans: JourneyPlan[], representatives: JourneyPlan[], input: JourneyInput,
  basis: TimeComparisonBasis): DirectDriveReference | undefined {
  if (input.resuming || input.startPhase === 'return' || !input.vehicles.some(v => v.kind === 'car')) return;
  const candidates: DirectDriveReference[] = [];
  for (const plan of plans) {
    const visible = representatives.some(rep => rep.id === plan.id);
    const ready = canStartPlan(plan);
    if (excessiveWalking(plan) || (!ready && (!visible || plan.status !== 'needsParkingConfirmation' ||
      plan.parkingClaims.length === 0))) continue;
    const driving = directRoadTime(plan, input, 'drive');
    if (driving === null) continue;
    const round = comparisonTime(plan.totals, basis);
    const legs = roundTripTimes(plan, input, basis);
    if (round === null || legs.outboundSec === null || legs.returnSec === null) continue;
    candidates.push({ planId: visible ? plan.id : undefined, roundTripSec: round, drivingSec: driving,
      walkingM: plan.totals.walkingM, complete: true, parkingConfirmed: ready });
  }
  candidates.sort((a, b) => Number(b.parkingConfirmed) - Number(a.parkingConfirmed) ||
    Number(b.planId !== undefined) - Number(a.planId !== undefined) || a.roundTripSec - b.roundTripSec);
  return candidates[0];
}

/** Distance ridden is descriptive, not an implicit preference to ride less. */
export function preferenceVector(totals: Totals,
  basis: TimeComparisonBasis = 'travelOnly'): Array<number | null> {
  return [comparisonTime(totals, basis), totals.walkingM, totals.longestWalkM,
    totals.transitTransfers, totals.vehicleOperations];
}

export function dominates(a: Totals, b: Totals,
  basis: TimeComparisonBasis = 'travelOnly'): boolean {
  const av = preferenceVector(a, basis);
  const bv = preferenceVector(b, basis);
  let better = false;
  for (let i = 0; i < av.length; i++) {
    const x = av[i];
    const y = bv[i];
    if (x === null || y === null || x > y) return false;
    if (x < y) better = true;
  }
  return better;
}

function conditions(plan: JourneyPlan): string {
  // Descriptive notes (e.g. different road-entry matches) are not additional
  // parking prerequisites and must not protect a slower, more tiring plan.
  return plan.parkingClaims.map(c => c.vehicleId + ':' + c.point.id).sort().join('|');
}

export function paretoPlans(plans: JourneyPlan[],
  basis: TimeComparisonBasis = chooseTimeBasis(plans.map(p => p.totals))): JourneyPlan[] {
  const parking = plans.map(conditions);
  return plans.filter((plan, i) => !plans.some((other, j) => i !== j &&
    (other.status === 'ready' || parking[i] === parking[j]) && dominates(other.totals, plan.totals, basis)));
}

/** Park once for transit and collect that exact vehicle at the original stop. */
function sameVehicleTransfer(plan: JourneyPlan, mode: 'drive' | 'ebike'): boolean {
  if (plan.status !== 'ready') return false;
  const [pickup, ride, park] = plan.actions;
  if (pickup?.kind !== 'pickup' || ride?.kind !== 'travel' || ride.mode !== mode || park?.kind !== 'park') return false;
  const errand = plan.actions.findIndex(action => action.kind === 'errand');
  if (errand < 0) return false;
  const retrieval = plan.actions.findIndex((action, i) => i > errand && action.kind === 'pickup' &&
    action.vehicleId === pickup.vehicleId && action.at.id === park.at.id);
  if (retrieval < 0 || plan.totals.vehicleOperations !== 4) return false;
  return plan.actions.slice(3, errand).some(action => action.kind === 'travel' && action.mode === 'transit') &&
    plan.actions.slice(errand + 1, retrieval).some(action => action.kind === 'travel' && action.mode === 'transit');
}

export function directBikeRoundTrip(plan: JourneyPlan): boolean {
  return sameVehicleTransfer(plan, 'ebike');
}

function carMustMove(input: JourneyInput): boolean {
  const car = input.vehicles[0];
  const start = input.points.find(p => p.id === car.currentPointId);
  const end = input.points.find(p => p.id === car.goalPointId);
  return !!start && !!end && !samePlace(start, end);
}

/** Categorize an independently audited round trip. Neither a road-time reference nor a one-way
 * vehicle move (e.g. dropping the bike off before the errand) counts as a direct round trip. */
export function decisionKind(plan: JourneyPlan, input: JourneyInput): string {
  if (input.vehicles.length !== 1 || input.resuming || input.startPhase === 'return' ||
    !canStartPlan(plan) || excessiveWalking(plan) || plan.initialState.phase !== 'outbound') return '';
  const vehicle = input.vehicles[0];
  if (plan.initialState.personPointId !== input.origin.id ||
    plan.initialState.vehiclePointIds[vehicle.id] !== vehicle.currentPointId) return '';
  const times = roundTripTimes(plan, input, 'travelOnly');
  if (times.outboundSec === null || times.returnSec === null || times.outboundSec <= 0 || times.returnSec <= 0) return '';
  if (vehicle.kind === 'ebike') {
    if (directBikeRoundTrip(plan)) return 'bikeTransfer';
    return directRoadTime(plan, input, 'ebike') !== null ? 'bikeRoad' : '';
  }
  if (plan.totals.vehicleOperations !== 0) {
    if (sameVehicleTransfer(plan, 'drive') && carMustMove(input)) return 'carTransfer';
    return directRoadTime(plan, input, 'drive') !== null ? 'carRoad' : '';
  }
  if (plan.vehicleFinalPointIds[vehicle.id] !== vehicle.currentPointId) return '';
  const split = plan.actions.findIndex(a => a.kind === 'errand' && a.at.id === input.errand.id);
  const transit = (a: JourneyAction): boolean => a.kind === 'travel' && a.mode === 'transit';
  return split > 0 && plan.actions.slice(0, split).some(transit) && plan.actions.slice(split + 1).some(transit)
    ? 'noMoveTransit' : '';
}

/** Preserve existing winners and the outbound/return tradeoff. A different mode can be useful
 * even when dominated on time and walking, e.g. to avoid a long ride. Fill only free slots. */
export function addDecisionChoices(result: { plans: JourneyPlan[]; representatives: JourneyPlan[] },
  input: JourneyInput, basis: TimeComparisonBasis): JourneyPlan[] {
  const visible = result.representatives.slice(0, 3);
  if (!visible.length || visible.length === 3 || input.vehicles.length !== 1 ||
    input.resuming || input.startPhase === 'return') return visible;
  const pair = input.vehicles[0].kind === 'car'
    ? [carMustMove(input) ? 'carTransfer' : 'noMoveTransit', 'carRoad'] : ['bikeRoad', 'bikeTransfer'];
  const shown = visible.map(p => decisionKind(p, input));
  const missing = pair.filter(kind => !shown.includes(kind));
  if (missing.length === 0 || visible.length + missing.length > 3) return visible;

  const best = new Map<string, JourneyPlan>();
  for (const plan of result.plans) {
    if (visible.some(p => p.id === plan.id)) continue;
    const kind = decisionKind(plan, input);
    if (!missing.includes(kind)) continue;
    const time = comparisonTime(plan.totals, basis);
    if (time === null) continue;
    const previous = best.get(kind);
    const previousTime = previous ? comparisonTime(previous.totals, basis) : null;
    if (!previous || previousTime === null || time < previousTime || (time === previousTime &&
      (plan.totals.walkingM ?? Infinity) < (previous.totals.walkingM ?? Infinity))) best.set(kind, plan);
  }
  // Do not promote a lone, previously filtered option without its counterpart.
  if (best.size === missing.length) visible.push(...best.values());
  return visible;
}

function directBikeTransfer(plan: JourneyPlan): boolean {
  return Object.keys(plan.initialState.vehiclePointIds).length > 1 && directBikeRoundTrip(plan);
}

function changesPrivateVehicle(plan: JourneyPlan): boolean {
  const first = plan.actions.find(action => action.kind === 'pickup');
  return first?.kind === 'pickup' && plan.actions.some(action => action.kind === 'pickup' && action.vehicleId !== first.vehicleId);
}

// Display policy, not constraints on the solver or a limit on what users may walk.
// Evaluate the whole round trip; a short walk to a bus or station is ordinary.
export function excessiveWalking(plan: JourneyPlan): boolean {
  return (plan.totals.longestWalkM ?? 0) >= 5000 || (plan.totals.walkingM ?? 0) >= 10000;
}

function shortCarTransfer(plan: JourneyPlan): boolean {
  const errand = plan.actions.findIndex(a => a.kind === 'errand');
  if (errand < 0) return false;
  const outbound = plan.actions.slice(0, errand);
  const driveIndex = outbound.findIndex(a => a.kind === 'travel' && a.mode === 'drive');
  if (driveIndex < 0) return false;
  const drive = outbound[driveIndex];
  if (drive.kind !== 'travel') return false;
  const nearby = (drive.quote.distanceM ?? Infinity) <= 3000 ||
    distanceM(drive.quote.from, drive.quote.to) <= 1500;
  return nearby && outbound.slice(0, driveIndex).some(a => a.kind === 'travel' && a.mode === 'ebike') &&
    outbound.slice(driveIndex + 1).some(a => a.kind === 'travel' && a.mode === 'transit');
}

function carTransferAddsValue(car: Totals, simple: Totals, basis: TimeComparisonBasis): boolean {
  const carTime = comparisonTime(car, basis), simpleTime = comparisonTime(simple, basis);
  if (carTime === null || simpleTime === null || car.walkingM === null || simple.walkingM === null ||
    car.longestWalkM === null || simple.longestWalkM === null || car.transitTransfers === null ||
    simple.transitTransfers === null) return true;
  const timeSaved = simpleTime - carTime;
  const walkSaved = simple.walkingM - car.walkingM;
  const continuousWalkSaved = simple.longestWalkM - car.longestWalkM;
  const transfersSaved = simple.transitTransfers - car.transitTransfers;
  // Do not offer a much longer trip for a minor saving in transfers or walking,
  // or a much longer walk just to move the second vehicle a few minutes faster.
  const comparableTime = timeSaved >= -Math.max(900, simpleTime * 0.15);
  const comparableWalk = walkSaved >= -1000 && continuousWalkSaved >= -1000;
  return (timeSaved >= 600 && comparableWalk) ||
    (Math.max(walkSaved, continuousWalkSaved) >= 1000 && comparableTime && transfersSaved >= -1) ||
    (transfersSaved >= 1 && comparableTime && comparableWalk);
}

function practicalChoices(plans: JourneyPlan[], basis: TimeComparisonBasis): JourneyPlan[] {
  const walkable = plans.filter(p => !excessiveWalking(p));
  // A verified, complete car-free alternative establishes that the car could stay
  // at its initial location and still meet its final goal (including location aliases).
  const carFree = walkable.filter(p => p.status === 'ready' &&
    !p.actions.some(a => a.kind === 'travel' && a.mode === 'drive'));
  return walkable.filter(p => !shortCarTransfer(p) || !carFree.some(simple =>
    simple.totals.vehicleOperations < p.totals.vehicleOperations && !carTransferAddsValue(p.totals, simple.totals, basis)));
}

/** Compare only with faster choices that will themselves survive this display filter.
 * This avoids compounding the 100 m tolerance across a chain of discarded options. */
function removeMinorWalkSavings(plans: JourneyPlan[], basis: TimeComparisonBasis): JourneyPlan[] {
  const byTime = plans.slice().sort((a, b) =>
    (comparisonTime(a.totals, basis) ?? Infinity) - (comparisonTime(b.totals, basis) ?? Infinity));
  const kept: JourneyPlan[] = [];
  for (const plan of byTime) {
    const p = plan.totals, time = comparisonTime(p, basis);
    const superseded = kept.some(other => {
      if (other.status !== 'ready' && conditions(other) !== conditions(plan)) return false;
      const q = other.totals, faster = comparisonTime(q, basis);
      return time !== null && faster !== null && time - faster >= 600 &&
        p.walkingM !== null && q.walkingM !== null && q.walkingM <= p.walkingM + 100 &&
        p.longestWalkM !== null && q.longestWalkM !== null && q.longestWalkM <= p.longestWalkM &&
        p.transitTransfers !== null && q.transitTransfers !== null && q.transitTransfers <= p.transitTransfers &&
        q.vehicleOperations <= p.vehicleOperations;
    });
    if (!superseded) kept.push(plan);
  }
  return kept;
}

/** Pick distinct representatives, not a weighted overall winner. */
export function selectRepresentatives(plans: JourneyPlan[],
  basis: TimeComparisonBasis = chooseTimeBasis(plans.map(p => p.totals))): JourneyPlan[] {
  const result: JourneyPlan[] = [];
  const frontier = paretoPlans(practicalChoices(plans, basis), basis);
  const pool = removeMinorWalkSavings(frontier, basis);
  const selectors: Array<(p: JourneyPlan) => number | null> = [
    p => comparisonTime(p.totals, basis),
    p => p.totals.walkingM,
    p => p.totals.transitTransfers === null ? null : p.totals.transitTransfers
  ];
  for (let i = 0; i < selectors.length; i++) {
    const value = selectors[i];
    const sorted = pool.filter(p => value(p) !== null).slice().sort((a, b) => {
      const difference = (value(a) as number) - (value(b) as number);
      if (difference !== 0) return difference;
      if (i === 2 && a.totals.vehicleOperations !== b.totals.vehicleOperations) {
        return a.totals.vehicleOperations - b.totals.vehicleOperations;
      }
      // Equal primary metrics are resolved by the remaining actual costs, not
      // lexical plan IDs (which could choose a long walk over an equivalent bus ride).
      const tieBreaks: Array<(p: JourneyPlan) => number | null> = [
        p => comparisonTime(p.totals, basis), p => p.totals.walkingM,
        p => p.totals.longestWalkM, p => p.totals.transitTransfers, p => p.totals.vehicleOperations
      ];
      for (const tie of tieBreaks) {
        const av = tie(a) ?? Infinity, bv = tie(b) ?? Infinity;
        if (av !== bv) return av - bv;
      }
      if (a.status !== b.status) return a.status === 'ready' ? -1 : 1;
      return a.id.localeCompare(b.id);
    });
    // A repeated winner does not justify adding the next (worse) plan to fill a slot.
    if (sorted.length > 0 && !result.some(p => p.id === sorted[0].id)) result.push(sorted[0]);
  }
  // Keep a usable reference when the three metric representatives all need a new parking confirmation.
  if (!result.some(p => p.status === 'ready')) {
    const ready = pool.filter(p => p.status === 'ready').sort((a, b) =>
      (comparisonTime(a.totals, basis) ?? Infinity) - (comparisonTime(b.totals, basis) ?? Infinity));
    if (ready.length > 0) {
      if (result.length === 3) result.pop();
      result.unshift(ready[0]);
    }
  }
  if (result.length === 0 && pool.length > 0) result.push(pool[0]);
  // A faster or lower-walking alternative may warrant moving the second vehicle.
  // Keep the feasible in-hand bike transfer visible alongside it.
  const direct = result.find(directBikeTransfer) ?? pool.filter(directBikeTransfer).sort((a, b) => {
    const timeA = comparisonTime(a.totals, basis) ?? Infinity;
    const timeB = comparisonTime(b.totals, basis) ?? Infinity;
    if (timeA !== timeB) return timeA - timeB;
    return (a.totals.walkingM ?? Infinity) - (b.totals.walkingM ?? Infinity);
  })[0];
  if (direct !== undefined) {
    const lead = result.length > 0 && changesPrivateVehicle(result[0]);
    const index = result.indexOf(direct);
    if (index < 0 && result.length === 3) result.pop();
    if (lead) {
      if (index >= 0) result.splice(index, 1);
      result.unshift(direct);
    } else if (index < 0) result.push(direct);
  }
  return result;
}
