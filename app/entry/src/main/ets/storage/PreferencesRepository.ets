/**
 * Preferences 实现：本机键值存储，唯一持久化入口。
 *
 * 新旧行程、恢复事实和删除标志共用串行读写。读取前先清理，无法确认安全时向调用方报告失败。
 */

import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import type { ActiveJourneyV2, SavedJourneyV2 } from '../application/JourneyServiceV2';
import type { RecoverySnapshot } from '../application/RecoveryTypes';
import { ACTIVE, FACTS, RECENT, emptyFacts, executionFacts } from './RecoveryFacts';
import { Entries, REMOVE_ALL, REMOVE_MAP, dropLegacy, factsOf, invalidatePoint, readValue, sweep } from './RetainedData';
import { EXPIRED, acknowledgeClockReset, dataEpoch, deadline, invalidateData, savedPlaceDeadline, stamp, watchStored } from './RetentionClock';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PlanningSession, Place, PlanSet, TripContext } from '../domain/Models';
import { ActiveTrip, Profile, Progress, TripDraft, TripEvent } from '../application/Contracts';
import { AppConfig } from '../config/AppConfig';
import { Repository } from './Repository';

const STORE_NAME: string = 'tripdata';
const KEY_PROFILE: string = 'profile.v1';
const KEY_PLACES: string = 'places.v1';
const KEY_SESSION: string = 'session.v1';
const KEY_DRAFT: string = 'draft.current.v1';
const KEY_ACTIVE: string = 'activeTrip.v1';
const KEY_EVENTS: string = 'events.v1';

const DOMAIN: number = 0x0001;
const TAG: string = 'TripRepository';

interface ActivePointer {
  tripId: string;
}

// All repository instances for one Preferences file share its write and erase ordering.
// A request which outlives an erase must never recreate a deleted trip or draft.
class StoreWrites {
  generation: number = 0;
  tail: Promise<void> = Promise.resolve();
  initialized: boolean = false;
  withdrawing: boolean = false;
  erasing: boolean = false;
  deadline: number = Infinity;
  enqueue(write: () => Promise<void>): Promise<void> {
    const task = this.tail.then(write);
    this.tail = task.then((): void => {}, (): void => {});
    return task;
  }
}

const storeWrites = new Map<string, StoreWrites>();
function writesFor(name: string): StoreWrites {
  let state = storeWrites.get(name);
  if (!state) { state = new StoreWrites(); storeWrites.set(name, state); }
  return state;
}

export class PreferencesRepository implements Repository {
  private context: common.UIAbilityContext;
  private storeName: string;
  private writes: StoreWrites;
  private generation: number;

  constructor(context: common.UIAbilityContext, storeName: string = STORE_NAME) {
    this.context = context;
    this.storeName = storeName;
    this.writes = writesFor(storeName);
    this.generation = this.writes.generation;
  }

  static eraseTripData(context: common.UIAbilityContext, storeName: string = STORE_NAME): Promise<void> {
    const writes = writesFor(storeName);
    writes.generation++;
    writes.erasing = true;
    const task = writes.enqueue(async (): Promise<void> => {
      const store = await preferences.getPreferences(context, { name: storeName });
      await store.put(REMOVE_ALL, true);
      await store.flush();
      await PreferencesRepository.eraseFile(context, storeName);
      writes.initialized = false;
      writes.withdrawing = false;
      writes.erasing = false;
      watchStored(Infinity);
    });
    invalidateData();
    return task;
  }

  private static async eraseFile(context: common.UIAbilityContext, name: string): Promise<void> {
    await preferences.deletePreferences(context, name);
    const fresh = await preferences.getPreferences(context, { name });
    if (Object.keys(await fresh.getAll()).length) throw new Error('未能核实本机清除结果，请重试。');
  }

  private assertCurrent(): void {
    if (this.generation !== this.writes.generation) throw new Error('本机资料已更新，请返回首页重试。');
  }

  private async entries(store: preferences.Preferences): Promise<Entries> {
    const all = await store.getAll() as Record<string, preferences.ValueType>;
    const result: Entries = new Map<string, preferences.ValueType>();
    for (const key of Object.keys(all)) result.set(key, all[key]);
    return result;
  }

