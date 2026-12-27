import { routeLabelKey } from '../components/JourneyText';
import { PilotPlanning } from './PilotPlanning';
import { savedPlaceLabel } from '../components/Format';
import { UNNAMED_SITE } from '../components/PlaceNames';
import {
  DataGap, JourneyInput, Point, Vehicle as CoreVehicle, ParkingPoint, ParkingPermission,
  PlannedJourney, JourneyExecution, JourneyInstruction, JourneyPlan, PlanningOptions, DrivingReferenceLookup,
  directDriveReference, presentJourneys,
  planJourney, refreshJourneyChoices, confirmPlanParking, beginJourney, completeCurrentInstruction, currentInstruction
} from '@trip/planner-core';
import { createHuaweiJourneyPort } from '@trip/planner-core/harmony/HuaweiSdkGateway';
import { petalMaps } from '@kit.MapKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { appContext } from '../config/AppContext';
import { checkOnlineSession, requireOnline, privacyEpoch } from './PrivacyGate';
import { PreferencesRepository } from '../storage/PreferencesRepository';
import { dataEpoch, deadline, EXPIRED, invalidateData, listenForExpiry, savedPlaceDeadline, stamp, watchTemporary } from '../storage/RetentionClock';
import { routePlace } from '../storage/RecoveryFacts';
import { RecoveryVehicle, RemainingInput } from './RecoveryTypes';
import { recovery } from './RecoveryService';
import { DataLifetime, Place, TripContext, Vehicle } from '../domain/Models';
import { Profile, VehicleDefault } from './Contracts';
import { destinationRanges, stageRoute } from '../components/DestinationStages';
import { findRouteOffer, ActiveRouteOffer } from './RouteOffer';
import { started, progressed, storageFailure, navigation } from './PilotExecution';
import { BikeGateChoice, BikeGateRecord, BikeGateStop, bikePickupGate, plannedBikeGateStops, recordBikeGate } from './BikeParkingGate';
export { ActiveRouteOffer } from './RouteOffer';

type PlanningProgress = (stage: string, elapsedSec?: number) => void;

export const RECONFIRM_JOURNEY = '请重新确认本次出行的人和车辆位置。';
interface JourneyProfileBasis { vehicles: VehicleDefault[]; home?: string; work?: string }
export interface SavedJourneyV2 extends DataLifetime {
  deferredVehicleIds?: string[];
  recoveryRevision?: string;
  settledVehicles?: RecoveryVehicle[];
  tripId: string; journey: PlannedJourney; calculationId?: string; comparedAtMs?: number; profileBasis?: JourneyProfileBasis
}
export interface JourneyPlanningState {
  runId: number;
  tripId: string;
  phase: 'planning' | 'early' | 'complete' | 'failed';
  saved: SavedJourneyV2 | null;
  error: string;
}
interface CalculationInput extends DataLifetime {
  deferredVehicleIds?: string[];
  tripId: string; input: JourneyInput; previous?: SavedJourneyV2;
  recoveryRevision?: string; settledVehicles?: RecoveryVehicle[];
}
type PlanningListener = (state: JourneyPlanningState) => void;
interface OptionalDrive { lookup?: DrivingReferenceLookup }
export interface ActiveJourneyV2 extends DataLifetime {
  remainingOnly?: boolean;
  settledVehicles?: RecoveryVehicle[];
  recoveryRevision?: string;
  goals?: RecoveryVehicle[];
  personGoal?: Place;
  errand?: Place;
  tripId: string;
  errandName: string;
  execution: JourneyExecution;
  status: 'running' | 'completed' | 'abandoned';
  roadsidePointIds?: string[];
  bikeGateStops?: BikeGateStop[];
  bikeGateRecords?: BikeGateRecord[];
  previewCalculationId?: string;
  executionId?: string;
}

function sameMapPoint(a: Point, b: Point): boolean {
  return a.id === b.id && a.system === b.system && a.lat === b.lat && a.lng === b.lng && a.name === b.name;
}

export function roadsideStops(journey: PlannedJourney, plan: JourneyPlan): string[] {
  const ids: string[] = [];
  for (const stop of journey.candidates.parking) {
    if (!stop.permissions.some((p: ParkingPermission) => p.kind === 'ebike' && p.evidence === 'ebike-roadside')) continue;
    for (const action of plan.actions) {
      if (action.kind !== 'park' || action.at.id !== stop.point.id) continue;
      const vehicle = journey.input.vehicles.find((v: CoreVehicle) => v.id === action.vehicleId);
      if (vehicle !== undefined && vehicle.kind === 'ebike') {
        ids.push(stop.point.id);
        break;
      }
    }
  }
  return ids;
}

function compactJourney(journey: PlannedJourney): void {
  const ids = new Set<string>(journey.input.points.map(p => p.id));
  const stations = new Set<string>();
  for (const plan of journey.result.plans) {
    for (const action of plan.actions) {
      if (action.kind === 'travel') {
        ids.add(action.quote.from.id); ids.add(action.quote.to.id);
        for (const section of action.quote.sections) {
          if (section.transit) {
            ids.add(section.transit.boarding.id);
            ids.add(section.transit.alighting.id);
          }
        }
      } else ids.add(action.at.id);
    }
  }
  const c = journey.candidates;
  c.parking = c.parking.filter(p => ids.has(p.point.id));
  for (const p of c.parking) p.stationIds.forEach(id => { stations.add(id); });
  c.stations = c.stations.filter(s => stations.has(s.id) || ids.has(s.point.id));
  for (const s of c.stations) {
    ids.add(s.point.id);
    s.entrances = s.entrances.filter(p => ids.has(p.id));
  }
  c.points = c.points.filter(p => ids.has(p.id));
  c.gaps = [];
  journey.result.seedCoverage = [];
  journey.audit.rejected = [];
  // Summarize before deduplicating. An empty probe can precede an actual
  // failure of the same kind. Never persist its endpoints or provider text.
  const gaps = new Map<string, DataGap>();
  for (const gap of journey.result.gaps) {
    const failed = gap.detail.includes('查询失败');
    if (failed || !gaps.has(gap.kind)) {
      gaps.set(gap.kind, { kind: gap.kind, detail: failed ? '查询失败' : '资料不全' });
    }
  }
  journey.result.gaps = Array.from(gaps.values());
}

