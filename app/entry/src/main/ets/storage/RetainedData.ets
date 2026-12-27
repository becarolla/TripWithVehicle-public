import { preferences } from '@kit.ArkData';
import { ExecutionAnchors, ExecutionVehicleAnchor, Point, validJourneyExecution, validPoint, validSavedJourney } from '@trip/planner-core';
import { DataLifetime, Place, PlanSet, TripContext, Vehicle } from '../domain/Models';
import { Profile, Progress, TripDraft, VehicleDefault } from '../application/Contracts';
import type { ActiveJourneyV2, SavedJourneyV2 } from '../application/JourneyServiceV2';
import type { RecoverySnapshot, RecoveryVehicle } from '../application/RecoveryTypes';
import { ACTIVE, FACTS, RECENT, emptyFacts, endedSummary, executionFacts, legacyFacts, revision, scrubFacts, stopRoute } from './RecoveryFacts';
import { clockUncertain, deadline, savedPlaceDeadline, stamp } from './RetentionClock';

export type Entries = Map<string, preferences.ValueType>;
interface ActivePointer { tripId: string }
export const CLOCK = 'retention.clock.v3';
export const MIGRATED = 'retention.version';
export const REMOVE_MAP = 'retention.withdraw';
export const REMOVE_ALL = 'retention.erase';
export const RECHECK = '资料已失效或无法核对，请补选地点。';
export interface SweepResult { changed: boolean; end: number; resetClock: boolean }

type IntegritySource = 'recent' | 'active';
let integrityObserver: ((source: IntegritySource) => void) | undefined;
export function setIntegrityObserver(listener?: (source: IntegritySource) => void): void {
  integrityObserver = listener;
}
function reportDamage(source: IntegritySource): void {
  try { integrityObserver?.(source); } catch (_) { /* Clearing a damaged record is independent of diagnostics. */ }
}

export function readValue<T>(data: Entries, key: string): T | null {
  const value = data.get(key);
  if (typeof value !== 'string' || !value) return null;
  try { return JSON.parse(value) as T; } catch (_) { return null; }
}
export function factsOf(data: Entries): RecoverySnapshot {
  return readValue<RecoverySnapshot>(data, FACTS) ?? emptyFacts();
}

// Only the migration reader knows about the old stand-alone parking format.
interface StoredFacts extends RecoverySnapshot { onlyNotes?: boolean }
interface StoredVehicle extends RecoveryVehicle { writtenPlaceId?: string }

function legacyKeys(id: string): string[] {
  const prefix = 'trip.' + id;
  return [prefix + '.context.v1', prefix + '.plans.v1', prefix + '.progress.v1'];
}

export function dropLegacy(data: Entries): void {
  const active = readValue<ActivePointer>(data, 'activeTrip.v1');
  if (active) for (const key of legacyKeys(active.tripId)) data.delete(key);
  data.delete('activeTrip.v1');
}

export function invalidatePoint(data: Entries, id: string): void {
  const token = JSON.stringify(id);
  const depends = (key: string): boolean => {
    const text = data.get(key);
    return typeof text === 'string' && text.includes(token);
  };
  const facts = factsOf(data);
  const pointer = readValue<ActivePointer>(data, 'activeTrip.v1');
  const affectsLegacy = !!pointer && legacyKeys(pointer.tripId).some(depends);
  if (depends(ACTIVE) || affectsLegacy || depends(FACTS)) {
    if (facts.origin?.placeId === id) facts.origin = undefined;
    if (facts.errand?.placeId === id) facts.errand = undefined;
    if (facts.personGoal?.placeId === id) facts.personGoal = undefined;
    for (const v of facts.vehicles) {
      if (v.point?.placeId === id) v.point = undefined;
      if (v.goal?.placeId === id) v.goal = undefined;
      if (v.reference?.placeId === id) v.reference = undefined;
      v.gate = undefined;
    }
    stopRoute(facts, '地点资料已更新，请核对余程。');
    data.set(FACTS, JSON.stringify(facts));
    data.delete(ACTIVE);
    if (affectsLegacy) dropLegacy(data);
  }
  if (depends(RECENT)) data.delete(RECENT);
  for (const key of Array.from(data.keys())) {
    if (key.startsWith('trip.') && key.endsWith('.v1') && depends(key)) data.delete(key);
  }
}

