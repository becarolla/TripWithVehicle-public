import type { Point } from '@trip/planner-core';
import type { ActiveJourneyV2 } from '../application/JourneyServiceV2';
import type { RecoverySnapshot, RecoveryVehicle } from '../application/RecoveryTypes';
import type { Profile, Progress } from '../application/Contracts';
import { DataLifetime, Place, PlanSet, TripContext } from '../domain/Models';
import { savedPlaceDeadline, stamp } from './RetentionClock';

export const FACTS = 'recovery.v3';
export const ACTIVE = 'journey.active.v2';
export const RECENT = 'journey.current.v2';

export function revision(): string {
  return Date.now().toString(36) + '-' + Math.random().toString(36).slice(2);
}

export function emptyFacts(): RecoverySnapshot {
  return { revision: '', state: 'empty', reason: '', task: 'unknown', vehicles: [], missing: [], canPlan: false };
}

export function routePlace(p: Point, lifetime: DataLifetime): Place {
  return { placeId: p.id, label: p.name, coord: { lat: p.lat, lng: p.lng, system: 'GCJ02' },
    roles: ['parking'], origin: 'provider', source: 'mixed', acquiredAtMs: lifetime.acquiredAtMs,
    expiresAtMs: lifetime.expiresAtMs };
}

export function copyNote(from: RecoveryVehicle, to: RecoveryVehicle): void {
  to.note = from.note;
  to.noteAtMs = from.noteAtMs;
  to.parkingId = from.parkingId;
}

function pointInTrip(active: ActiveJourneyV2, id: string): Place | undefined {
  for (const step of active.execution.steps) {
    if (step.to.id === id) return routePlace(step.to, active);
    if (step.from.id === id) return routePlace(step.from, active);
  }
  return undefined;
}

