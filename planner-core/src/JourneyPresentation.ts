import { JourneyInput, JourneyPlan, JourneyResult, Quantity, RoundTripTimes, DirectDriveReference } from './contracts';
import { canStartPlan, comparisonTime, roundTripTimes, roundTripTradeoff } from './Comparison';
import { expandJourney, JourneyInstruction } from './expandJourney';

export interface PlanPresentation {
  planId: string;
  canStart: boolean;
  referencePlanId?: string;
  timeBasis: JourneyResult['comparisonTimeBasis'];
  comparedTimeSec: Quantity;
  /** Negative means less than the reference. Null is unknown, never zero. */
  difference: { timeSec: Quantity; walkingM: Quantity; transfers: Quantity; vehicleOperations: Quantity };
  departure: { mode: 'walk' | 'transit' | 'drive' | 'ebike' | 'none'; vehicleId?: string };
  reasons: string[];
  steps: JourneyInstruction[];
  roundTrip: RoundTripTimes;
  roundTripDifference?: { comparedPlanId: string; outboundSec: number; returnSec: number; totalSec: number };
  directDrive?: DirectDriveReference;
}
function subtract(a: Quantity, b: Quantity): Quantity { return a === null || b === null ? null : a - b; }

/** An extra option is always appended. Prefer its tradeoff, phrased from the earlier arrival. */
function highlightedTradeoff(result: JourneyResult, input: JourneyInput):
  { planId: string; difference: PlanPresentation['roundTripDifference'] } | undefined {
  const cards = result.representatives;
  for (let i = cards.length - 1; i > 0; i--) {
    const delta = roundTripTradeoff(cards[i], cards.slice(0, i), result.comparisonTimeBasis, input);
    if (!delta) continue;
    const fasterOut = delta.outbound < 0;
    const sign = fasterOut ? 1 : -1;
    return { planId: fasterOut ? cards[i].id : delta.comparedPlanId,
      difference: { comparedPlanId: fasterOut ? delta.comparedPlanId : cards[i].id,
        outboundSec: sign * delta.outbound, returnSec: sign * delta.returning, totalSec: sign * delta.total || 0 } };
  }
  return undefined;
}

export function presentJourneys(result: JourneyResult, input?: JourneyInput): PlanPresentation[] {
  const highlight = input && highlightedTradeoff(result, input);
  // A completed return can still be the historical zero-cost reference even with no steps left to start.
  const ready = result.representatives.filter(p => p.status === 'ready').sort((a, b) =>
    (comparisonTime(a.totals, result.comparisonTimeBasis) ?? Infinity) -
    (comparisonTime(b.totals, result.comparisonTimeBasis) ?? Infinity));
  const reference: JourneyPlan | undefined = ready[0];
  return result.representatives.map(plan => {
    const first = plan.actions.find(a => a.kind === 'travel');
    const reasons = plan.timingNotes.slice();
    for (const claim of plan.parkingClaims) reasons.push('需确认可停' +
      (claim.kind === 'ebike' ? '电瓶车' : '汽车') + '：' + claim.point.name);
    if (result.truncated) reasons.push('仅比较本次已覆盖的走法，不代表所有可能路线');
    return {
      planId: plan.id, canStart: canStartPlan(plan), referencePlanId: reference?.id,
      timeBasis: result.comparisonTimeBasis,
      comparedTimeSec: comparisonTime(plan.totals, result.comparisonTimeBasis),
      difference: {
        timeSec: subtract(comparisonTime(plan.totals, result.comparisonTimeBasis), reference
          ? comparisonTime(reference.totals, result.comparisonTimeBasis) : null),
        walkingM: subtract(plan.totals.walkingM, reference?.totals.walkingM ?? null),
        transfers: subtract(plan.totals.transitTransfers, reference?.totals.transitTransfers ?? null),
        vehicleOperations: reference ? plan.totals.vehicleOperations - reference.totals.vehicleOperations : null
      },
      departure: first?.kind === 'travel' ? { mode: first.mode, vehicleId: first.vehicleId } : { mode: 'none' },
      reasons, steps: expandJourney(plan),
      roundTrip: input === undefined ? { outboundSec: null, returnSec: null } : roundTripTimes(plan, input, result.comparisonTimeBasis),
      roundTripDifference: highlight?.planId === plan.id ? highlight.difference : undefined,
      directDrive: result.directDrive?.planId === plan.id && result.directDrive.complete ? result.directDrive : undefined
    };
  });
}