function damaged(): RecoverySnapshot {
  const facts = emptyFacts();
  facts.state = 'needsReview';
  facts.revision = revision();
  facts.reason = '部分旧记录无法读取。请核对是否办完、车是否已取。';
  return facts;
}

function routeAnchor(place?: Place): Point | undefined {
  if (place === undefined) return undefined;
  if (!place.coord || place.coord.system !== 'GCJ02') throw new Error('行程地点无法核对');
  return { id: place.placeId, name: place.label, lat: place.coord.lat, lng: place.coord.lng, system: 'GCJ02' };
}

function coherent(active: ActiveJourneyV2): boolean {
  try {
    if (typeof active.tripId !== 'string' || !active.tripId ||
      !['running','completed','abandoned'].includes(active.status) ||
      (active.settledVehicles !== undefined && !validVehicles(active.settledVehicles))) return false;
    if (active.roadsidePointIds !== undefined && (!Array.isArray(active.roadsidePointIds) ||
      active.roadsidePointIds.some(id => typeof id !== 'string'))) return false;
    if (active.bikeGateStops !== undefined && (!Array.isArray(active.bikeGateStops) ||
      active.bikeGateStops.some(s => !validPoint(s.parking) || !validPoint(s.station)))) return false;
    if (active.bikeGateRecords !== undefined && (!Array.isArray(active.bikeGateRecords) ||
      active.bikeGateRecords.some(r => !validPoint(r.station) || typeof r.gate !== 'string' ||
        (r.position !== undefined && !validPoint(r.position))))) return false;
    const anchors: ExecutionAnchors = { personGoal: routeAnchor(active.personGoal), errand: routeAnchor(active.errand) };
    if (active.goals !== undefined) {
      if (!validVehicles(active.goals)) return false;
      anchors.vehicles = active.goals.map((v: RecoveryVehicle): ExecutionVehicleAnchor => {
        return { id: v.id, kind: v.kind, reference: routeAnchor(v.reference), goal: routeAnchor(v.goal) };
      });
    }
    const e = active.execution;
    return validJourneyExecution(e, anchors) && (active.status !== 'running' || !e.done) &&
      (active.status !== 'completed' || e.done) &&
      (active.remainingOnly === undefined || active.remainingOnly === (e.plan.initialState.phase === 'return'));
  } catch (_) { return false; }
}

function validVehicles(vehicles: RecoveryVehicle[]): boolean {
  return Array.isArray(vehicles) && vehicles.every(v => typeof v?.id === 'string' && !!v.id &&
    (v.kind === 'ebike' || v.kind === 'car'));
}

function coherentRecent(recent: SavedJourneyV2): boolean {
  return typeof recent.tripId === 'string' && !!recent.tripId &&
    (recent.deferredVehicleIds === undefined || (Array.isArray(recent.deferredVehicleIds) &&
      recent.deferredVehicleIds.every(id => typeof id === 'string'))) &&
    (recent.settledVehicles === undefined || validVehicles(recent.settledVehicles)) &&
    (recent.profileBasis === undefined || Array.isArray(recent.profileBasis?.vehicles)) &&
    validSavedJourney(recent.journey);
}