  private async commit(store: preferences.Preferences, before: Entries, after: Entries, cleanup: boolean): Promise<void> {
    const keys = new Set<string>(Array.from(before.keys()).concat(Array.from(after.keys())));
    const changed = Array.from(keys).filter(k => before.get(k) !== after.get(k));
    if (!changed.length) return;
    try {
      for (const key of changed) {
        const value = after.get(key);
        if (value === undefined) await store.delete(key);
        else await store.put(key, value);
      }
      await store.flush();
      if (cleanup) {
        await preferences.removePreferencesFromCache(this.context, this.storeName);
        const fresh = await preferences.getPreferences(this.context, { name: this.storeName });
        const verified = await this.entries(fresh);
        if (verified.size !== after.size || Array.from(after.keys()).some(k => verified.get(k) !== after.get(k))) {
          throw new Error('未能核实资料清理结果，请重试。');
        }
      }
    } catch (error) {
      // Failed ordinary writes must not leak a partial decision through a later flush.
      // A failed purge must never restore an already forbidden value.
      if (!cleanup) {
        for (const key of changed) {
          const value = before.get(key);
          if (value === undefined) await store.delete(key);
          else await store.put(key, value);
        }
        await store.flush();
      } else {
        this.writes.initialized = false;
        await preferences.removePreferencesFromCache(this.context, this.storeName);
      }
      throw error as Error;
    }
  }

  private async checked(change?: (data: Entries) => void, withdraw: boolean = false): Promise<Entries> {
    let result: Entries = new Map<string, preferences.ValueType>();
    const epoch = dataEpoch();
    await this.writes.enqueue(async (): Promise<void> => {
      this.assertCurrent();
      let store = await preferences.getPreferences(this.context, { name: this.storeName });
      const before = await this.entries(store);
      if (this.writes.erasing || before.has(REMOVE_ALL)) {
        await PreferencesRepository.eraseFile(this.context, this.storeName);
        this.writes.initialized = false;
        this.writes.erasing = false;
        throw new Error('已继续处理上次清除，请重新打开。');
      }
      const discard = withdraw || this.writes.withdrawing || before.has(REMOVE_MAP);
      if (discard && before.size) {
        await store.put(REMOVE_MAP, true);
        await store.flush();
        before.set(REMOVE_MAP, true);
      }
      const clean: Entries = new Map<string, preferences.ValueType>(before);
      const expired = sweep(clean, Date.now(), !this.writes.initialized, discard);
      clean.delete(REMOVE_MAP);
      const purge = expired.changed || !this.writes.initialized;
      if (expired.changed && !discard) invalidateData();
      await this.commit(store, before, clean, purge);
      if (expired.resetClock) acknowledgeClockReset();
      if (discard) this.writes.withdrawing = false;
      this.writes.initialized = true;
      this.writes.deadline = expired.end;
      watchStored(expired.end);
      this.assertCurrent();
      if (!change) { result = clean; return; }
      if (epoch !== dataEpoch()) throw new Error(EXPIRED);
      if (purge) store = await preferences.getPreferences(this.context, { name: this.storeName });
      this.assertCurrent();
      const next: Entries = new Map<string, preferences.ValueType>(clean);
      change(next);
      const checked = sweep(next, Date.now(), false, false, clean);
      if (checked.resetClock) throw new Error(EXPIRED);
      await this.commit(store, clean, next, false);
      if (Date.now() >= checked.end) {
        invalidateData();
        throw new Error(EXPIRED);
      }
      this.writes.deadline = checked.end;
      watchStored(checked.end);
      result = next;
      this.assertCurrent();
    });
    this.assertCurrent();
    if (Date.now() >= this.writes.deadline) {
      if (!change) return this.checked();
      throw new Error(EXPIRED);
    }
    return result;
  }

  async guard(): Promise<void> { await this.checked(); }
  async withdrawMapData(): Promise<void> {
    this.writes.withdrawing = true;
    this.generation = ++this.writes.generation;
    const pending = this.checked(undefined, true);
    invalidateData();
    await pending;
  }
  async nextDeadline(): Promise<number> { await this.guard(); return this.writes.deadline; }
  async recoveryFacts(): Promise<RecoverySnapshot> { return factsOf(await this.checked()); }
  async editRecords(change: (data: Entries) => void): Promise<void> { await this.checked(change); }