class JourneyServiceV2 {
  private retired: boolean = false;
  private repository: PreferencesRepository | null = null;
  private readonly instanceId: string = Date.now().toString(36) + '-' + Math.random().toString(36).slice(2);
  private runId: number = 0;
  private referenceGeneration: number = 0;
  private runMetrics?: PilotPlanning;
  private state: JourneyPlanningState | null = null;
  private firstReady: SavedJourneyV2 | null = null;
  private comparisonReady: SavedJourneyV2 | null = null;
  private listeners: Set<PlanningListener> = new Set<PlanningListener>();
  private progress: Set<PlanningProgress> = new Set<PlanningProgress>();
  private pendingKey: string = '';
  private pending: Promise<SavedJourneyV2> | null = null;
  private recentWrite: Promise<void> = Promise.resolve();
  private starting: boolean = false;
  private executionWrite: Promise<void> = Promise.resolve();
  private executionSequence: number = 0;
  private epoch: number = dataEpoch();
  private stopWatching = listenForExpiry(() => {
    if (this.epoch === dataEpoch()) return;
    this.epoch = dataEpoch();
    this.runMetrics?.fail('input',true);
    this.runId++;
    this.firstReady = null;
    this.comparisonReady = null;
    this.pending = null;
    this.state = null;
    this.progress.clear();
  });
  planningState(): JourneyPlanningState | null {
    if (this.state?.saved && !deadline(this.state.saved, Date.now())) return null;
    return this.state;
  }
  retire(): void {
    this.stopWatching();
    this.retired = true;
    this.runMetrics?.fail('input',true);
    this.runId++;
    const prior = this.state;
    if (prior && (prior.phase === 'planning' || prior.phase === 'early')) {
      this.publish({ runId: prior.runId, tripId: prior.tripId, phase: 'failed', saved: null, error: '本次规划已取消' });
    }
    this.state = null;
    this.firstReady = null;
    this.comparisonReady = null;
    this.pending = null;
    this.progress.clear();
    this.listeners.clear();
  }
  subscribePlanning(listener: PlanningListener): () => void {
    this.listeners.add(listener);
    return (): void => { this.listeners.delete(listener); };
  }
  // Capture the exact request, including its async preparation. Leaving the
  // page for a preview must not cancel the remaining comparison.
  cancelWaitFor(progress: PlanningProgress): () => void {
    const id = this.runId;
    return (): void => {
      if (id !== this.runId || this.starting || !this.pending || !this.progress.delete(progress) ||
        this.progress.size > 0) return;
      const prior = this.state;
      if (prior?.phase === 'complete' || prior?.phase === 'failed') return;
      this.runMetrics?.fail('input',true);
      this.runId++;
      this.firstReady = null;
      this.comparisonReady = null;
      this.pending = null;
      if (prior) this.publish({ runId: id, tripId: prior.tripId, phase: 'failed', saved: null, error: '本次规划已取消' });
    };
  }
  private publish(state: JourneyPlanningState): void {
    this.state = state;
    Array.from(this.listeners).forEach((listener: PlanningListener) => {
      // A page can disappear while Map Kit is returning a result.
      try { listener(state); } catch (_) {}
    });
  }
  private repo(): PreferencesRepository {
    if (this.retired) throw new Error('本机资料已更新，请返回首页重新操作。');
    if (this.repository === null) this.repository = new PreferencesRepository(appContext.get());
    return this.repository;
  }
  private point(place: Place): Point {
    if (place.coord === null || place.coord.system !== 'GCJ02') throw new Error('地点缺少GCJ-02坐标，请重新选点');
    // Carry the same verified display name into directions. A name fallback
    // must never move the point, replace its identity or refresh its lifetime.
    const label = savedPlaceLabel(place);
    return { id: place.placeId, name: label === UNNAMED_SITE ? '已选地点（无中文地名）' : label,
      lat: place.coord.lat, lng: place.coord.lng, system: 'GCJ02' };
  }
  private input(trip: TripContext): JourneyInput {
    const points: Point[] = trip.places.map((p: Place): Point => this.point(p));
    const vehicles: CoreVehicle[] = trip.vehicles.filter((v: Vehicle) => v.usableThisTrip).map((v: Vehicle): CoreVehicle => {
      return { id: v.vehicleId, kind: v.kind, currentPointId: v.currentPlaceId, goalPointId: v.goalPlaceId };
    });
    const parking: ParkingPoint[] = [];
    // Legacy knownParking IDs do not encode vehicle support. Preserve them as candidates;
    // current/goal facts and explicit per-vehicle confirmations establish usable parking.
    for (const id of trip.knownParkingPlaceIds) {
      const p = points.find((point: Point) => point.id === id);
      if (p !== undefined) {
        const permissions: ParkingPermission[] = [];
        for (const v of vehicles) {
          if (!permissions.some((rule: ParkingPermission) => rule.kind === v.kind)) {
            permissions.push({ kind: v.kind, confirmed: false, evidence: 'candidate' });
          }
        }
        parking.push({ point: p, permissions: permissions, stationIds: [], source: 'known' });
      }
    }
    const input: JourneyInput = { origin: this.point(trip.origin), errand: this.point(trip.errand),
      personGoal: this.point(trip.personGoal), points: points, vehicles: vehicles, knownParking: parking,
      outboundDepartureSec: Math.floor(Date.now() / 1000) };
    if (trip.returnDepartureTimeSec !== undefined) input.returnDepartureSec = trip.returnDepartureTimeSec;
    if (trip.eventBuffer !== undefined) {
      input.pickupBufferSec = trip.eventBuffer.pickupSec;
      input.parkBufferSec = trip.eventBuffer.parkSec;
    }
    return input;
  }
  // Old Points lack provenance. Borrow a local spelling only where the
  // original label, coordinates, ID namespace and verified source agree.
  // Never update the plan, refresh a timestamp or resolve by name alone.
  async displayLabels(points: Point[]): Promise<Map<string, string>> {
    const labels = new Map<string, string>();
    if (!points.length) return labels;
    const epoch = dataEpoch();
    const keys = new Set<string>(points.map(p => routeLabelKey(p)));
    try {
      const places = await this.repo().loadPlaces(points.map(p => p.id));
      if (epoch !== dataEpoch()) return labels;
      for (const p of places) {
        if (!deadline(p, Date.now()) || !p.coord || p.coord.system !== 'GCJ02') continue;
        const ref = p.providerRef;
        const site = p.source === 'map' && p.origin === 'provider' && ref?.provider === 'huaweimapkit' &&
          !!ref.providerId && (p.placeId === 'p-hw-' + ref.providerId || p.placeId === 'p-huaweimapkit-' + ref.providerId);
        const fix = p.origin === 'user' && p.placeId.startsWith('p-loc-') && !ref &&
          (p.source === 'location' || (p.source === 'mixed' && p.nearNameProvider === 'huaweimapkit'));
        const manual = p.origin === 'user' && p.source === 'manual' && !ref;
        if (!site && !fix && !manual) continue;
        const old: Point = { id: p.placeId, name: p.label, lat: p.coord.lat, lng: p.coord.lng, system: 'GCJ02' };
        const key = routeLabelKey(old);
        if (keys.has(key)) labels.set(key, savedPlaceLabel(p));
      }
    } catch (_) { labels.clear(); }
    return labels;
  }
  async load(): Promise<SavedJourneyV2 | null> {
    await this.recentWrite;
    const text = await this.repo().loadJourneyV2();
    if (text === null) return null;
    const saved = JSON.parse(text) as SavedJourneyV2;
    saved.journey = refreshJourneyChoices(saved.journey);
    return saved;
  }
  async active(): Promise<ActiveJourneyV2 | null> {
    await this.executionWrite;
    return this.readActive();
  }
  private async readActive(): Promise<ActiveJourneyV2 | null> {
    return this.repo().currentExecution();
  }
  private profileBasis(profile: Profile, input: JourneyInput): JourneyProfileBasis {
    const vehicles: VehicleDefault[] = [];
    for (const v of profile.vehicles) {
      if (input.vehicles.some(selected => selected.id === v.vehicleId)) {
        vehicles.push({ vehicleId: v.vehicleId, kind: v.kind, goalPlaceId: v.goalPlaceId });
      }
    }
    const basis: JourneyProfileBasis = { vehicles };
    const ids = [input.origin.id, input.personGoal.id, input.errand.id];
    if (profile.homePlaceId && ids.includes(profile.homePlaceId)) basis.home = profile.homePlaceId;
    if (profile.workPlaceId && ids.includes(profile.workPlaceId)) basis.work = profile.workPlaceId;
    return basis;
  }
  async needsConfirmation(saved: SavedJourneyV2): Promise<boolean> {
    return this.requiresNewInput(saved, await this.active());
  }
  private async requiresNewInput(saved: SavedJourneyV2, active: ActiveJourneyV2 | null): Promise<boolean> {
    if (!deadline(saved, Date.now())) return true;
    if (saved.recoveryRevision) return (await recovery.read()).revision !== saved.recoveryRevision;
    if (active?.tripId === saved.tripId || await this.repo().journeyWasStarted(saved.tripId)) return true;
    const profile = await this.repo().loadProfile();
    if (!profile) return true;
    const baseline = saved.profileBasis;
    // Pre-default snapshots used { id, currentPointId, goalPointId }. They
    // cannot prove a vehicle start was deliberately chosen for this trip.
    if (!baseline || !Array.isArray(baseline.vehicles) || (baseline.home && profile.homePlaceId !== baseline.home) ||
      (baseline.work && profile.workPlaceId !== baseline.work)) return true;
    return saved.journey.input.vehicles.some(selected => {
      const atConfirmation = baseline.vehicles.find(v => v?.vehicleId === selected.id);
      const actual = profile.vehicles.find(v => v.vehicleId === selected.id);
      return !actual || !atConfirmation || atConfirmation.kind !== actual.kind ||
        atConfirmation.goalPlaceId !== actual.goalPlaceId;
    });
  }
  private async checkNewInput(saved: SavedJourneyV2): Promise<void> {
    if (await this.needsConfirmation(saved)) throw new Error(RECONFIRM_JOURNEY);
  }
  private editActive<T>(change: (current: ActiveJourneyV2 | null) => Promise<T>): Promise<T> {
    const operation = this.executionWrite.then(async (): Promise<T> => change(await this.readActive()));
    this.executionWrite = operation.then((): void => {}, (): void => {});
    return operation;
  }
  async routeOffer(active: ActiveJourneyV2): Promise<ActiveRouteOffer | null> {
    if (!active.previewCalculationId || active.status !== 'running') return null;
    const saved = await this.load();
    if (!saved || saved.tripId !== active.tripId || saved.calculationId !== active.previewCalculationId ||
      saved.comparedAtMs === undefined || saved.journey.preview) return null;
    const offer = findRouteOffer(active, saved.journey, saved.comparedAtMs, Date.now());
    if (offer !== null) {
      offer.roadsidePointIds = roadsideStops(saved.journey, offer.execution.plan);
      offer.bikeGateStops = plannedBikeGateStops(saved.journey, offer.execution, offer.roadsidePointIds);
    }
    return offer;
  }
  private async verifyOffer(active: ActiveJourneyV2 | null, displayed: ActiveRouteOffer): Promise<ActiveRouteOffer> {
    if (active?.executionId === displayed.executionId && active !== null && active.tripId === displayed.tripId &&
      active.previewCalculationId === displayed.calculationId && active.execution.plan.id === displayed.activePlanId &&
      active.execution.nextStepIndex === displayed.stepIndex) {
      const current = await this.routeOffer(active);
      if (current !== null && current.planId === displayed.planId) return current;
    }
    throw new Error('这条建议已过期或行程进度已变化，请继续当前路线');
  }
  acceptRouteOffer(displayed: ActiveRouteOffer): Promise<ActiveJourneyV2> {
    return this.editActive(async (active: ActiveJourneyV2 | null): Promise<ActiveJourneyV2> => {
      if (!active) throw new Error('没有进行中的行程');
      const current = await this.verifyOffer(active, displayed);
      active.execution = current.execution;
      active.roadsidePointIds = current.roadsidePointIds;
      active.bikeGateStops = current.bikeGateStops;
      active.previewCalculationId = undefined;
      await this.saveProgress(active);
      return await this.readActive() ?? active;
    });
  }
  dismissRouteOffer(displayed: ActiveRouteOffer): Promise<void> {
    return this.editActive(async (active: ActiveJourneyV2 | null): Promise<void> => {
      if (!active) throw new Error('没有进行中的行程');
      await this.verifyOffer(active, displayed);
      active.previewCalculationId = undefined;
      await this.saveProgress(active);
    });
  }
  private request(key: string, prepare: () => Promise<CalculationInput>, onStage?: PlanningProgress): Promise<SavedJourneyV2> {
    if (this.retired) return Promise.reject(new Error('本次规划已取消'));
    if (this.pending !== null && this.pendingKey === key) {
      if (onStage !== undefined) this.progress.add(onStage);
      return this.pending;
    }
    this.runMetrics?.fail('input',true);
    const id = ++this.runId;
    const prior = this.state;
    if (prior !== null && (prior.phase === 'planning' || prior.phase === 'early')) {
      this.publish({ runId: prior.runId, tripId: prior.tripId, phase: 'failed', saved: null, error: '本次规划已取消' });
      if (id !== this.runId) return Promise.reject(new Error('本次规划已取消'));
    }
    this.pendingKey = key;
    this.firstReady = null;
    this.comparisonReady = null;
    this.state = null;
    this.progress = new Set<PlanningProgress>();
    if (onStage !== undefined) this.progress.add(onStage);
    const kind = key.startsWith('trip:') ? 'new' : key.startsWith('parking:') ? 'parking' :
      key.startsWith('remaining:') ? 'remaining' : 'replan';
    this.pending = this.calculate(id, prepare, kind);
    return this.pending;
  }
  private async calculate(id: number, prepare: () => Promise<CalculationInput>, kind: string): Promise<SavedJourneyV2> {
    let metrics: PilotPlanning | undefined;
    const epoch = privacyEpoch();
    const generation = dataEpoch();
    const referenceGeneration = this.referenceGeneration;
    let referenceOnly = false;
    let end = Infinity;
    const isCancelled = (): boolean => this.runId !== id || this.starting || privacyEpoch() !== epoch ||
      dataEpoch() !== generation || Date.now() >= end ||
      (referenceOnly && referenceGeneration !== this.referenceGeneration);
    const calculationId = this.instanceId + '-' + id.toString();
    const startedAt = Date.now();
    let stage: string = 'input';
    let tripId = '';
    let fallback: SavedJourneyV2 | null = null;
    let timer: number | undefined = undefined;
    const elapsed = (): number => Math.max(0, Math.floor((Date.now() - startedAt) / 1000));
    const report = (): void => {
      if (!isCancelled()) this.progress.forEach((show: PlanningProgress) => {
        try { show(stage, elapsed()); } catch (_) {}
      });
    };
    try {
      await requireOnline();
      if (isCancelled()) throw new Error('本次规划已取消');
      const request = await prepare();
      tripId = request.tripId;
      const basisTime = request.previous ?? request;
      stamp(request, startedAt, basisTime.expiresAtMs);
      end = deadline(request, Date.now());
      if (!end) throw new Error(EXPIRED);
      const decorate = (saved: SavedJourneyV2): void => {
        stamp(saved, request.acquiredAtMs!, end);
        saved.recoveryRevision = request.recoveryRevision ?? request.previous?.recoveryRevision;
        saved.settledVehicles = request.settledVehicles ?? request.previous?.settledVehicles;
        saved.deferredVehicleIds = request.deferredVehicleIds ?? request.previous?.deferredVehicleIds;
        watchTemporary(saved);
      };
      const profile = await this.repo().loadProfile();
      const basis = request.previous?.profileBasis ?? (profile ? this.profileBasis(profile, request.input) : undefined);
      if (request.previous?.journey.preview === true) fallback = request.previous;
      if (isCancelled()) throw new Error('本次规划已取消');
      metrics = new PilotPlanning(calculationId,kind,request.input,request.previous?.calculationId);
      this.runMetrics = metrics;
      this.publish({ runId: id, tripId: tripId, phase: 'planning', saved: null, error: '' });
      const optional: OptionalDrive = {};
      let previewsOpen = true;
      const publishPreview = (preview: PlannedJourney, comparison: boolean): void => {
        if (!previewsOpen || isCancelled() || !preview.preview || this.state?.runId !== id) return;
        const first = this.firstReady;
        if (comparison) {
          if (!first || this.comparisonReady || this.state.phase !== 'early' ||
            preview.presentations.length <= first.journey.presentations.length ||
            !preview.presentations.every(view => view.canStart) ||
            !first.journey.presentations.every(view => preview.presentations.some(next => next.planId === view.planId))) return;
        } else if (first || this.state.phase !== 'planning') return;
        compactJourney(preview);
        const saved: SavedJourneyV2 = { tripId: tripId, calculationId: calculationId, journey: preview, profileBasis: basis };
        decorate(saved);
        if (comparison) this.comparisonReady = saved;
        else {
          this.firstReady = saved;
          metrics?.preview(preview);
        }
        this.publish({ runId: id, tripId: tripId, phase: 'early', saved: saved, error: '' });
      };
      const options: PlanningOptions = {
        isCancelled: isCancelled,
        onStage: (next: string): void => { stage = next; report(); },
        onFirstReady: (preview: PlannedJourney): void => publishPreview(preview, false),
        onComparisonReady: (preview: PlannedJourney): void => publishPreview(preview, true),
        deferDrivingReference: (lookup: DrivingReferenceLookup): void => { optional.lookup = lookup; }
      };
      if (this.progress.size > 0) timer = setInterval(() => { if (elapsed() >= 10) report(); }, 5000);
      const port = createHuaweiJourneyPort(appContext.get(), isCancelled);
      port.setRequestObserver?.(event => metrics?.observe(event));
      const journey = await planJourney(request.input, port, options);
      previewsOpen = false;
      if (isCancelled()) throw new Error('本次规划已取消');
      const candidates = journey.result.plans.length;
      const rejected = journey.audit.rejected.length;
      const previous = request.previous;
      if (journey.presentations.length === 0 && previous !== undefined && previous.journey.presentations.length > 0) {
        metrics.complete(journey,candidates,rejected);
        const reason = journey.result.recommendationNotice ?? '这次没有算出完整往返。';
        throw new Error(reason + '已保留上次方案，卡片中的班次和时间是上次的估计。');
      }
      // Persist only the displayed choices and their reference, not the full search tree.
      const ids: string[] = journey.result.representatives.map((p: JourneyPlan) => p.id);
      for (const presentation of journey.presentations) {
        if (presentation.referencePlanId !== undefined) ids.push(presentation.referencePlanId);
      }
      journey.result.plans = journey.result.plans.filter((p: JourneyPlan) => ids.includes(p.id));
      // Trim unused map data before taking any storage copy. An unlisted drive
      // has no retained route to verify on reopen; keep that estimate in memory.
      compactJourney(journey);
      let persistedJourney = journey;
      if (journey.result.directDrive !== undefined && !journey.result.directDrive.planId) {
        persistedJourney = JSON.parse(JSON.stringify(journey)) as PlannedJourney;
        const result = persistedJourney.result;
        result.directDrive = directDriveReference(result.plans, result.representatives,
          persistedJourney.input, result.comparisonTimeBasis);
        persistedJourney.presentations = presentJourneys(result, persistedJourney.input);
      }
      const saved: SavedJourneyV2 = { tripId: tripId, calculationId: calculationId, journey: journey,
        comparedAtMs: Date.now(), profileBasis: basis };
      decorate(saved);
      const stored: SavedJourneyV2 = { tripId: saved.tripId, calculationId: saved.calculationId,
        journey: persistedJourney, comparedAtMs: saved.comparedAtMs, profileBasis: saved.profileBasis,
        acquiredAtMs: saved.acquiredAtMs, expiresAtMs: saved.expiresAtMs,
        recoveryRevision: saved.recoveryRevision, settledVehicles: saved.settledVehicles,
        deferredVehicleIds: saved.deferredVehicleIds };
      if (saved.recoveryRevision) await recovery.prepareRemaining(saved.recoveryRevision);
      const commit = this.recentWrite.then(async (): Promise<void> => {
        if (isCancelled()) throw new Error('本次规划已取消');
        stage = 'storage';
        await this.repo().saveJourneyV2(JSON.stringify(stored));
      });
      this.recentWrite = commit.then((): void => {}, (): void => {});
      await commit;
      if (isCancelled()) throw new Error('本次规划已取消');
      metrics.complete(journey,candidates,rejected);
      this.publish({ runId: id, tripId: tripId, phase: 'complete', saved: saved, error: '' });
      referenceOnly = true;
      if (optional.lookup && !isCancelled()) {
        // Read-only enhancement. The main result is already durable and selectable.
        // A start permanently retires this lookup, even after the start lock is released.
        optional.lookup().then(reference => {
          if (!reference || isCancelled() || this.state?.saved !== saved || this.state.phase !== 'complete') return;
          saved.journey.result.directDrive = reference;
          this.publish({ runId: id, tripId: tripId, phase: 'complete', saved: saved, error: '' });
        }).catch(() => {});
      }
      return saved;
    } catch (error) {
      metrics?.fail(stage,isCancelled());
      if (!isCancelled()) {
        if (this.firstReady === null && fallback !== null) this.firstReady = fallback;
        this.publish({ runId: id, tripId: tripId, phase: 'failed', saved: this.comparisonReady ?? this.firstReady,
          error: (error as Error).message });
      }
      throw error as Error;
    } finally {
      if (timer !== undefined) clearInterval(timer);
      if (this.runId === id) { this.pending = null; this.progress.clear(); }
    }
  }
  async planRemaining(expected: string, edits: RemainingInput, onStage?: PlanningProgress): Promise<SavedJourneyV2> {
    return this.request('remaining:' + expected + ':' + JSON.stringify(edits), async (): Promise<CalculationInput> => {
      const facts = await recovery.prepareRemaining(expected);
      const required = facts.vehicles.filter(v => v.status !== 'atGoal');
      if (!facts.tripId || required.length !== edits.vehicles.length ||
        required.some(v => !edits.vehicles.some(p => p.vehicleId === v.id && p.kind === v.kind))) {
        throw new Error('请逐辆核对还要安置的原车。');
      }
      const pending = facts.task !== 'done';
      // Keep every original ID in the review, but send only selected vehicles
      // and their locations to the planner. The live trip is still untouched.
      const selected = edits.vehicles.filter(v => v.usableThisTrip !== false);
      const deferred = edits.vehicles.filter(v => v.usableThisTrip === false).map(v => v.vehicleId);
      if (deferred.length && !selected.length) throw new Error('请至少保留一辆需要移动的车。');
      const lookup: Place[] = [];
      const add = (p?: Place): void => { if (p) lookup.push(p); };
      add(facts.origin); add(facts.errand); add(facts.personGoal);
      for (const v of required) { add(v.point); add(v.goal); }
      const ids = [edits.originId, edits.personGoalId];
      if (pending) ids.push(edits.errandId ?? '');
      for (const v of selected) ids.push(v.currentPlaceId, v.goalPlaceId);
      lookup.push(...await this.repo().loadPlaces(ids));
      const points: Point[] = [];
      let expiresAtMs = Infinity;
      const resolve = (id: string): Point => {
        const place = lookup.find(p => p.placeId === id);
        if (!place || !savedPlaceDeadline(place, Date.now())) throw new Error('请补齐本次人和车的实际位置与目的地。');
        expiresAtMs = Math.min(expiresAtMs, place.expiresAtMs!);
        const point = this.point(place);
        if (!points.some(p => p.id === id)) points.push(point);
        return point;
      };
      const origin = resolve(edits.originId);
      const goal = resolve(edits.personGoalId);
      const errand = pending ? resolve(edits.errandId ?? '') : origin;
      const vehicles: CoreVehicle[] = [];
      for (const v of selected) vehicles.push({ id: v.vehicleId, kind: v.kind,
        currentPointId: resolve(v.currentPlaceId).id, goalPointId: resolve(v.goalPlaceId).id });
      const input: JourneyInput = { origin, errand, personGoal: goal, vehicles, points, knownParking: [],
        resuming: true, outboundDepartureSec: Math.floor(Date.now() / 1000) };
      if (!pending) input.startPhase = 'return';
      const settled: RecoveryVehicle[] = [];
      for (const v of facts.vehicles.filter(p => p.status === 'atGoal')) {
        settled.push({ id: v.id, kind: v.kind, status: 'atGoal', confirmedAtMs: v.confirmedAtMs, goal: v.goal });
      }
      return { tripId: facts.tripId, input, recoveryRevision: expected, settledVehicles: settled,
        deferredVehicleIds: deferred, expiresAtMs };
    }, onStage);
  }