// One sweep covers orphaned historical keys as well as the pointers the UI still exposes.
export function sweep(data: Entries, now: number, firstRead: boolean, withdraw: boolean, previous?: Entries): SweepResult {
  const previousClock = Number(data.get(CLOCK) ?? 0);
  const reset = clockUncertain(now) || !Number.isSafeInteger(previousClock) || previousClock > now;
  const forget = withdraw || reset;
  let changed = forget;
  let end = Infinity;
  const migrating = !data.has(MIGRATED);
  if (data.has(MIGRATED) && data.get(MIGRATED) !== 3) throw new Error('本机资料版本不兼容，请更新应用或清除本机出行资料。');
  const reason = withdraw ? '联网选择已变化，请重新核对仍需使用的地点。' :
    reset ? '设备时间无法核对，请检查时钟并重选地点。' : RECHECK;
  let profile = readValue<Profile>(data, 'profile.v1');
  const storedFacts = readValue<StoredFacts>(data, FACTS);
  let facts: RecoverySnapshot | null = storedFacts;
  const oldHistory = data.delete('parking.kept.v1');
  if (oldHistory) changed = true;
  if (storedFacts?.state === 'ended' && storedFacts.onlyNotes) {
    data.delete(FACTS);
    facts = null;
    changed = true;
  }
  if (data.has('profile.v1') && (!profile || !Array.isArray(profile.vehicles) || profile.vehicles.some(v => !v?.vehicleId))) {
    profile = null;
    data.delete('profile.v1');
    if (!facts && !data.has(ACTIVE) && !data.has('activeTrip.v1')) facts = damaged();
    changed = true;
  }
  if (data.has(FACTS) && (!facts || !Array.isArray(facts.vehicles))) facts = damaged();
  const active = readValue<ActiveJourneyV2>(data, ACTIVE);
  const recent = readValue<SavedJourneyV2>(data, RECENT);
  const legacy = readValue<ActivePointer>(data, 'activeTrip.v1');
  const currentDraft = readValue<TripDraft>(data, 'draft.current.v1');
  const referenced = new Set<string>();
  const valid = new Set<string>();
  const places: Place[] = [];
  const stored = readValue<Place[]>(data, 'places.v1');
  const allowed = (item: DataLifetime): boolean => {
    const limit = forget ? 0 : deadline(item, now);
    if (limit) end = Math.min(end, limit);
    return limit > 0;
  };
  const add = (p?: Place): void => { if (p) referenced.add(p.placeId); };
  const remember = (v: Vehicle): void => { referenced.add(v.currentPlaceId); referenced.add(v.goalPlaceId); };
  if (Array.isArray(stored)) {
    for (const p of stored) {
      if (p?.placeId && savedPlaceDeadline(p, now) && allowed(p)) {
        valid.add(p.placeId); places.push(p);
      } else changed = true;
    }
  }
  if (profile) {
    // Whitelist the old goal, never the last position. Also covers an old
    // backup reopened after the first upgrade and drops historical timestamps.
    profile.vehicles = profile.vehicles.map((v: VehicleDefault): VehicleDefault => {
      return { vehicleId: v.vehicleId, kind: v.kind, goalPlaceId: valid.has(v.goalPlaceId) ? v.goalPlaceId : '' };
    });
    if (!valid.has(profile.homePlaceId ?? '')) profile.homePlaceId = undefined;
    if (!valid.has(profile.workPlaceId ?? '')) profile.workPlaceId = undefined;
    profile.knownParkingPlaceIds = (profile.knownParkingPlaceIds ?? []).filter(id => valid.has(id));
    for (const v of profile.vehicles) referenced.add(v.goalPlaceId);
    referenced.add(profile.homePlaceId ?? ''); referenced.add(profile.workPlaceId ?? '');
    profile.knownParkingPlaceIds.forEach(id => { referenced.add(id); });
    data.set('profile.v1', JSON.stringify(profile));
  }
  if (data.has(ACTIVE)) {
    const ok = active !== null && (previous?.get(ACTIVE) === data.get(ACTIVE) || coherent(active));
    // A rejected write must not replace the last known good execution or its parking evidence.
    if (!ok && previous) throw new Error('本次行程进度无法核对，已保留原记录。');
    if (!facts || (facts.state === 'ended' && active?.status === 'running')) {
      try { facts = ok && active ? executionFacts(active, emptyFacts(), profile, true) : damaged(); }
      catch (_) { facts = damaged(); }
    }
    if (ok && (active?.status === 'completed' || active?.status === 'abandoned')) {
      data.delete(ACTIVE);
      changed = true;
    } else if (ok && active?.settledVehicles) {
      for (const v of active.settledVehicles) if (v.goal && !allowed(v.goal)) v.goal = undefined;
      data.set(ACTIVE, JSON.stringify(active));
    }
    if (data.has(ACTIVE) && (!active || !ok || !allowed(active))) {
      // Independent parking confirmations remain useful when only the route is broken.
      // Normal expiry/withdrawal rules still apply to their own map references below.
      if (ok) for (const v of facts.vehicles) v.gate = undefined;
      stopRoute(facts, ok ? reason : '旧行程不完整，请核对最近一次实际进度。');
      data.delete(ACTIVE);
      changed = true;
      if (!ok && !forget) reportDamage('active');
    }
  }
  if (data.has(RECENT)) {
    const ok = recent !== null && (previous?.get(RECENT) === data.get(RECENT) || coherentRecent(recent));
    if (!ok && previous) throw new Error('本次行程方案无法核对，已保留原记录。');
    if (!ok || !recent || !allowed(recent)) {
      data.delete(RECENT);
      changed = true;
      if (!ok && !forget) reportDamage('recent');
    }
  }
  // Old comparison metadata duplicated a historical profile position.
  // Keep the actual journey for review but force a fresh confirmation.
  if (recent?.profileBasis && data.has(RECENT) && Array.isArray(recent.profileBasis.vehicles) &&
    recent.profileBasis.vehicles.some(v => !v?.vehicleId)) {
    recent.profileBasis.vehicles = [];
    data.set(RECENT, JSON.stringify(recent));
  }
  if (recent?.settledVehicles && data.has(RECENT)) {
    for (const v of recent.settledVehicles) if (v.goal && !allowed(v.goal)) v.goal = undefined;
    data.set(RECENT, JSON.stringify(recent));
  }
  // Check V1 as one dependency group. A missing acquisition time on a plan is not its computedAtSec.
  if (data.has('activeTrip.v1')) {
    const keys = legacyKeys(legacy?.tripId ?? '');
    const trip = readValue<TripContext>(data, keys[0]);
    const plans = readValue<PlanSet>(data, keys[1]);
    const progress = readValue<Progress>(data, keys[2]);
    // 1.0.2 kept the V1 pointer after completion. Only two running trips conflict.
    const distinct = !!facts && !facts.legacy && facts.tripId !== legacy?.tripId;
    const conflict = distinct && progress?.state === 'running' && facts?.state !== 'ended';
    let older = damaged();
    try { if (trip && progress) older = legacyFacts(trip, plans, progress); } catch (_) { older = damaged(); }
    if (distinct && progress?.state !== 'running') {
      dropLegacy(data);
      changed = true;
    } else if (older.state === 'ended') {
      // Even expired plans can have a confirmed terminal step.
      facts = older;
      dropLegacy(data);
    } else if (conflict && facts) {
      for (const v of older.vehicles) {
        const existing = facts.vehicles.find(p => p.id === v.id);
        if (existing) existing.status = 'unknown';
        else facts.vehicles.push(v);
      }
      facts.task = 'unknown';
      stopRoute(facts, '检测到两份未完进度，请按原车逐一核对，不沿用冲突路线。');
      data.delete(ACTIVE); dropLegacy(data); changed = true;
    } else if (!trip || !progress || !plans || !Array.isArray(progress.steps) || !Array.isArray(plans.candidatePlans) || !allowed(plans) || !Array.isArray(trip.places) || !trip.places.every(p => p && valid.has(p.placeId))) {
      facts = facts?.legacy ? facts : older;
      stopRoute(facts, reason);
      dropLegacy(data); changed = true;
    } else if (!facts || migrating || facts.state === 'ended' || (facts.legacy && (facts.confirmedAtMs !== older.confirmedAtMs ||
      facts.legacyStep !== older.legacyStep || facts.task !== older.task || facts.state !== older.state || facts.vehicles.some(v =>
        older.vehicles.find(p => p.id === v.id)?.status !== v.status)))) {
      if (facts?.legacy) {
        for (const v of older.vehicles) {
          const old = facts.vehicles.find(item => item.id === v.id && item.parkingId === v.parkingId);
          if (old && v.parkingId) { v.note = old.note; v.noteAtMs = old.noteAtMs; }
        }
      }
      facts = older;
    }
  }
  if (facts?.state === 'ended') {
    const summary = endedSummary(facts);
    if (JSON.stringify(summary) !== JSON.stringify(facts)) {
      summary.revision = revision();
      changed = true;
    }
    facts = summary;
  }
  // An ordinary pre-trip comparison is independent. A remaining-route comparison
  // may contain actual parking corrections and belongs exclusively to the live trip.
  if (recent?.recoveryRevision && (!facts || facts.state === 'ended' || facts.tripId !== recent.tripId)) {
    data.delete(RECENT);
  }
  for (const key of Array.from(data.keys())) {
    if (key.startsWith('draft.') && key.endsWith('.v1')) {
      const draft = readValue<TripDraft>(data, key);
      if (!draft || !Array.isArray(draft.vehicles) || (firstRead && (draft.confirmed || draft.draftId !== currentDraft?.draftId))) {
        data.delete(key); continue;
      }
      if (!valid.has(draft.originPlaceId ?? '')) draft.originPlaceId = undefined;
      if (!valid.has(draft.errandPlaceId ?? '')) draft.errandPlaceId = undefined;
      if (!valid.has(draft.personGoalPlaceId ?? '')) draft.personGoalPlaceId = undefined;
      draft.vehicles = draft.vehicles.map((v: Vehicle): Vehicle => {
        return { vehicleId: v.vehicleId, kind: v.kind, usableThisTrip: v.usableThisTrip,
          currentPlaceId: valid.has(v.currentPlaceId) ? v.currentPlaceId : '',
          goalPlaceId: valid.has(v.goalPlaceId) ? v.goalPlaceId : '' };
      });
      draft.vehicles.forEach(remember);
      referenced.add(draft.originPlaceId ?? ''); referenced.add(draft.errandPlaceId ?? ''); referenced.add(draft.personGoalPlaceId ?? '');
      data.set(key, JSON.stringify(draft));
    }
    if (key.startsWith('trip.') && key.endsWith('.v1')) {
      const live = !!legacy && data.has('activeTrip.v1') && legacyKeys(legacy.tripId).includes(key);
      if (firstRead && !live) { data.delete(key); continue; }
      if (key.endsWith('.context.v1')) {
        const t = readValue<TripContext>(data, key);
        if (!t || !Array.isArray(t.places) || !t.places.every(p => p && valid.has(p.placeId))) data.delete(key);
        else t.places.forEach(add);
      } else if (key.endsWith('.plans.v1')) {
        const p = readValue<PlanSet>(data, key);
        if (!p || !allowed(p)) data.delete(key);
      } else if (!live && (forget || changed)) data.delete(key);
    }
    if (key.endsWith('.started.v2') && key !== 'trip.' + recent?.tripId + '.started.v2' &&
      key !== 'trip.' + active?.tripId + '.started.v2' && firstRead) data.delete(key);
  }
  if (firstRead || forget) data.delete('events.v1');
  if (facts) {
    const before = JSON.stringify(facts);
    for (const vehicle of facts.vehicles) {
      const prior = vehicle as StoredVehicle;
      prior.writtenPlaceId = undefined;
    }
    scrubFacts(facts, now, forget);
    if (JSON.stringify(facts) !== before) { facts.revision = revision(); changed = true; }
    const retain = (p?: Place): void => { if (p && allowed(p)) add(p); };
    retain(facts.origin); retain(facts.errand); retain(facts.personGoal);
    for (const v of facts.vehicles) { retain(v.point); retain(v.reference); retain(v.goal); }
    data.set(FACTS, JSON.stringify(facts));
  }
  if (recent && data.has(RECENT)) {
    for (const p of recent.journey.input.points) referenced.add(p.id);
  }
  if (data.has('places.v1')) {
    // Discard superseded parking-only copies in the same write, including a vehicle
    // excluded on adoption of a new remaining route. Never remove shared saved places
    // or unrelated points that a picker is still preparing to use.
    const released = new Set<string>();
    if (previous && previous.get(FACTS) !== data.get(FACTS)) {
      for (const v of factsOf(previous).vehicles) {
        if (v.point) released.add(v.point.placeId);
        if (v.reference) released.add(v.reference.placeId);
      }
    }
    if (previous && previous.get(RECENT) !== data.get(RECENT)) {
      const prior = readValue<SavedJourneyV2>(previous, RECENT);
      if (prior?.recoveryRevision) for (const p of prior.journey.input.points) released.add(p.id);
    }
    const keep = places.filter(p => referenced.has(p.placeId) ||
      (!firstRead && !oldHistory && !released.has(p.placeId)));
    data.set('places.v1', JSON.stringify(keep));
  }
  if (data.size > 0) {
    data.set(MIGRATED, 3);
    if (reset || !previousClock || now - previousClock >= 1000) data.set(CLOCK, now);
  }
  return { changed, end, resetClock: reset };
}
