import { beginJourney, chooseTimeBasis, comparisonTime, dominates, JourneyExecution, JourneyInstruction,
  PlannedJourney, Point } from '@trip/planner-core';
import { destinationRanges } from '../components/DestinationStages';
import type { ActiveJourneyV2 } from './JourneyServiceV2';
import type { BikeGateStop } from './BikeParkingGate';

export interface ActiveRouteOffer {
  executionId: string;
  calculationId: string;
  tripId: string;
  activePlanId: string;
  planId: string;
  stepIndex: number;
  checkpoint: Point;
  savedSeconds: number;
  savedWalkingM: number;
  fewerTransfers: number;
  mainGain: 'time' | 'walk' | 'transfers';
  expiresAtMs: number;
  execution: JourneyExecution;
  roadsidePointIds: string[];
  bikeGateStops?: BikeGateStop[];
}

const OFFER_LIFETIME_MS = 15 * 60 * 1000;

function sameInstruction(a: JourneyInstruction, b: JourneyInstruction): boolean {
  return a.kind === b.kind && a.from.id === b.from.id && a.to.id === b.to.id && a.vehicleId === b.vehicleId &&
    a.transit?.lineName === b.transit?.lineName && a.transit?.direction === b.transit?.direction &&
    a.transit?.nextStopName === b.transit?.nextStopName;
}

function continueAtCheckpoint(original: JourneyExecution, next: JourneyExecution): boolean {
  const index = original.nextStepIndex;
  if (next.steps.length <= index || !destinationRanges(next.steps).some(r => r.start === index)) return false;
  const last = original.steps[index - 1];
  // Identical completed actions include transfers, vehicle custody, times and distances. Thus a
  // full-trip metric difference is entirely in the remainder, even at an intermediate train stop.
  const finishedActions = last === undefined ? 0 : last.parentActionIndex + 1;
  if (JSON.stringify(original.plan.initialState) !== JSON.stringify(next.plan.initialState) ||
    JSON.stringify(original.plan.actions.slice(0, finishedActions)) !== JSON.stringify(next.plan.actions.slice(0, finishedActions)) ||
    JSON.stringify(original.plan.actionStates.slice(0, finishedActions)) !== JSON.stringify(next.plan.actionStates.slice(0, finishedActions))) return false;
  const insideAction = last !== undefined && next.steps[index].parentActionIndex === last.parentActionIndex;
  const lastComplete = finishedActions - (insideAction ? 2 : 1);
  const expected = next.plan.actionStates[lastComplete] ?? next.plan.initialState;
  // Only transit expands to several instructions. An intermediate stop moves the person while
  // the private vehicles remain where they were before that transit action.
  const personId = insideAction ? last.to.id : expected.personPointId;
  const vehicleIds = Object.keys(expected.vehiclePointIds);
  if (original.state.personPointId !== personId || original.state.phase !== expected.phase ||
    Object.keys(original.state.vehiclePointIds).length !== vehicleIds.length ||
    vehicleIds.some(id => original.state.vehiclePointIds[id] !== expected.vehiclePointIds[id])) return false;
  // Ignore duplicate paths with different IDs or slightly different quotes for the exact same directions.
  if (original.steps.length === next.steps.length &&
    original.steps.slice(index).every((s, offset) => sameInstruction(s, next.steps[index + offset]))) return false;
  next.nextStepIndex = index;
  const positions: Record<string, string> = {};
  for (const id of vehicleIds) positions[id] = expected.vehiclePointIds[id];
  next.state = { phase: expected.phase, personPointId: personId, vehiclePointIds: positions };
  return true;
}

export function findRouteOffer(active: ActiveJourneyV2, journey: PlannedJourney, comparedAtMs: number,
  nowMs: number): ActiveRouteOffer | null {
  const current = active.execution;
  const index = current.nextStepIndex;
  const expiresAtMs = comparedAtMs + OFFER_LIFETIME_MS;
  if (active.status !== 'running' || !active.executionId || !active.previewCalculationId ||
    nowMs >= expiresAtMs || nowMs < comparedAtMs || current.done ||
    !destinationRanges(current.steps).some(r => r.start === index)) return null;
  const checkpoint = journey.candidates.points.find(p => p.id === current.state.personPointId) ??
    current.steps.slice(0, index).map(s => s.to).reverse().find(p => p.id === current.state.personPointId);
  if (!checkpoint) return null;
  const old = current.plan.totals;
  for (const representative of journey.result.representatives) {
    const plan = journey.result.plans.find(p => p.id === representative.id);
    if (!plan || plan.status !== 'ready' || plan.id === current.plan.id) continue;
    const totals = plan.totals;
    const basis = chooseTimeBasis([old, totals]);
    if (!dominates(totals, old, basis)) continue;
    const oldTime = comparisonTime(old, basis), newTime = comparisonTime(totals, basis);
    if (oldTime === null || newTime === null || old.walkingM === null || totals.walkingM === null ||
      old.transitTransfers === null || totals.transitTransfers === null) continue;
    const savedSeconds = oldTime - newTime, savedWalkingM = old.walkingM - totals.walkingM;
    const fewerTransfers = old.transitTransfers - totals.transitTransfers;
    let mainGain: 'time' | 'walk' | 'transfers';
    if (savedSeconds >= 600) mainGain = 'time';
    else if (savedWalkingM >= 1000) mainGain = 'walk';
    else if (fewerTransfers >= 1) mainGain = 'transfers';
    else continue;
    let execution: JourneyExecution;
    try { execution = beginJourney(journey, plan.id); } catch (_) { continue; }
    if (!continueAtCheckpoint(current, execution)) continue;
    return { executionId: active.executionId, calculationId: active.previewCalculationId, tripId: active.tripId,
      activePlanId: current.plan.id, planId: plan.id, stepIndex: index, checkpoint, expiresAtMs, savedSeconds,
      savedWalkingM, fewerTransfers, mainGain, execution, roadsidePointIds: [] };
  }
  return null;
}