// Keep the human-confirmed facts separate from all provider-derived labels and positions.
export function executionFacts(active: ActiveJourneyV2, previous: RecoverySnapshot, profile: Profile | null,
  migrating: boolean): RecoverySnapshot {
  const execution = active.execution;
  const same = previous.tripId === active.tripId;
  const now = migrating ? undefined : Date.now();
  const facts = emptyFacts();
  facts.tripId = active.tripId;
  facts.revision = revision();
  facts.state = active.status === 'running' ? 'live' : 'ended';
  facts.completed = active.status === 'completed';
  facts.task = execution.state.phase === 'return' ? 'done' : 'pending';
  facts.stepIndex = execution.nextStepIndex;
  facts.hasProgress = execution.nextStepIndex > 0 || !!(same && (previous.hasProgress || previous.stepIndex || previous.legacyStep));
  facts.confirmedAtMs = same && previous.stepIndex === facts.stepIndex ? previous.confirmedAtMs : now;
  if (facts.state === 'ended') return endedSummary(facts);
  facts.personGoal = active.personGoal;
  facts.errand = facts.task === 'pending' ? active.errand : undefined;
  facts.origin = pointInTrip(active, execution.state.personPointId);
  facts.expiresAtMs = active.expiresAtMs;
  facts.canPlan = facts.state === 'live';
  const walked = execution.steps.slice(0, execution.nextStepIndex);
  for (const id of Object.keys(execution.state.vehiclePointIds)) {
    const old = same ? previous.vehicles.find(v => v.id === id) : undefined;
    const seed = active.goals?.find(v => v.id === id);
    const kind = seed?.kind ?? profile?.vehicles.find(v => v.vehicleId === id)?.kind ??
      execution.steps.find(s => s.vehicleId === id && !!s.vehicleKind)?.vehicleKind;
    if (!kind) continue;
    const pointId = execution.state.vehiclePointIds[id];
    const item: RecoveryVehicle = { id, kind, status: 'unknown', goal: seed?.goal,
      confirmedAtMs: old?.confirmedAtMs ?? now, reference: pointInTrip(active, pointId) ?? seed?.reference };
    const latest = walked.slice().reverse().find(s => s.vehicleId === id);
    const nextPickup = execution.steps.slice(execution.nextStepIndex).some(s => s.kind === 'pickup' && s.vehicleId === id);
    if (latest?.kind === 'park') {
      item.status = nextPickup ? 'pendingPickup' : (seed?.goal?.placeId === pointId || facts.completed ? 'atGoal' : 'parked');
      item.parkingId = active.tripId + '/' + id + '/' + latest.parentActionIndex.toString();
      // A replan restarts action numbering but keeps the trip ID. Preserve
      // an existing stop across later steps, never across a new parking.
      if (old?.parkingId && previous.stepIndex !== undefined) {
        if (walked.indexOf(latest) < previous.stepIndex) item.parkingId = old.parkingId;
        else if (old.parkingId === item.parkingId) item.parkingId += '/' + facts.revision;
      }
      const mark = active.bikeGateRecords?.find(m => m.vehicleId === id && m.parkActionIndex === latest.parentActionIndex);
      if (mark?.position) {
        item.point = routePlace(mark.position, active);
        item.point.source = 'location';
        if (item.point.coord) {
          item.point.coord.capturedAtMs = mark.position.capturedAtMs;
          item.point.coord.accuracyM = mark.position.accuracyM;
        }
        if (mark.position.capturedAtMs) stamp(item.point, mark.position.capturedAtMs);
      }
      if (mark?.gate) item.gate = mark.gate;
      if (old?.parkingId === item.parkingId) {
        copyNote(old, item);
        item.point = item.point ?? old.point;
        item.gate = item.gate ?? old.gate;
      } else item.confirmedAtMs = now;
    } else if (latest) {
      item.status = 'withPerson';
    } else if (old && active.remainingOnly !== undefined && seed?.parkingId) {
      // The user rechecked this parking occurrence in the remaining trip form.
      // Keep its independent note, but never send the user back to a superseded gate.
      item.status = old.status;
      copyNote(old, item);
      item.parkingId = seed.parkingId;
      item.point = seed.point;
      const samePoint = (old.point ?? old.reference)?.placeId === seed.point?.placeId;
      if (samePoint) item.gate = old.gate;
      else item.confirmedAtMs = now;
    } else if (facts.completed || seed?.goal?.placeId === pointId) {
      item.status = 'atGoal';
    } else {
      item.status = migrating ? 'unknown' : (nextPickup ? 'pendingPickup' : 'parked');
      item.parkingId = active.tripId + '/' + id + '/initial';
      if (old?.parkingId === item.parkingId) copyNote(old, item);
    }
    if (old?.status !== item.status) item.confirmedAtMs = now;
    facts.vehicles.push(item);
  }
  for (const v of active.settledVehicles ?? []) facts.vehicles.push({ id: v.id, kind: v.kind, status: 'atGoal',
    confirmedAtMs: v.confirmedAtMs, goal: v.goal });
  return facts;
}

