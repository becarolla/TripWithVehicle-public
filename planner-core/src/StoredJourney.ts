import { ExecutionAnchors, auditJourney, validExecutionPlan } from './auditJourney';
import { directDriveReference } from './Comparison';
import { expandJourney } from './expandJourney';
import { prepareJourneyInput } from './Input';
import { JourneyExecution } from './JourneyExecution';
import { presentJourneys } from './JourneyPresentation';
import { PlannedJourney } from './JourneyService';
import { register } from './RouteIntegrity';
import { Point } from './contracts';

const FIRST_ROUND_TRIP_CHOICE_VERSION = 3;

/** JSON snapshots may omit optional fields or reorder keys. Numeric strings are not numbers. */
function sameSnapshot(a: unknown, b: unknown): boolean {
  if (a === b) return true;
  if (!a || !b || typeof a !== 'object' || typeof b !== 'object') return false;
  if (Array.isArray(a) || Array.isArray(b)) {
    return Array.isArray(a) && Array.isArray(b) && a.length === b.length &&
      a.every((item, i) => sameSnapshot(item, b[i]));
  }
  const left = a as Record<string, unknown>, right = b as Record<string, unknown>;
  const keys = Object.keys(left).filter(k => left[k] !== undefined);
  return keys.length === Object.keys(right).filter(k => right[k] !== undefined).length &&
    keys.every(key => sameSnapshot(left[key], right[key]));
}

/** The card, the selected plan and the instructions that would start must describe the same trip. */
export function validSavedJourney(journey: PlannedJourney): boolean {
  try {
    const { input, result, candidates, presentations, choiceVersion } = journey;
    if (journey.version !== 2 || !Array.isArray(input.points) || !Array.isArray(input.vehicles) ||
      (choiceVersion !== undefined && (!Number.isSafeInteger(choiceVersion) || choiceVersion < 0)) ||
      !Array.isArray(candidates.points) || !Array.isArray(candidates.parking) || !Array.isArray(candidates.stations) ||
      !Array.isArray(result.plans) || !Array.isArray(result.representatives) || !Array.isArray(result.gaps) ||
      !['travelOnly', 'travelWithEvents'].includes(result.comparisonTimeBasis) ||
      !Array.isArray(presentations) || presentations.length !== result.representatives.length) return false;
    prepareJourneyInput(input);
    const points = new Map<string, Point>();
    if ([...input.points, ...candidates.points].some(p => !register(points, p)) ||
      candidates.stations.some(s => !register(points, s.point) || !Array.isArray(s.entrances) ||
        s.entrances.some(p => !register(points, p))) ||
      candidates.parking.some(p => !register(points, p.point) || !Array.isArray(p.stationIds) ||
        !Array.isArray(p.permissions) || p.permissions.some(r =>
          !['ebike', 'car'].includes(r.kind) || typeof r.confirmed !== 'boolean')) ||
      result.gaps.some(g => typeof g.kind !== 'string')) return false;
    const plans = new Map(result.plans.map(plan => [plan.id, plan]));
    if (plans.size !== result.plans.length || result.plans.some(plan => !auditJourney(input, candidates, plan).passed) ||
      result.representatives.some(rep => !sameSnapshot(rep, plans.get(rep.id)))) return false;
    // Only pre-v3 comparisons omitted all splits. refreshJourneyChoices rebuilds
    // those cards on load. A missing split on a current card is corruption.
    const legacy = (choiceVersion ?? 0) < FIRST_ROUND_TRIP_CHOICE_VERSION &&
      presentations.every(card => card.roundTrip === undefined);
    // Recompute from audited, visible plans in search order. A reference that
    // depends on a discarded route or on driving-only lookups is never saved.
    const visible = result.plans.filter(plan => result.representatives.some(rep => rep.id === plan.id));
    const directDrive = legacy ? undefined :
      directDriveReference(visible, result.representatives, input, result.comparisonTimeBasis);
    if (!sameSnapshot(directDrive, result.directDrive)) return false;
    const expected = presentJourneys({ ...result, directDrive }, input);
    return expected.every((view, index) => {
      const card = presentations[index];
      const verified = legacy ? { ...view, roundTrip: undefined, roundTripDifference: undefined } : view;
      // Older releases phrased their explanatory notes differently.
      return Array.isArray(card.reasons) && card.reasons.every(reason => typeof reason === 'string') &&
        sameSnapshot({ ...verified, reasons: card.reasons }, card);
    });
  } catch { return false; }
}

/** Verify a running or paused execution without relying on any remaining recent comparison. */
export function validJourneyExecution(execution: JourneyExecution, anchors: ExecutionAnchors = {}): boolean {
  try {
    const { plan, nextStepIndex: index, state } = execution;
    if (execution.version !== 2 || !validExecutionPlan(plan, anchors)) return false;
    const steps = expandJourney(plan);
    if (!Number.isInteger(index) || index < 0 || index > steps.length || execution.done !== (index === steps.length) ||
      !sameSnapshot(steps, execution.steps)) return false;
    if (index === 0) return sameSnapshot(state, plan.initialState);
    const last = steps[index - 1];
    const action = last.parentActionIndex;
    // Only transit expands to multiple instructions. While in transit the person moves,
    // but the phase and private vehicles are unchanged from before the boarding.
    const partial = steps[index]?.parentActionIndex === action;
    const snapshot = partial ? plan.actionStates[action - 1] ?? plan.initialState : plan.actionStates[action];
    return sameSnapshot(state, { phase: snapshot.phase, vehiclePointIds: snapshot.vehiclePointIds,
      personPointId: partial ? last.to.id : snapshot.personPointId });
  } catch { return false; }
}
