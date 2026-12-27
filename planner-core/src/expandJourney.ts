import { JourneyPlan, Point, Quantity, TransitLine } from './contracts';

export interface JourneyInstruction {
  kind: 'walk' | 'pickup' | 'drive' | 'ebike' | 'park' | 'board' | 'ride' | 'alight' | 'errand';
  from: Point;
  to: Point;
  vehicleId?: string;
  vehicleKind?: 'car' | 'ebike';
  transit?: TransitLine;
  durationSec: Quantity;
  distanceM: Quantity;
  estimateNote?: string;
  /** Display detail only. Plan totals come from the parent quotes once, never this list. */
  accounting: 'detail-only';
  parentActionIndex: number;
}

/** Mandatory detail expansion, without a platform-specific view or map launcher. */
export function expandJourney(plan: JourneyPlan): JourneyInstruction[] {
  const steps: JourneyInstruction[] = [];
  const vehicleKinds = new Map<string, 'car' | 'ebike'>();
  for (const action of plan.actions) {
    if (action.kind === 'travel' && action.vehicleId !== undefined && (action.mode === 'drive' || action.mode === 'ebike')) {
      vehicleKinds.set(action.vehicleId, action.mode === 'drive' ? 'car' : 'ebike');
    }
  }
  for (let index = 0; index < plan.actions.length; index++) {
    const action = plan.actions[index];
    if (action.kind !== 'travel') {
      steps.push({ kind: action.kind, from: action.at, to: action.at,
        vehicleId: action.kind === 'errand' ? undefined : action.vehicleId,
        vehicleKind: action.kind === 'errand' ? undefined : vehicleKinds.get(action.vehicleId),
        durationSec: null, distanceM: null, accounting: 'detail-only', parentActionIndex: index });
      continue;
    }
    if (action.mode !== 'transit') {
      steps.push({ kind: action.mode, from: action.quote.from, to: action.quote.to,
        vehicleId: action.vehicleId, vehicleKind: action.vehicleId === undefined ? undefined : vehicleKinds.get(action.vehicleId),
        durationSec: action.durationSec, distanceM: action.quote.distanceM,
        estimateNote: action.estimate === undefined ? undefined : '自行车路线，电瓶车时长×0.6估算',
        accounting: 'detail-only', parentActionIndex: index });
      continue;
    }
    for (const section of action.quote.sections) {
      if (section.mode === 'walk') {
        steps.push({ kind: 'walk', from: section.from, to: section.to,
          durationSec: section.durationSec, distanceM: section.distanceM,
          accounting: 'detail-only', parentActionIndex: index });
      } else if (section.mode === 'transit' && section.transit !== undefined) {
        const transit = section.transit;
        steps.push({ kind: 'board', from: transit.boarding, to: transit.boarding, transit,
          durationSec: null, distanceM: null, accounting: 'detail-only', parentActionIndex: index });
        steps.push({ kind: 'ride', from: transit.boarding, to: transit.alighting, transit,
          durationSec: section.durationSec, distanceM: section.distanceM,
          accounting: 'detail-only', parentActionIndex: index });
        steps.push({ kind: 'alight', from: transit.alighting, to: transit.alighting, transit,
          durationSec: null, distanceM: null, accounting: 'detail-only', parentActionIndex: index });
      } else {
        throw new Error('Cannot display an incomplete public-transport section as a generic transit step');
      }
    }
  }
  return steps;
}