  private async readText(key: string): Promise<string | null> {
    const text = (await this.checked()).get(key);
    return typeof text === 'string' && text.length ? text : null;
  }

  private async writeText(key: string, value: string): Promise<void> {
    await this.editRecords(data => {
      data.set(key, value);
    });
  }

  private async removeText(key: string): Promise<void> {
    await this.editRecords(data => { data.delete(key); });
  }

  async loadJourneyV2(): Promise<string | null> { return this.readText(RECENT); }
  async saveJourneyV2(value: string): Promise<void> {
    await this.editRecords(data => {
      const saved = JSON.parse(value) as SavedJourneyV2;
      if (!deadline(saved, Date.now())) throw new Error(EXPIRED);
      if (saved.recoveryRevision && factsOf(data).revision !== saved.recoveryRevision) throw new Error('记录已变，请重新核对。');
      data.set(RECENT, value);
      // A remaining-route comparison reuses the live trip ID. Keep V1's
      // context and progress until recordJourneyUse commits its replacement.
      if (saved.recoveryRevision) return;
      data.delete('trip.' + saved.tripId + '.context.v1');
      const draft = readValue<TripDraft>(data, KEY_DRAFT);
      if (draft?.confirmed) {
        data.delete(KEY_DRAFT);
        data.delete('draft.' + draft.draftId + '.v1');
      }
    });
  }
  async loadExecutionV2(): Promise<string | null> { return this.readText(ACTIVE); }
  async currentExecution(): Promise<ActiveJourneyV2 | null> {
    const data = await this.checked();
    const active = readValue<ActiveJourneyV2>(data, ACTIVE);
    if (active) active.recoveryRevision = factsOf(data).revision;
    return active;
  }
  async saveExecutionV2(value: string, revision?: string): Promise<void> {
    await this.editRecords(data => this.publishExecution(data, value, revision));
  }
  async clearExecutionV2(): Promise<void> {
    await this.editRecords(data => {
      const facts = factsOf(data);
      if (facts.state !== 'empty' && facts.state !== 'ended') throw new Error('请先处理未完行程');
      data.delete(ACTIVE);
      data.delete(FACTS);
    });
  }

  async journeyWasStarted(tripId: string): Promise<boolean> {
    return (await this.checked()).get('trip.' + tripId + '.started.v2') === true;
  }

  private publishExecution(data: Entries, text: string, expected?: string): void {
    const active = JSON.parse(text) as ActiveJourneyV2;
    const old = factsOf(data);
    if (expected !== undefined && old.revision !== expected) throw new Error('记录已变，请重新核对。');
    if (!deadline(active, Date.now())) throw new Error(EXPIRED);
    const prior = old.state === 'ended' && active.status === 'running' ? emptyFacts() : old;
    const facts = executionFacts(active, prior, readValue<Profile>(data, KEY_PROFILE), false);
    const known = readValue<Place[]>(data, KEY_PLACES) ?? [];
    const original = (p?: Place): Place | undefined => {
      if (!p) return undefined;
      return known.find(item => item.placeId === p.placeId && item.coord?.lat === p.coord?.lat &&
        item.coord?.lng === p.coord?.lng && item.label === p.label) ?? p;
    };
    facts.personGoal = original(facts.personGoal);
    facts.errand = original(facts.errand);
    facts.origin = original(facts.origin);
    for (const v of facts.vehicles) {
      v.goal = original(v.goal);
      v.reference = original(v.reference);
    }
    data.set(FACTS, JSON.stringify(facts));
    if (active.status === 'running') data.set(ACTIVE, JSON.stringify(active));
    else data.delete(ACTIVE);
  }

  async recordJourneyUse(tripId: string, execution?: string, replacedTripId?: string, expected?: string): Promise<void> {
    await this.editRecords(data => {
      data.set('trip.' + tripId + '.started.v2', true);
      if (replacedTripId && replacedTripId !== tripId) data.set('trip.' + replacedTripId + '.started.v2', true);
      if (execution !== undefined) {
        if (expected !== undefined && factsOf(data).legacy) dropLegacy(data);
        this.publishExecution(data, execution, expected);
      }
    });
  }

