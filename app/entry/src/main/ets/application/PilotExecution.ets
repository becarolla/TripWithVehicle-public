import type { JourneyInstruction, JourneyPlan, PlannedJourney } from '@trip/planner-core';
import type { ActiveJourneyV2, SavedJourneyV2 } from './JourneyServiceV2';
import type { RecoverySnapshot } from './RecoveryTypes';
import { EXPIRED } from '../storage/RetentionClock';
import { pilotMetrics, planMode } from './PilotMetrics';
import { fleetGroup, recordAdoption } from './PilotPlanning';
import { State, countAction, first, flow, increase, localDate, milestone, page, step } from './PilotStore';
import { pilotDiagnostic } from './PilotDiagnostic';

interface Adoption {
  rank: number;
  preference: string;
  tradeoff?: string;
}

// Only compare the cards the user could actually start, using the comparison time shown on screen.
export function adoption(journey: PlannedJourney, selected: JourneyPlan): Adoption {
  const rank = journey.presentations.findIndex(p => p.planId === selected.id) + 1;
  const choice: Adoption = { rank: rank, preference: 'unknown' };
  const cards = journey.presentations.filter(p => p.canStart);
  const picked = cards.find(p => p.planId === selected.id);
  if (!picked) return choice;
  if (cards.length === 1) { choice.preference = 'only'; return choice; }
  let fastest = Infinity;
  let fastestWalk = 0;
  let shortest = Infinity;
  for (const card of cards) {
    const plan = journey.result.plans.find(p => p.id === card.planId);
    const walk = plan?.totals.walkingM;
    const time = card.comparedTimeSec;
    if (card.timeBasis !== picked.timeBasis || walk === null || walk === undefined || time === null ||
      !Number.isFinite(walk) || !Number.isFinite(time)) return choice;
    if (time < fastest) { fastest = time; fastestWalk = walk; }
    shortest = Math.min(walk, shortest);
  }
  if (picked.comparedTimeSec === null || selected.totals.walkingM === null) return choice;
  const extra = picked.comparedTimeSec - fastest;
  const saved = fastestWalk - selected.totals.walkingM;
  const least = selected.totals.walkingM === shortest;
  choice.preference = extra === 0 ? (least ? 'both' : 'fastest') : least ? 'leastWalk' : 'other';
  choice.tradeoff = (extra <= 0 ? 'zero' : extra <= 300 ? 'le5' : extra <= 900 ? 'le15' : 'gt15') + '.' +
    (saved <= 0 ? 'none' : saved <= 200 ? 'le200' : saved <= 500 ? 'le500' : 'gt500');
  return choice;
}

function temporaryStop(steps: JourneyInstruction[], index: number): boolean {
  const park = steps[index];
  if (park.kind !== 'park' || !park.vehicleId) return false;
  const pickup = steps.slice(index + 1).find(s => s.kind === 'pickup' && s.vehicleId === park.vehicleId);
  return pickup !== undefined && pickup.from.id === park.to.id;
}

function confirmedPickup(active: ActiveJourneyV2, index: number): boolean {
  const steps = active.execution.steps;
  const pickup = steps[index];
  if (pickup.kind !== 'pickup' || !pickup.vehicleId) return false;
  for (let i = index - 1; i >= 0; i--) {
    const prior = steps[i];
    if (prior.vehicleId === pickup.vehicleId && prior.kind === 'park') return prior.to.id === pickup.from.id;
  }
  // A replacement route may start after the matching park. A normal initial pickup does not count.
  const seed = active.goals?.find(v => v.id === pickup.vehicleId);
  return !!seed?.parkingId && (seed.status === 'pendingPickup' || seed.status === 'parked') &&
    seed.reference?.placeId === pickup.from.id;
}

export function started(saved: SavedJourneyV2, active: ActiveJourneyV2): void {
  try {
    const day = localDate();
    const id = saved.calculationId ?? '';
    const early = saved.journey.preview === true;
    if (saved.recoveryRevision) {
      const bucket = saved.deferredVehicleIds?.length ? 'reduced' : 'same';
      pilotMetrics.write((s: State): void => {
        increase(page(s,day),'remaining_adopted',bucket);
        recordAdoption(s,id,early);
      });
      return;
    }
    const mode = planMode(active.execution.plan);
    const fleet = fleetGroup(saved.journey.input);
    const choice = adoption(saved.journey,active.execution.plan);
    const steps = active.execution.steps;
    const pickup = steps.some((item,index) => item.kind === 'park' && temporaryStop(steps,index));
    pilotMetrics.write((s: State): void => {
      const row = page(s,day);
      if (choice.rank > 0 && choice.rank <= 3) increase(row,'plan_adopted',choice.rank.toString()+'.'+mode);
      increase(row,'adopt_preference',choice.preference);
      if (choice.tradeoff) increase(row,'adopt_tradeoff',choice.tradeoff);
      countAction(s,row,'trip_started',fleet+'.'+mode);
      if (first(s,'first_trip_started')) increase(row,'first_trip_started',mode);
      milestone(s,'activation','start');
      s.running = { day: day, fleet: fleet, steps: 0 };
      s.pickup = pickup ? flow(day) : undefined;
      if (pickup) step(s,'pickup_flow','start');
      recordAdoption(s,id,early);
    });
  } catch (_) { /* An optional measurement must never change a successful start. */ }
}