  async planTrip(tripId: string, onStage?: PlanningProgress): Promise<SavedJourneyV2> {
    return this.request('trip:' + tripId, async (): Promise<CalculationInput> => {
      const trip = await this.repo().loadTripContext(tripId);
      if (trip === null) throw new Error('本次行程不存在，请重新确认');
      const places = await this.repo().loadPlaces(trip.places.map(p => p.placeId));
      let expiresAtMs = Infinity;
      for (const p of trip.places) {
        const current = places.find(v => v.placeId === p.placeId);
        if (!current || current.label !== p.label || current.coord?.lat !== p.coord?.lat ||
          current.coord?.lng !== p.coord?.lng || !savedPlaceDeadline(current, Date.now())) throw new Error(EXPIRED);
        expiresAtMs = Math.min(expiresAtMs, current.expiresAtMs!, p.expiresAtMs ?? Infinity);
      }
      return { tripId: tripId, input: this.input(trip), expiresAtMs };
    }, onStage);
  }
  async confirmParking(planId: string, onStage?: PlanningProgress, displayed?: SavedJourneyV2): Promise<SavedJourneyV2> {
    const key = 'parking:' + (displayed?.calculationId ?? '') + ':' + planId;
    return this.request(key, async (): Promise<CalculationInput> => {
      const saved = await this.sourceOf(planId, displayed);
      await this.checkNewInput(saved);
      const input = confirmPlanParking(saved.journey, planId);
      input.outboundDepartureSec = Math.floor(Date.now() / 1000);
      return { tripId: saved.tripId, input: input, previous: saved };
    }, onStage);
  }
  async replan(onStage?: PlanningProgress, displayed?: SavedJourneyV2): Promise<SavedJourneyV2> {
    // Unlike other planning entry points this one loads the input before request().
    const consent = privacyEpoch();
    checkOnlineSession(consent);
    const atClick = this.runId;
    const saved = await this.displaySource(displayed);
    await this.checkNewInput(saved);
    checkOnlineSession(consent);
    const key = 'replan:' + saved.tripId + ':' + (saved.calculationId ?? '');
    if (this.runId !== atClick && !(this.pending !== null && this.pendingKey === key)) {
      throw new Error('方案已更新，请从当前列表重新选择');
    }
    return this.request(key, async (): Promise<CalculationInput> => {
      const input = JSON.parse(JSON.stringify(saved.journey.input)) as JourneyInput;
      input.outboundDepartureSec = Math.floor(Date.now() / 1000);
      return { tripId: saved.tripId, input: input, previous: saved };
    }, onStage);
  }
  private async displaySource(displayed?: SavedJourneyV2): Promise<SavedJourneyV2> {
    // Both previews share a calculation ID. Start only a route that was
    // actually shown on the selected snapshot, even after a later result.
    const preview = displayed === this.comparisonReady ? this.comparisonReady :
      displayed === this.firstReady ? this.firstReady : null;
    const saved = displayed?.journey.preview === true ? preview : await this.load();
    if (saved === null) throw new Error(displayed === undefined ? '请先计算本次行程' : '方案已更新，请从当前列表重新选择');
    if (!deadline(saved, Date.now())) throw new Error(EXPIRED);
    if (displayed !== undefined && (displayed.tripId !== saved.tripId || displayed.calculationId !== saved.calculationId)) {
      throw new Error('方案已更新，请从当前列表重新选择');
    }
    return saved;
  }
  private async sourceOf(planId: string, displayed?: SavedJourneyV2): Promise<SavedJourneyV2> {
    const saved = await this.displaySource(displayed);
    if (!saved.journey.presentations.some(v => v.planId === planId)) throw new Error('方案已更新，请从当前列表重新选择');
    return saved;
  }
  async start(planId: string, displayed?: SavedJourneyV2): Promise<void> {
    if (this.starting) throw new Error('正在开始所选行程');
    this.referenceGeneration++;
    this.starting = true;
    try { await this.editActive((current: ActiveJourneyV2 | null) => this.startSelected(current, planId, displayed)); }
    finally { this.starting = false; }
  }
  private async startSelected(current: ActiveJourneyV2 | null, planId: string, displayed?: SavedJourneyV2): Promise<void> {
    const facts = await this.repo().recoveryFacts();
    const saved = await this.sourceOf(planId, displayed);
    if (saved.recoveryRevision) {
      await recovery.prepareRemaining(saved.recoveryRevision);
      const required = facts.vehicles.filter(v => v.status !== 'atGoal');
      const selected = saved.journey.input.vehicles;
      const deferred = saved.deferredVehicleIds ?? [];
      if (saved.tripId !== facts.tripId || selected.length + deferred.length !== required.length || (deferred.length && !selected.length) ||
        required.some(v => selected.some(s => s.id === v.id && s.kind === v.kind) === deferred.includes(v.id))) {
        throw new Error('参与车辆已变化，请重新核对余程。');
      }
    } else {
      if (current?.status === 'running' || facts.state === 'live' || facts.state === 'needsReview' ||
        (await this.repo().loadActiveTrip())?.progress.state === 'running') throw new Error('请先继续或结束当前行程');
      if (facts.state === 'blocked') throw new Error('未完成的行程还需核对。');
    }
    if (await this.requiresNewInput(saved, current)) throw new Error(RECONFIRM_JOURNEY);
    if (saved.journey.preview === true && this.firstReady?.calculationId !== saved.calculationId) {
      throw new Error('方案已更新，请从当前列表重新选择');
    }
    const execution = beginJourney(saved.journey, planId);
    const roadside = roadsideStops(saved.journey, execution.plan);
    const active: ActiveJourneyV2 = { tripId: saved.tripId, errandName: saved.journey.input.errand.name,
      execution: execution, status: 'running', roadsidePointIds: roadside,
      bikeGateStops: plannedBikeGateStops(saved.journey, execution, roadside) };
    const input = saved.journey.input;
    stamp(active, saved.acquiredAtMs!, saved.expiresAtMs);
    active.remainingOnly = input.startPhase === 'return';
    active.settledVehicles = saved.settledVehicles;
    active.personGoal = routePlace(input.personGoal, active);
    if (active.remainingOnly) active.errandName = '余程';
    else active.errand = routePlace(input.errand, active);
    active.goals = [];
    for (const v of input.vehicles) {
      const goal = input.points.find(p => p.id === v.goalPointId);
      const start = input.points.find(p => p.id === v.currentPointId);
      const old = saved.recoveryRevision ? facts.vehicles.find(item => item.id === v.id) : undefined;
      const recoveringPark = old?.status === 'pendingPickup' || old?.status === 'parked';
      const confirmed = recoveringPark && start ? await this.repo().loadPlace(start.id) : null;
      active.goals.push({ id: v.id, kind: v.kind, status: old?.status ?? 'unknown',
        parkingId: recoveringPark ? old?.parkingId ?? active.tripId + '/' + v.id + '/reconfirmed' : undefined,
        point: recoveringPark && start ? confirmed ?? routePlace(start, active) : undefined,
        goal: goal ? routePlace(goal, active) : undefined, reference: start ? routePlace(start, active) : undefined });
    }
    if (saved.journey.preview === true) {
      active.previewCalculationId = saved.calculationId;
      active.executionId = this.instanceId + '/' + (++this.executionSequence).toString();
    }
    try {
      await this.repo().recordJourneyUse(saved.tripId, JSON.stringify(active), current?.tripId, facts.revision);
    } catch (error) {
      storageFailure('start',error as Error);
      throw error as Error;
    }
    started(saved,active);
  }
  async completeStep(): Promise<ActiveJourneyV2> {
    return this.editActive(async (active: ActiveJourneyV2 | null): Promise<ActiveJourneyV2> => {
      if (active === null || active.status !== 'running') throw new Error('没有进行中的行程');
      return this.saveThrough(active, active.execution.nextStepIndex + 1);
    });
  }
  async completeDestination(tripId: string, planId: string, expectedIndex: number, gate?: BikeGateChoice): Promise<ActiveJourneyV2> {
    return this.editActive(async (active: ActiveJourneyV2 | null): Promise<ActiveJourneyV2> => {
      if (active === null || active.status !== 'running' || active.tripId !== tripId ||
        active.execution.plan.id !== planId || active.execution.nextStepIndex !== expectedIndex) {
        throw new Error('行程进度已变化，请核对当前目的地');
      }
      const range = destinationRanges(active.execution.steps).find(r => r.start <= expectedIndex && expectedIndex < r.end);
      if (range === undefined) throw new Error('找不到当前目的地');
      if (gate !== undefined) {
        recordBikeGate(active, gate);
        if (gate.position?.capturedAtMs) stamp(active, gate.position.capturedAtMs);
      }
      return this.saveThrough(active, range.end);
    });
  }
  private async saveProgress(active: ActiveJourneyV2): Promise<void> {
    try {
      await this.repo().saveExecutionV2(JSON.stringify(active), active.recoveryRevision);
    } catch (error) {
      storageFailure('progress',error as Error);
      throw error as Error;
    }
  }
  private async saveThrough(active: ActiveJourneyV2, end: number): Promise<ActiveJourneyV2> {
    const start = active.execution.nextStepIndex;
    for (let index = start; index < end; index++) {
      const step = active.execution.steps[index];
      if (step?.kind === 'pickup' && active.bikeGateRecords) {
        active.bikeGateRecords = active.bikeGateRecords.filter(record =>
          record.vehicleId !== step.vehicleId || record.parkActionIndex > step.parentActionIndex);
        if (!active.bikeGateRecords.length) active.bikeGateRecords = undefined;
      }
      active.execution = completeCurrentInstruction(active.execution);
      if (active.execution.nextStepIndex !== index + 1) throw new Error('这一站的行程进度无法恢复');
    }
    if (active.execution.done) {
      active.status = 'completed';
      active.bikeGateRecords = undefined;
    }
    await this.saveProgress(active);
    progressed(active,start);
    if (active.status === 'running') return await this.readActive() ?? active;
    // Release any in-memory remaining-route preview carrying an actual parking correction.
    invalidateData();
    return active;
  }
  async abandon(displayed?: ActiveJourneyV2): Promise<void> {
    return this.editActive(async (active: ActiveJourneyV2 | null): Promise<void> => {
      if (active === null || active.status !== 'running') return;
      if (displayed && (active.tripId !== displayed.tripId || active.execution.plan.id !== displayed.execution.plan.id ||
        active.execution.nextStepIndex !== displayed.execution.nextStepIndex)) throw new Error('行程进度已变化，请重新核对。');
      const expected = active.recoveryRevision;
      if (!expected) throw new Error('请重新核对当前行程。');
      await recovery.end(expected);
    });
  }
  async clearFinished(): Promise<void> {
    return this.editActive(async (active: ActiveJourneyV2 | null): Promise<void> => {
      if (active?.status === 'running') throw new Error('请先结束当前行程');
      try {
        if (active) await this.repo().recordJourneyUse(active.tripId);
        await this.repo().clearExecutionV2();
      } catch (error) {
        storageFailure('recovery',error as Error);
        throw error as Error;
      }
    });
  }
  async openMap(requested: JourneyInstruction, displayed: ActiveJourneyV2,
    stillVisible: () => boolean = (): boolean => true): Promise<string> {
    const privacy = privacyEpoch();
    const generation = dataEpoch();
    await requireOnline();
    const write = this.executionWrite;
    const active = await this.active();
    if (!active || active.status !== 'running') throw new Error(EXPIRED);
    const execution = active.execution;
    const index = execution.nextStepIndex;
    const range = destinationRanges(execution.steps).find(r => r.start <= index && index < r.end);
    const changed = '行程进度已变化，请重新核对当前路线。';
    if (!range || displayed.status !== 'running' || active.tripId !== displayed.tripId ||
      active.executionId !== displayed.executionId || execution.plan.id !== displayed.execution.plan.id ||
      index !== displayed.execution.nextStepIndex || (displayed.recoveryRevision !== undefined &&
      active.recoveryRevision !== displayed.recoveryRevision)) throw new Error(changed);
    // The visible walk can span several provider sections or end at a user-selected address.
    // Only send the saved current stage's endpoints, never coordinates supplied by a stale view.
    const route = stageRoute(execution.steps, range, execution.plan, index, bikePickupGate(active, range) !== null);
    const step = route.navigation.find(n => n.step.kind === requested.kind &&
      n.step.parentActionIndex === requested.parentActionIndex && sameMapPoint(n.step.from, requested.from) &&
      sameMapPoint(n.step.to, requested.to))?.step;
    if (!step) throw new Error(changed);
    await requireOnline();
    if (generation !== dataEpoch() || !deadline(active, Date.now())) throw new Error(EXPIRED);
    checkOnlineSession(privacy);
    if (write !== this.executionWrite || !stillVisible() || !recovery.isForeground()) throw new Error(changed);
    try {
      if (step.kind === 'ride' && deviceInfo.sdkApiVersion < 21) {
        await petalMaps.openMapTextSearch(appContext.get(), { destinationName: step.to.name });
        navigation(step.kind,true);
        return '已打开花瓣地图搜索。请选择公交并核对起终点，返回后可继续当前步骤。';
      }
      await petalMaps.openMapRoutePlan(appContext.get(), {
        originPosition: { latitude: step.from.lat, longitude: step.from.lng }, originName: step.from.name,
        destinationPosition: { latitude: step.to.lat, longitude: step.to.lng }, destinationName: step.to.name,
        vehicleType: step.kind === 'drive' ? petalMaps.VehicleType.DRIVING
          : step.kind === 'ebike' ? petalMaps.VehicleType.CYCLING
          : step.kind === 'ride' ? petalMaps.VehicleType.TRANSIT : petalMaps.VehicleType.WALKING
      });
      navigation(step.kind,true);
      return step.kind === 'ebike' ? '花瓣显示自行车路线，本应用的电瓶车时间按0.6估算。返回后仍停留在此步。'
        : step.kind === 'ride' ? '花瓣会重新查询站间路线，请核对线路和发车时间。返回后仍停留在此步。'
        : '返回后仍停留在此步，请在实际完成后确认。';
    } catch (error) {
      const err = error as BusinessError;
      navigation(step.kind,false,err?.code);
      const code = typeof err?.code === 'number' ? '（' + err.code.toString() + '）' : '';
      throw new Error('暂未打开花瓣地图' + code + '。请重试，或在「行程选项」里复制走法。');
    }
  }
}

export let journeyServiceV2: JourneyServiceV2 = new JourneyServiceV2();

export function resetJourneyService(): void {
  journeyServiceV2.retire();
  journeyServiceV2 = new JourneyServiceV2();
}