  // ---------- 档案 ----------

  async loadProfile(): Promise<Profile | null> {
    const text = await this.readText(KEY_PROFILE);
    if (text === null) {
      return null;
    }
    try {
      return JSON.parse(text) as Profile;
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'profile parse failed');
      return null;
    }
  }

  async saveProfile(p: Profile, expected?: string): Promise<void> {
    await this.editRecords(data => {
      // Check in the same serial transaction as the write. Two edits can share updatedAtSec.
      if (expected !== undefined && JSON.stringify(readValue<Profile>(data, KEY_PROFILE) ?? null) !== expected) {
        throw new Error('车辆或常用地点已变化，请核对后再选。');
      }
      data.set(KEY_PROFILE, JSON.stringify(p));
    });
  }

  async saveShortcut(role: 'home' | 'work', placeId: string, previousId?: string): Promise<Profile> {
    const now = Math.floor(Date.now() / 1000);
    let result: Profile = { profileId: 'profile-' + now.toString(), vehicles: [], knownParkingPlaceIds: [], updatedAtSec: now };
    await this.editRecords(data => {
      const places = readValue<Place[]>(data, KEY_PLACES) ?? [];
      if (placeId && !places.some(p => p.placeId === placeId && !!p.coord && savedPlaceDeadline(p, Date.now()) > 0)) {
        throw new Error('地点已失效，请重新选择。');
      }
      result = readValue<Profile>(data, KEY_PROFILE) ?? result;
      const currentId = role === 'home' ? result.homePlaceId : result.workPlaceId;
      if (previousId !== undefined && previousId !== (currentId ?? '') && currentId !== placeId) {
        throw new Error('常用地点已变化，请核对后重选。');
      }
      if (role === 'home') result.homePlaceId = placeId || undefined;
      else result.workPlaceId = placeId || undefined;
      result.updatedAtSec = now;
      data.set(KEY_PROFILE, JSON.stringify(result));
    });
    return result;
  }

  // Enrich an unchanged fix in place. A generic POI replacement would
  // invalidate in-progress trips that reference the same position.
  async nameShortcut(role: 'home' | 'work', prior: Place, label: string, check: () => void): Promise<Place> {
    let result = prior;
    await this.editRecords(data => {
      check();
      const profile = readValue<Profile>(data, KEY_PROFILE);
      const id = role === 'home' ? profile?.homePlaceId : profile?.workPlaceId;
      const places = readValue<Place[]>(data, KEY_PLACES) ?? [];
      const point = places.find(p => p.placeId === id);
      if (!point || !deadline(point, Date.now()) || JSON.stringify(point) !== JSON.stringify(prior)) throw new Error(EXPIRED);
      point.label = label;
      point.source = 'mixed';
      point.nearNameProvider = 'huaweimapkit';
      data.set(KEY_PLACES, JSON.stringify(places));
      result = point;
    });
    return result;
  }

  // ---------- 地点 ----------

  async observePlaces(places: Place[], check?: () => void): Promise<void> {
    await this.editRecords(data => {
      check?.();
      const old = readValue<Place[]>(data, KEY_PLACES) ?? [];
      const kept = old.filter(prior => {
        const fresh = places.find(p => prior.placeId === p.placeId ||
          (!!prior.providerRef?.providerId && prior.providerRef?.provider === p.providerRef?.provider &&
            prior.providerRef?.providerId === p.providerRef?.providerId));
        if (!fresh || (fresh.acquiredAtMs ?? 0) < (prior.acquiredAtMs ?? 0)) return true;
        if (fresh.label === prior.label && fresh.address === prior.address &&
          fresh.coord?.lat === prior.coord?.lat && fresh.coord?.lng === prior.coord?.lng &&
          (fresh.expiresAtMs ?? Infinity) >= (prior.expiresAtMs ?? Infinity)) return true;
        invalidatePoint(data, prior.placeId);
        return false;
      });
      if (kept.length !== old.length) {
        data.set(KEY_PLACES, JSON.stringify(kept));
        invalidateData();
      }
    });
  }

  private mergePlaces(data: Entries, places: Place[]): void {
    const existing = readValue<Place[]>(data, KEY_PLACES) ?? [];
    const byId = new Map<string, Place>();
    for (const p of existing) byId.set(p.placeId, p);
    for (const p of places) {
      if (!savedPlaceDeadline(p, Date.now())) throw new Error(EXPIRED);
      stamp(p, p.acquiredAtMs!);
      const old = byId.get(p.placeId);
      if (old && (old.label !== p.label || old.address !== p.address ||
        old.coord?.lat !== p.coord?.lat || old.coord?.lng !== p.coord?.lng ||
        (p.expiresAtMs ?? Infinity) < (old.expiresAtMs ?? Infinity))) {
        invalidatePoint(data, p.placeId);
        invalidateData();
      }
      byId.set(p.placeId, p);
    }
    data.set(KEY_PLACES, JSON.stringify(Array.from(byId.values())));
  }

  async savePlaces(places: Place[], check?: () => void): Promise<void> {
    await this.editRecords(data => { check?.(); this.mergePlaces(data, places); });
  }

  private async loadAllPlaces(): Promise<Place[]> {
    const text = await this.readText(KEY_PLACES);
    if (text === null) {
      return [];
    }
    try {
      return JSON.parse(text) as Place[];
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'places parse failed');
      return [];
    }
  }

  async loadPlace(placeId: string): Promise<Place | null> {
    const all = await this.loadAllPlaces();
    for (const place of all) {
      if (place.placeId === placeId) {
        return place;
      }
    }
    return null;
  }

  async loadPlaces(placeIds: string[]): Promise<Place[]> {
    const all = await this.loadAllPlaces();
    const wanted: Map<string, boolean> = new Map();
    for (const id of placeIds) {
      wanted.set(id, true);
    }
    const out: Place[] = [];
    for (const place of all) {
      if (wanted.has(place.placeId)) {
        out.push(place);
      }
    }
    return out;
  }

  // ---------- 规划会话 ----------

  async loadSession(): Promise<PlanningSession | null> {
    const text = await this.readText(KEY_SESSION);
    if (text === null) {
      return null;
    }
    try {
      return JSON.parse(text) as PlanningSession;
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'session parse failed');
      return null;
    }
  }

  async saveSession(s: PlanningSession): Promise<void> {
    await this.writeText(KEY_SESSION, JSON.stringify(s));
  }

  // ---------- 草稿 ----------

  async loadDraft(draftId?: string): Promise<TripDraft | null> {
    const key = draftId === undefined ? KEY_DRAFT : 'draft.' + draftId + '.v1';
    const text = await this.readText(key);
    if (text === null) {
      return null;
    }
    try {
      return JSON.parse(text) as TripDraft;
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'draft parse failed');
      return null;
    }
  }

  async saveDraft(d: TripDraft): Promise<void> {
    const text = JSON.stringify(d);
    await this.editRecords(data => {
      const previous = readValue<TripDraft>(data, KEY_DRAFT);
      if (previous && previous.draftId !== d.draftId) data.delete('draft.' + previous.draftId + '.v1');
      data.set(KEY_DRAFT, text);
      data.set('draft.' + d.draftId + '.v1', text);
    });
  }

  // ---------- 冻结快照 ----------


  async saveTripContext(t: TripContext): Promise<void> {
    await this.writeText('trip.' + t.tripId + '.context.v1', JSON.stringify(t));
  }

  async loadTripContext(tripId: string): Promise<TripContext | null> {
    const text = await this.readText('trip.' + tripId + '.context.v1');
    if (text === null) {
      return null;
    }
    try {
      return JSON.parse(text) as TripContext;
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'trip context parse failed');
      return null;
    }
  }

  // ---------- 方案与进度 ----------

  async savePlanSet(tripId: string, s: PlanSet): Promise<void> {
    const plans = s.candidatePlans.slice();
    for (let i = 0; i < plans.length; i++) {
      const plan = plans[i];
      plans[i] = {
        planId: plan.planId,
        kind: plan.kind,
        template: plan.template,
        actions: plan.actions,
        legs: [],
        personFinalPlaceId: plan.personFinalPlaceId,
        vehicleFinalPlaceIds: plan.vehicleFinalPlaceIds,
        metrics: plan.metrics,
        feasible: plan.feasible,
        reason: plan.reason,
        signature: plan.signature,
        computedAtSec: plan.computedAtSec
      };
      if (plan.hubId !== undefined) {
        plans[i].hubId = plan.hubId;
      }
      if (plan.estimate !== undefined) {
        plans[i].estimate = plan.estimate;
      }
      if (plan.legEstimates !== undefined) {
        plans[i].legEstimates = plan.legEstimates;
      }
    }
    const toSave: PlanSet = {
      basePlanId: s.basePlanId,
      places: s.places,
      sessionId: s.sessionId,
      providerId: s.providerId,
      candidatePlans: plans,
      visiblePlanIds: s.visiblePlanIds,
      suggestions: s.suggestions,
      inputSignature: s.inputSignature,
      truncated: s.truncated,
      computedAtSec: s.computedAtSec
    };
    if (s.selectedPlanId !== undefined) {
      toSave.selectedPlanId = s.selectedPlanId;
    }
    if (s.parkingConfirmation !== undefined) {
      toSave.parkingConfirmation = s.parkingConfirmation;
    }
    if (s.estimatePolicyVersion !== undefined) {
      toSave.estimatePolicyVersion = s.estimatePolicyVersion;
    }
    if (s.acquiredAtMs !== undefined) stamp(toSave, s.acquiredAtMs, s.expiresAtMs);
    await this.writeText('trip.' + tripId + '.plans.v1', JSON.stringify(toSave));
  }

  async loadPlanSet(tripId: string): Promise<PlanSet | null> {
    const text = await this.readText('trip.' + tripId + '.plans.v1');
    if (text === null) {
      return null;
    }
    try {
      return JSON.parse(text) as PlanSet;
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'plans parse failed');
      return null;
    }
  }

  async saveProgress(p: Progress, atSec: number): Promise<void> {
    const copy: Progress = {
      tripId: p.tripId,
      stepIndex: p.stepIndex,
      steps: p.steps,
      personAtPlaceId: p.personAtPlaceId,
      vehiclesAt: p.vehiclesAt,
      state: p.state,
      startedAtSec: p.startedAtSec,
      updatedAtSec: atSec,
      lastEvent: p.lastEvent
    };
    if (p.planId !== undefined) {
      copy.planId = p.planId;
    }
    await this.writeText('trip.' + p.tripId + '.progress.v1', JSON.stringify(copy));
  }

  async loadProgress(tripId: string): Promise<Progress | null> {
    const text = await this.readText('trip.' + tripId + '.progress.v1');
    if (text === null) {
      return null;
    }
    try {
      return JSON.parse(text) as Progress;
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'progress parse failed');
      return null;
    }
  }

  // ---------- 当前行程 ----------

  async saveActiveTrip(tripId: string): Promise<void> {
    const pointer: ActivePointer = { tripId: tripId };
    await this.writeText(KEY_ACTIVE, JSON.stringify(pointer));
  }

  async clearActiveTrip(): Promise<void> {
    await this.removeText(KEY_ACTIVE);
  }

  async loadActiveTrip(): Promise<ActiveTrip | null> {
    const text = await this.readText(KEY_ACTIVE);
    if (text === null) {
      return null;
    }
    let tripId = '';
    try {
      const pointer = JSON.parse(text) as ActivePointer;
      tripId = pointer.tripId;
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'active pointer parse failed');
      return null;
    }
    const trip = await this.loadTripContext(tripId);
    const plans = await this.loadPlanSet(tripId);
    const progress = await this.loadProgress(tripId);
    if (trip === null || plans === null || progress === null) {
      return null;
    }
    return { trip: trip, plans: plans, progress: progress };
  }

  // ---------- 事件 ----------

  async appendEvent(e: TripEvent): Promise<void> {
    const existing = await this.loadEvents();
    existing.push(e);
    const keep = existing.length > AppConfig.EVENT_LOG_LIMIT
      ? existing.slice(existing.length - AppConfig.EVENT_LOG_LIMIT)
      : existing;
    await this.writeText(KEY_EVENTS, JSON.stringify(keep));
  }

  async loadEvents(): Promise<TripEvent[]> {
    const text = await this.readText(KEY_EVENTS);
    if (text === null) {
      return [];
    }
    try {
      return JSON.parse(text) as TripEvent[];
    } catch (error) {
      return [];
    }
  }
}