interface ConfirmedStep {
  phase: string;
  kind: string;
  park: boolean;
  pickup?: string;
  record?: string;
}

function confirmedSteps(active: ActiveJourneyV2, start: number): ConfirmedStep[] {
  const execution = active.execution;
  const errand = execution.steps.findIndex(s => s.kind === 'errand');
  const events: ConfirmedStep[] = [];
  for (let i = start; i < execution.nextStepIndex; i++) {
    const item = execution.steps[i];
    const returning = execution.plan.initialState.phase === 'return' || (errand >= 0 && i > errand);
    const event: ConfirmedStep = { phase: item.kind === 'errand' ? 'errand' : returning ? 'return' : 'outbound',
      kind: item.kind, park: temporaryStop(execution.steps,i) };
    if (confirmedPickup(active,i) && item.vehicleKind) event.pickup = item.vehicleKind === 'car' ? 'car' : 'bike';
    if (item.kind === 'park') {
      const mark = active.bikeGateRecords?.find(r => r.parkActionIndex === item.parentActionIndex &&
        r.vehicleId === item.vehicleId && r.parkingId === item.to.id);
      if (mark?.position) event.record = mark.gate ? 'both' : 'position';
      else if (mark?.gate) event.record = 'gate';
    }
    events.push(event);
  }
  return events;
}

function finishGroup(active: ActiveJourneyV2): string {
  const ids = Object.keys(active.execution.plan.initialState.vehiclePointIds);
  if (ids.length < 2) return ids.length ? 'one' : 'none';
  const initial = active.execution.plan.initialState.vehiclePointIds;
  return ids.every(id => initial[id] !== active.execution.plan.vehicleFinalPointIds[id]) ? 'twoMoveBoth' : 'twoOther';
}

/** A destination can confirm multiple child steps in one successful storage transaction. */
export function progressed(active: ActiveJourneyV2, start: number): void {
  try {
    const day = localDate();
    const events = confirmedSteps(active,start);
    const completed = active.status === 'completed';
    const fleet = finishGroup(active);
    pilotMetrics.write((s: State): void => {
      const row = page(s,day);
      for (const event of events) {
        countAction(s,row,'stage_completed',event.phase+'.'+event.kind);
        if (event.record) increase(row,'parking_recorded',event.record);
        if (event.park) step(s,'pickup_flow','park');
        if (event.kind === 'errand') step(s,'pickup_flow','errand');
        if (event.phase === 'return') step(s,'pickup_flow','return');
        if (event.pickup) {
          increase(row,'vehicle_pickup_confirmed',event.pickup);
          step(s,'pickup_flow','pickup');
        }
      }
      const total = Math.min(21,(s.running?.steps ?? start)+events.length);
      if (s.running) s.running.steps = total;
      if (!completed) return;
      increase(row,'trip_finished',total <= 5 ? 'le5' : total <= 10 ? 'le10' : total <= 20 ? 'le20' : 'gt20');
      if (first(s,'first_trip_finished')) increase(row,'first_trip_finished',s.running?.fleet ?? fleet);
      if (s.milestones.includes('activation/start')) milestone(s,'activation','finish');
      if (s.pickup?.steps.includes('pickup')) step(s,'pickup_flow','finish');
      s.running = undefined;
      s.pickup = undefined;
    });
  } catch (_) { /* Confirmed progress is authoritative. */ }
}

export function ended(facts: RecoverySnapshot, completed: boolean): void {
  const day = localDate();
  const pending = facts.vehicles.some(v => v.status === 'pendingPickup' || v.status === 'parked');
  const phase = facts.task === 'done' ? 'return' : 'outbound';
  pilotMetrics.write((s: State): void => {
    const row = page(s,day);
    if (completed) increase(row,'trip_manual_finish');
    else increase(row,'trip_ended_early',phase+'.'+(pending ? 'pending' : 'clear'));
    s.running = undefined;
    s.pickup = undefined;
  });
}

export function storageFailure(source: 'start' | 'progress' | 'recovery', error: Error): void {
  const message = error?.message;
  if (message === EXPIRED || message === '记录已变，请重新核对。' || message === '请先处理未完行程' ||
    message === '本机资料已更新，请返回首页重试。' || message === '已继续处理上次清除，请重新打开。') return;
  pilotMetrics.record('storage_failed',source);
  pilotDiagnostic.capture('storage','storage');
}

export function navigation(kind: string, opened: boolean, code?: number): void {
  pilotMetrics.record(opened ? 'navigation_opened' : 'navigation_failed',kind);
  if (!opened) pilotDiagnostic.capture('navigation','other',code);
}