export function legacyFacts(trip: TripContext, plans: PlanSet | null, progress: Progress): RecoverySnapshot {
  const facts = emptyFacts();
  facts.tripId = trip.tripId;
  facts.legacy = true;
  facts.legacyStep = progress.stepIndex;
  facts.hasProgress = progress.stepIndex > 0;
  facts.revision = revision();
  facts.state = progress.state === 'running' ? 'live' : 'ended';
  facts.completed = progress.state === 'completed';
  const plan = plans?.candidatePlans.find(p => p.planId === progress.planId);
  const finished = progress.steps.filter(s => s.done);
  const confirmed = finished.length ? finished[finished.length - 1].toActionIndex + 1 : 0;
  const actions = plan?.actions.slice(0, confirmed) ?? [];
  facts.task = actions.some(a => a.type === 'errand') || facts.completed ? 'done' : (plan ? 'pending' : 'unknown');
  facts.confirmedAtMs = progress.updatedAtSec * 1000 || undefined;
  if (facts.state === 'ended') return endedSummary(facts);
  facts.personGoal = trip.personGoal;
  if (facts.task !== 'done') facts.errand = trip.errand;
  facts.origin = trip.places.find(p => p.placeId === progress.personAtPlaceId);
  for (const v of trip.vehicles.filter(v => v.usableThisTrip)) {
    const id = v.vehicleId;
    const last = actions.slice().reverse().find(a => a.vehicleId === id);
    const parked = last?.type === 'park';
    const pending = plan?.actions.slice(confirmed).some(a => a.vehicleId === id && a.type === 'pickup');
    const pos = progress.vehiclesAt[id];
    const item: RecoveryVehicle = { id, kind: v.kind, confirmedAtMs: facts.confirmedAtMs,
      status: !pos ? 'unknown' : last?.type === 'pickup' ? 'withPerson' : pos === v.goalPlaceId && !pending ? 'atGoal' : parked || pending ? 'pendingPickup' : 'unknown',
      reference: trip.places.find(p => p.placeId === pos), goal: trip.places.find(p => p.placeId === v.goalPlaceId) };
    if (item.status === 'pendingPickup') item.parkingId = trip.tripId + '/' + id + '/' + (last ? actions.indexOf(last) : -1).toString();
    facts.vehicles.push(item);
  }
  facts.canPlan = facts.state === 'live';
  return facts;
}

// Only these outcome fields survive completion or early termination. In particular,
// never copy locations, parking references, notes, vehicle lists or arbitrary old fields.
export function endedSummary(facts: RecoverySnapshot): RecoverySnapshot {
  return { state: 'ended', revision: facts.revision, tripId: facts.tripId, completed: !!facts.completed,
    reason: facts.completed ? '已确认完成' : '已提前结束', task: facts.task,
    confirmedAtMs: facts.confirmedAtMs, stepIndex: facts.stepIndex, hasProgress: facts.hasProgress,
    legacy: facts.legacy, legacyStep: facts.legacyStep, vehicles: [], missing: [], canPlan: false };
}

export function stopRoute(facts: RecoverySnapshot, reason: string): void {
  if (facts.state === 'live' || facts.state === 'blocked') facts.state = 'needsReview';
  facts.reason = reason;
  facts.revision = revision();
  facts.expiresAtMs = undefined;
  facts.canPlan = facts.state === 'needsReview' && facts.task !== 'unknown';
}

export function scrubFacts(facts: RecoverySnapshot, now: number, forget: boolean): void {
  const valid = (p?: Place): Place | undefined => p && !forget && savedPlaceDeadline(p, now) ? p : undefined;
  facts.origin = valid(facts.origin);
  facts.errand = valid(facts.errand);
  facts.personGoal = valid(facts.personGoal);
  for (const v of facts.vehicles) {
    v.point = valid(v.point); v.reference = valid(v.reference); v.goal = valid(v.goal);
    if (!v.reference || forget) v.gate = undefined;
  }
  facts.missing = [];
  if (facts.state === 'ended') { facts.canPlan = false; return; }
  if (facts.task === 'unknown') facts.missing.push('办事进度');
  if (!facts.origin) facts.missing.push('人现在的位置');
  if (!facts.personGoal) facts.missing.push('人的终点');
  if (facts.task === 'pending' && !facts.errand) facts.missing.push('办事地点');
  for (const v of facts.vehicles) {
    const label = v.kind === 'car' ? '汽车' : '电瓶车';
    if (v.status === 'atGoal') continue;
    if (!v.point) facts.missing.push(label + '实际位置');
    if (!v.goal) facts.missing.push(label + '归处');
  }
  facts.canPlan = (facts.state === 'live' || facts.state === 'needsReview') && facts.task !== 'unknown' &&
    facts.vehicles.every(v => v.status !== 'unknown');
}
