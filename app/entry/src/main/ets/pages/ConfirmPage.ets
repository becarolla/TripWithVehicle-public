import { pilotMetrics } from '../application/PilotMetrics';
import { pilotDiagnostic } from '../application/PilotDiagnostic';
import { FeedbackPanel } from '../components/FeedbackPanel';
import { elapsedBucket, recordLocationResult } from '../application/FeedbackService';
import { samePlaceText, UNNAMED_FIX } from '../components/PlaceNames';
import { samePlace } from '@trip/planner-core/src/location';
import { recovery } from '../application/RecoveryService';
import { verifyPage, openRecovery } from '../components/PageAccess';
import { RemainingInput } from '../application/RecoveryTypes';
import { router } from '@kit.ArkUI';
import { tripService } from '../application/TripService';
import { journeyServiceV2, JourneyPlanningState, SavedJourneyV2 } from '../application/JourneyServiceV2';
import { stageText } from '../components/JourneyText';
import { savedPlaceLabel, placeAddressHint, placeDescription, placeHint } from '../components/Format';
import { TripPlaceField, TripRouteSummary, TripStyle, TripButton, TripHeader, TripNotice, TripIcon, TripLink, TripFold, TripRow } from '../components/TripUI';
import { GoalKind, Profile, vehicleForTrip, vehicleKindLabel, errorOf } from '../application/Contracts';
import { Place, Vehicle, VehicleKind } from '../domain/Models';
import { pickerBroker, TripPlaceChoice } from '../components/PlacePicker';

interface PlaceOption {
  place: Place;
  name: string;
  label: string;
  hint: string;
  ambiguous: boolean;
}

interface VehicleToggle {
  vehicleId: string;
  kind: VehicleKind;
  currentPlaceId: string;
  goalPlaceId: string;
  usable: boolean;
  currentLabel: string;
  goalLabel: string;
}

interface ConfirmationParams { resumeDraftId?: string; recoveryRevision?: string; recentErrandId?: string; goalId?: string; goalKind?: GoalKind; vehicleIds?: string[] }

@Entry
@Component
struct ConfirmPage {
  @State ready: boolean = false;
  @State shortForm: boolean = false;
  @State errand: Place | null = null;
  @State origin: Place | null = null;
  @State locatingOrigin: boolean = false;
  @State originFallback: string = '';
  @State goal: Place | null = null;
  @State setupOpen: boolean = false;
  @State goalKind: GoalKind = 'home';
  @State vehicles: VehicleToggle[] = [];
  @State moving: VehicleToggle[] = [];
  @State omitted: string[] = [];
  @State commonPlaces: Place[] = [];
  @State hasHome: boolean = false;
  @State hasWork: boolean = false;
  @State draftId: string = '';
  @State busy: boolean = false;
  @State planningText: string = '';
  @State errorText: string = '';
  private profile: Profile | null = null;
  private visit: number = 0;
  private stopWaiting: (() => void) | null = null;
  private cancelWait: (() => void) | null = null;

  @State recovering: boolean = false;
  @State alreadyDone: boolean = false;
  @State settled: string = '';
  @State vehiclesWithNotes: string[] = [];
  @State online: boolean = false;
  @State planningIssue: string = '';
  private viewed: boolean = false;
  private autoOrigin: boolean = false;
  private waitingSince: number = 0;
  private firstReady: boolean = false;

  private recordView(mode: string): void {
    if (this.viewed) return;
    this.viewed = true;
    pilotMetrics.record('confirm_view', mode);
  }

  private sourceRevision: string = '';
  private checkedPlaces: Place[] = [];
  private async checkedPlace(id: string): Promise<Place | null> {
    if (!id) return null;
    const fromFacts = this.checkedPlaces.find(p => p.placeId === id);
    return fromFacts ?? await tripService.loadPlaceById(id);
  }
  private initialized: boolean = false;
  private stop: (() => void) | null = null;

  onPageShow(): void {
    this.stop?.();
    this.stop = recovery.subscribe(() => this.refresh());
    this.refresh();
  }
  private async refresh(): Promise<void> {
    const tick = ++this.visit;
    this.stopOriginLookup();
    this.closeMoves();
    this.stopWaiting?.(); this.stopWaiting = null;
    this.cancelWait = null;
    this.ready = false; this.online = false; this.busy = false; this.checkedPlaces = []; this.commonPlaces = [];
    this.errorText = ''; this.planningText = ''; this.planningIssue = '';
    if (!recovery.isForeground()) return;
    try {
      const online = await verifyPage();
      if (tick !== this.visit) return;
      this.online = online;
      const args = router.getParams() as ConfirmationParams;
      this.sourceRevision = args?.recoveryRevision ?? '';
      this.recovering = this.sourceRevision.length > 0;
      if (this.recovering) {
        const snap = await recovery.prepareRemaining(this.sourceRevision);
        if (tick !== this.visit) return;
        if (!snap.canPlan || snap.task === 'unknown') {
          this.errorText = '请返回行程记录，核对办事进度和车辆。'; return;
        }
        if (snap.origin) this.checkedPlaces.push(snap.origin);
        if (snap.personGoal) this.checkedPlaces.push(snap.personGoal);
        if (snap.errand) this.checkedPlaces.push(snap.errand);
        for (const v of snap.vehicles) {
          if (v.point) this.checkedPlaces.push(v.point);
          if (v.goal) this.checkedPlaces.push(v.goal);
        }
        this.alreadyDone = snap.task === 'done';
        this.settled = snap.vehicles.filter(v => v.status === 'atGoal').map(v => vehicleKindLabel(v.kind) + '已归位，不再移动').join('，');
        this.vehiclesWithNotes = snap.vehicles.filter(v => !!v.note).map(v => v.id);
        if (!this.initialized) {
          this.origin = snap.origin ?? null;
          this.goal = snap.personGoal ?? null;
          this.errand = this.alreadyDone ? null : snap.errand ?? null;
          this.goalKind = 'custom';
          const remaining: VehicleToggle[] = [];
          for (const v of snap.vehicles) {
            if (v.status === 'atGoal') continue;
            remaining.push({ vehicleId: v.id, kind: v.kind, usable: true,
              currentPlaceId: v.point?.placeId ?? '', goalPlaceId: v.goal?.placeId ?? '',
              currentLabel: v.point ? this.displayPlace(v.point) : '请核对实际位置',
              goalLabel: v.goal ? this.displayPlace(v.goal) : '请补归处' });
          }
          this.vehicles = remaining;
        }
      } else if (!this.initialized) {
        await this.init(tick);
        if (tick !== this.visit) return;
        this.initialized = this.ready && this.vehicles.length > 0;
        if (!this.initialized) return;
        this.recordView(args?.resumeDraftId ? 'draft' : 'new');
        if (!args?.resumeDraftId) await this.suggestOrigin(tick);
        if (tick === this.visit && this.online && !args?.recentErrandId) await this.rebuild();
        return;
      }
      if (this.initialized) {
        const origin = this.origin ? await this.checkedPlace(this.origin.placeId) : null;
        const goal = this.goal ? await this.checkedPlace(this.goal.placeId) : null;
        const errand = this.errand ? await this.checkedPlace(this.errand.placeId) : null;
        const profile = await tripService.loadProfile();
        if (tick !== this.visit) return;
        this.profile = profile.ok ? profile.data : null;
        this.hasHome = !!this.profile?.homePlaceId; this.hasWork = !!this.profile?.workPlaceId;
        this.origin = origin; this.goal = goal; this.errand = errand;
        await this.showVehicles(this.toVehicles());
        if (tick !== this.visit) return;
      }
      await this.loadChoices(tick);
      if (tick !== this.visit) return;
      if (this.recovering && !this.initialized) {
        this.hasHome = !!this.profile?.homePlaceId;
        this.hasWork = !!this.profile?.workPlaceId;
        await this.showVehicles(this.toVehicles());
        if (tick !== this.visit) return;
      }
      this.initialized = true;
      this.ready = true;
      this.recordView(this.recovering ? 'remaining' : args?.resumeDraftId ? 'draft' : 'new');
      if (!this.recovering && this.vehicles.length && this.online) await this.rebuild();
    } catch (_) {
      if (tick === this.visit) this.errorText = '资料可能已变更。请重新读取，或返回行程记录核对。';
    }
  }
  onPageHide(): void {
    this.stopOriginLookup();
    this.closeMoves();
    this.ready = false; this.busy = false; this.errorText = '';
    this.stop?.(); this.stop = null;
    this.visit++;
    this.stopWaiting?.();
    this.stopWaiting = null;
    this.cancelWait = null;
    if (this.planningText) {
      this.planningText = '';
      this.busy = false;
    }
  }

  private fieldHint(point: Place): string {
    const hint = placeHint(point);
    if (savedPlaceLabel(point) !== UNNAMED_FIX) return hint;
    const action = this.online ? '可搜地址改选' : '可改选已存地点';
    return hint ? hint + ' · ' + action : action;
  }

  private displayPlace(place: Place): string {
    return savedPlaceLabel(place, this.profile?.homePlaceId, this.profile?.workPlaceId);
  }

  // A denied, interrupted or failed fix may use the first car's saved default.
  // Never substitute a past trip, a different car or the person's destination.
  private stopOriginLookup(): void {
    if (!this.locatingOrigin) return;
    this.locatingOrigin = false;
    if (this.origin) return;
    const first = this.profile?.vehicles[0];
    const fallback = this.commonPlaces.find(p => p.placeId === first?.goalPlaceId);
    if (first && fallback?.coord && (fallback.expiresAtMs === undefined || fallback.expiresAtMs > Date.now())) {
      this.origin = fallback;
      this.originFallback = '未定位，先用' + vehicleKindLabel(first.kind) + '默认停放点';
    }
  }

  private async suggestOrigin(tick: number): Promise<void> {
    if (this.origin || this.recovering) return;
    this.locatingOrigin = true;
    const current = (): boolean => tick === this.visit && this.locatingOrigin && !this.origin;
    try {
      if (!this.online) return;
      const result = await tripService.currentLocationPlace('定位点', 'vehicleAccess', current, true);
      if (!current()) return;
      recordLocationResult(result.ok && !!result.data.coord, result.ok ? undefined : errorOf(result));
      if (!result.ok || !result.data.coord) return;
      this.autoOrigin = true;
      this.origin = result.data;
      this.originFallback = '';
    } catch (_) {
      if (current()) recordLocationResult(false);
    } finally {
      if (tick === this.visit) this.stopOriginLookup();
    }
  }

  private async init(tick: number): Promise<void> {
    const params = router.getParams() as ConfirmationParams;
    const newVisit = !!params?.recentErrandId;
    const errandId = params?.recentErrandId ?? AppStorage.get<string>('pendingErrandId');
    if (errandId === undefined) {
      this.errorText = '没有选中的办事点，请返回重新搜索';
      this.ready = false;
      return;
    }
    const errand = await tripService.loadPlaceById(errandId);
    if (tick !== this.visit) return;
    if (errand === null) {
      this.errorText = '办事点已失效，请返回重新搜索';
      this.ready = false;
      return;
    }
    this.errand = errand;
    const profileResult = await tripService.loadProfile();
    if (tick !== this.visit) return;
    if (!profileResult.ok || profileResult.data === null) {
      this.errorText = '请先保存车辆档案';
      this.ready = true;
      return;
    }
    const profile: Profile = profileResult.data;
    this.profile = profile;
    this.hasHome = profile.homePlaceId !== undefined;
    this.hasWork = profile.workPlaceId !== undefined;

    if (profile.vehicles.length === 0) {
      this.errorText = '档案里没有可用车辆';
      this.ready = true;
      return;
    }
    const defaults = profile.vehicles.map(vehicleForTrip);
    if (newVisit) {
      this.goalKind = params.goalKind ?? 'custom';
      const goalId = params.goalId ?? (this.goalKind === 'home' ? profile.homePlaceId : this.goalKind === 'work' ? profile.workPlaceId : undefined);
      this.goal = goalId ? await tripService.loadPlaceById(goalId) : null;
      if (!this.goal) this.errorText = '原终点已不可用，请重新选择本次终点。';
      this.origin = null;
      if (tick !== this.visit) return;
      await this.loadInitialChoices(tick, defaults, params.vehicleIds);
      return;
    }
    // Only “继续填写上次行程” may restore a draft. A new search for the
    // same errand can be a completely different trip.
    let restored = false;
    let draftVehicles: Vehicle[] | undefined = undefined;
    if (params?.resumeDraftId) {
      const currentSession = await tripService.getSession();
      const draftResult = await tripService.loadDraft();
      if (tick !== this.visit) return;
      const previous = draftResult.ok ? draftResult.data : null;
      if (previous && previous.draftId === params.resumeDraftId &&
        previous.errandPlaceId === errand.placeId && previous.confirmed !== true &&
        currentSession !== null && previous.sessionId === currentSession.sessionId &&
        previous.providerId === currentSession.providerId) {
        this.draftId = previous.draftId;
        if (previous.vehicles.length > 0) {
          draftVehicles = previous.vehicles;
        }
        this.origin = null;
        if (previous.originPlaceId !== undefined) {
          const previousOrigin = await tripService.loadPlaceById(previous.originPlaceId);
          if (previousOrigin !== null) {
            this.origin = previousOrigin;
          }
        }
        // A sweep may already have removed the expired ID. Do not silently
        // replace a missing draft destination with today's home or work.
        restored = true;
        this.goal = previous.personGoalPlaceId ? await tripService.loadPlaceById(previous.personGoalPlaceId) : null;
        this.goalKind = previous.personGoalKind ?? 'custom';
        if (!this.goal) this.errorText = '原终点已不可用，请重新选择本次终点。';
      } else {
        this.errorText = '草稿已变化，请回首页重新选择。';
        return;
      }
    }
    const homeId = profile.homePlaceId;
    const workId = profile.workPlaceId;
    if (!restored && this.hasHome && homeId !== undefined) {
      this.goalKind = 'home';
      this.goal = await tripService.loadPlaceById(homeId);
    } else if (!restored && this.hasWork && workId !== undefined) {
      this.goalKind = 'work';
      this.goal = await tripService.loadPlaceById(workId);
    } else if (!restored) {
      this.goalKind = 'custom';
      this.goal = null;
    }
    if (tick !== this.visit) return;
    await this.loadInitialChoices(tick, draftVehicles ?? defaults);
  }

  // A refresh during this read must restart initialization. Otherwise the next
  // visit can assume the form already requested an origin and skip it entirely.
  private async loadInitialChoices(tick: number, vehicles: Vehicle[], selectedIds?: string[]): Promise<void> {
    await this.showVehicles(vehicles, selectedIds);
    if (tick !== this.visit) return;
    await this.loadChoices(tick);
    if (tick === this.visit) this.ready = true;
  }

  private async rebuild(vehiclesOverride?: Vehicle[]): Promise<void> {
    if (this.recovering || !this.ready || !this.online) return;
    const tick = this.visit;
    const errand = this.errand;
    const origin = this.origin;
    if (errand === null || origin === null) {
      return;
    }
    if (this.goal === null) return;
    const override = vehiclesOverride === undefined
      ? (this.vehicles.length === 0 ? undefined : this.toVehicles())
      : vehiclesOverride;
    this.busy = true;
    this.errorText = '';
    this.planningIssue = '';
    const shown = this.goal;
    const goalPlace = await tripService.loadPlaceById(shown.placeId);
    if (tick !== this.visit) return;
    if (!goalPlace?.coord || shown.label !== goalPlace.label || shown.coord?.lat !== goalPlace.coord.lat ||
      shown.coord?.lng !== goalPlace.coord.lng || shown.coord?.system !== goalPlace.coord.system) {
      this.goal = null;
      this.draftId = '';
      this.busy = false;
      this.errorText = '原终点已不可用，请重新选择本次终点。';
      return;
    }
    const result = await tripService.prepareTrip({
      errand: errand,
      goalKind: this.goalKind,
      goalPlace: goalPlace,
      originKind: 'custom',
      originPlace: origin,
      vehicles: override,
      existingDraftId: this.draftId.length === 0 ? undefined : this.draftId
    });
    if (tick !== this.visit) return;
    if (!result.ok) {
      this.busy = false;
      this.draftId = '';
      this.errorText = errorOf(result).message;
      return;
    }
    const draft = result.data;
    this.draftId = draft.draftId;
    this.goalKind = draft.personGoalKind ?? 'custom';
    await this.showVehicles(draft.vehicles);
    if (tick === this.visit && !this.planningText) this.busy = false;
  }

  private async showVehicles(vehicles: Vehicle[], selectedIds?: string[]): Promise<void> {
    const tick = this.visit;
    const toggles: VehicleToggle[] = [];
    for (const vehicle of vehicles) {
      const current = await this.checkedPlace(vehicle.currentPlaceId);
      const goalPlaceLoaded = await this.checkedPlace(vehicle.goalPlaceId);
      const toggle: VehicleToggle = {
        vehicleId: vehicle.vehicleId,
        kind: vehicle.kind,
        currentPlaceId: current?.placeId ?? '',
        goalPlaceId: goalPlaceLoaded?.placeId ?? '',
        usable: selectedIds ? selectedIds.includes(vehicle.vehicleId) : vehicle.usableThisTrip,
        currentLabel: current === null ? '当前位置未知' : this.displayPlace(current),
        goalLabel: goalPlaceLoaded === null ? '归处未知' : this.displayPlace(goalPlaceLoaded)
      };
      toggles.push(toggle);
    }
    if (tick === this.visit) this.vehicles = toggles;
  }

  /** 本次每车编辑 → 草稿车辆（不含长期档案）。 */
  private toVehicles(): Vehicle[] {
    const out: Vehicle[] = [];
    for (const toggle of this.vehicles) {
      const vehicle: Vehicle = {
        vehicleId: toggle.vehicleId,
        kind: toggle.kind,
        currentPlaceId: toggle.currentPlaceId,
        goalPlaceId: toggle.goalPlaceId,
        usableThisTrip: toggle.usable
      };
      out.push(vehicle);
    }
    return out;
  }

  private pickErrand(): void {
    pickerBroker.open({ title: '选择办事地点', role: 'errand', currentPlaceId: this.errand?.placeId,
      tripPlaces: this.tripPlaces(false),
      recoveryRevision: this.recovering ? this.sourceRevision : undefined }, (place: Place) => {
      this.errand = place;
      if (!this.recovering) AppStorage.setOrCreate('pendingErrandId', place.placeId);
      this.rebuild();
    });
  }

  private async loadChoices(tick: number): Promise<void> {
    const result = await tripService.loadProfile();
    if (tick !== this.visit) return;
    this.profile = result.ok ? result.data : null;
    const profile = this.profile;
    const ids: string[] = [];
    if (profile) {
      if (profile.homePlaceId) ids.push(profile.homePlaceId);
      if (profile.workPlaceId) ids.push(profile.workPlaceId);
      ids.push(...profile.knownParkingPlaceIds);
      for (const v of profile.vehicles) ids.push(v.goalPlaceId);
    }
    for (const v of this.vehicles) ids.push(v.currentPlaceId, v.goalPlaceId);
    const places: Place[] = [];
    for (const id of new Set<string>(ids)) {
      if (!id) continue;
      const place = await this.checkedPlace(id);
      if (tick !== this.visit) return;
      if (place?.coord && place.coord.system === 'GCJ02') places.push(place);
    }
    this.commonPlaces = places;
  }

  // One button per ID. Keep all roles for the detail and spoken text even if
  // e.g. the personal destination also happens to be a car's default location.
  private vehicleRoles(id: string): string[] {
    const roles: string[] = [];
    if (!id) return roles;
    if (this.origin?.placeId === id) roles.push('起点');
    if (!this.alreadyDone && this.errand?.placeId === id) roles.push('办事点');
    if (this.goal?.placeId === id) roles.push('终点');
    if (this.profile?.homePlaceId === id) roles.push('家');
    if (this.profile?.workPlaceId === id) roles.push('公司');
    const defaults = this.profile?.vehicles.filter(v => v.goalPlaceId === id) ?? [];
    if (defaults.length > 1) roles.push('两车默认点');
    else if (defaults.length) roles.push(vehicleKindLabel(defaults[0].kind) + '默认点');
    return roles;
  }

  private vehicleChoices(): PlaceOption[] {
    const options: PlaceOption[] = [];
    const add = (place: Place | null): void => {
      if (!place?.placeId || !place.coord || options.some(o => o.place.placeId === place.placeId)) return;
      const name = this.displayPlace(place);
      const role = this.vehicleRoles(place.placeId)[0];
      options.push({ place, name, label: role || name, hint: '', ambiguous: false });
    };
    add(this.origin);
    if (!this.alreadyDone) add(this.errand);
    add(this.goal);
    for (const place of this.commonPlaces) add(place);
    for (const option of options) {
      if (options.some(o => o !== option && samePlaceText(o.label, option.label))) {
        option.hint = placeAddressHint(option.place);
      }
    }
    for (const option of options) {
      option.ambiguous = options.some(o => o !== option && samePlaceText(o.label, option.label) &&
        samePlaceText(o.hint, option.hint));
    }
    return options;
  }

  private goalPosition(v: VehicleToggle): string {
    if (!v.goalPlaceId) return '选择最终停车地点';
    return v.goalLabel + (v.currentPlaceId === v.goalPlaceId ? '（可不动）' : '');
  }

  private positionField(v: VehicleToggle): string {
    if (!v.currentPlaceId) return '现在停在哪？';
    return (this.recovering ? '当前车位  ' : '本次车位  ') + this.currentPosition(v);
  }

  private vehicleHint(id: string, spoken: boolean = false, compactCurrent: boolean = false): string {
    if (!id) return '';
    const point = this.commonPlaces.find(p => p.placeId === id) ??
      [this.origin, this.errand, this.goal].find(p => p?.placeId === id);
    const roles = this.vehicleRoles(id);
    if (!point) return roles.join(' · ');
    // The fixed header already carries the full address of personal endpoints.
    // Keep it with the vehicle when the address distinguishes two entrances.
    const personal = this.origin?.placeId === id || this.goal?.placeId === id ||
      (!this.alreadyDone && this.errand?.placeId === id);
    const duplicate = this.commonPlaces.some(p => p.placeId !== id && samePlaceText(this.displayPlace(p), this.displayPlace(point)));
    const hint = spoken || roles.length === 0 ? this.fieldHint(point) :
      (personal && !duplicate ? '' : placeAddressHint(point));
    if (!roles.length && this.profile?.knownParkingPlaceIds.includes(id)) roles.push('常停点');
    const goal = this.goal;
    let distinction = '';
    if (goal && goal.placeId !== id && samePlaceText(this.displayPlace(goal), this.displayPlace(point))) {
      const a = goal.coord?.capturedAtMs;
      const b = point.coord?.capturedAtMs;
      distinction = a && b && a !== b ? '与终点分开定位' : '与终点分开选定';
    }
    if (hint && !roles.includes(hint)) roles.push(hint);
    if (!distinction && compactCurrent && !this.recovering && personal && roles.length === 1) return '';
    const caption = roles.join(' · ');
    if (!distinction) return caption;
    return caption ? caption + (spoken ? '，' : '\n') + distinction : distinction;
  }

  private currentPosition(v: VehicleToggle): string {
    return v.currentPlaceId ? v.currentLabel : '请选择现在的位置';
  }

  private spokenPosition(v: VehicleToggle, current: boolean): string {
    const title = current ? this.positionField(v) : '最后停到 ' + this.goalPosition(v);
    const detail = this.vehicleHint(current ? v.currentPlaceId : v.goalPlaceId, true);
    return title + (detail ? '，' + detail : '');
  }

  private spokenChoice(v: VehicleToggle, option: PlaceOption): string {
    const selected = v.currentPlaceId === option.place.placeId;
    const roles = this.vehicleRoles(option.place.placeId);
    if (!roles.length && this.profile?.knownParkingPlaceIds.includes(option.place.placeId)) roles.push('常停点');
    const name = placeDescription(option.place);
    return (selected ? '已选，' : '') + vehicleKindLabel(v.kind) + (this.recovering ? '当前车位，' : '本次车位，') +
      (roles.length ? roles.join('，') + '，' : '') + name +
      (option.ambiguous ? '，同名地点，请点车位重新搜索' : '');
  }

  private setVehiclePlace(vehicleId: string, place: Place, current: boolean): void {
    const previous = this.vehicles.find(v => v.vehicleId === vehicleId);
    if (previous && (current ? previous.currentPlaceId : previous.goalPlaceId) !== place.placeId) {
      if (current) {
        pilotMetrics.record('vehicle_position_changed', place.placeId === this.origin?.placeId ? 'origin' :
          place.placeId === this.errand?.placeId ? 'errand' : place.placeId === this.goal?.placeId ? 'goal' : 'other');
      } else {
        const fixed = this.profile?.vehicles.find(v => v.vehicleId === vehicleId)?.goalPlaceId;
        pilotMetrics.record('vehicle_goal_changed', fixed === place.placeId ? 'default' : 'custom');
      }
    }
    this.vehicles = this.vehicles.map((v: VehicleToggle): VehicleToggle => {
      if (v.vehicleId !== vehicleId) return v;
      const next: VehicleToggle = {
        vehicleId: v.vehicleId, kind: v.kind, usable: v.usable,
        currentPlaceId: current ? place.placeId : v.currentPlaceId,
        currentLabel: current ? this.displayPlace(place) : v.currentLabel,
        goalPlaceId: current ? v.goalPlaceId : place.placeId,
        goalLabel: current ? v.goalLabel : this.displayPlace(place)
      };
      return next;
    });
    this.errorText = '';
  }

  private async chooseVehiclePlace(vehicleId: string, option: PlaceOption): Promise<void> {
    const vehicle = this.vehicles.find(v => v.vehicleId === vehicleId && v.usable);
    if (!vehicle || !this.ready || this.busy || option.ambiguous ||
      vehicle.currentPlaceId === option.place.placeId) return;
    const tick = this.visit;
    this.busy = true;
    try {
      await recovery.guard();
      const place = await this.checkedPlace(option.place.placeId);
      if (tick !== this.visit) return;
      if (!place || !place.coord || (place.expiresAtMs !== undefined && Date.now() >= place.expiresAtMs)) {
        this.errorText = '这个地点已不可用，请选其他位置。';
        return;
      }
      this.setVehiclePlace(vehicleId, place, true);
      await this.rebuild();
    } catch (_) {
      if (tick === this.visit) this.errorText = '暂时没能更新这辆车的位置，请重试或选择其他位置。';
    } finally {
      if (tick === this.visit) this.busy = false;
    }
  }

  private pickVehiclePlace(v: VehicleToggle, current: boolean): void {
    const title = vehicleKindLabel(v.kind) + (current ? '现在在哪？' : '最后停在哪？');
    pickerBroker.open({ title, role: current ? 'vehicleAccess' : 'vehicleHome',
      currentPlaceId: current ? v.currentPlaceId : v.goalPlaceId, tripPlaces: this.tripPlaces(false),
      vehicleRoute: this.routeRoles(),
      recoveryRevision: this.recovering ? this.sourceRevision : undefined }, (place: Place) => {
      this.setVehiclePlace(v.vehicleId, place, current);
    });
  }

  private routeRoles(): TripPlaceChoice[] {
    const roles: TripPlaceChoice[] = [{ id: this.origin?.placeId ?? '', label: '起点' }];
    if (!this.alreadyDone) roles.push({ id: this.errand?.placeId ?? '', label: '办事' });
    roles.push({ id: this.goal?.placeId ?? '', label: '终点' });
    return roles;
  }

  private originText(): string {
    if (this.origin) return this.displayPlace(this.origin);
    return this.locatingOrigin ? '正在定位…' : '选择起点';
  }

  private originHint(): string {
    return this.origin ? this.originFallback || this.fieldHint(this.origin) : '';
  }

  private shortRoute(): string {
    const name = (place: Place | null): string => place ? this.displayPlace(place) : '待选';
    return '起点 ' + this.originText() + (this.alreadyDone ? '' : '  ·  办事 ' + name(this.errand)) +
      '  ·  终点 ' + name(this.goal);
  }

  private tripPlaces(pickingOrigin: boolean): TripPlaceChoice[] {
    const result: TripPlaceChoice[] = [];
    const add = (id: string | undefined, label: string): void => {
      if (id && !result.some(o => o.id === id)) result.push({ id, label });
    };
    if (pickingOrigin) {
      for (const v of this.vehicles) {
        if (!v.usable || !v.currentPlaceId) continue;
        const same = result.find(o => o.id === v.currentPlaceId);
        if (same) same.label = '我从两辆车旁出发';
        else add(v.currentPlaceId, '我从' + vehicleKindLabel(v.kind) + '旁出发');
      }
    }
    add(this.origin?.placeId, '我的起点');
    if (!this.alreadyDone) add(this.errand?.placeId, '办事地点');
    add(this.goal?.placeId, '我的终点');
    for (const v of this.vehicles) {
      if (!v.usable) continue;
      add(v.currentPlaceId, vehicleKindLabel(v.kind) + '本次车位');
      add(v.goalPlaceId, vehicleKindLabel(v.kind) + '最后停到');
    }
    return result;
  }

  private pickOrigin(): void {
    this.stopOriginLookup();
    pickerBroker.open({ title: '我从哪里出发？', role: 'vehicleAccess', currentPlaceId: this.origin?.placeId,
      tripPlaces: this.tripPlaces(true),
      recoveryRevision: this.recovering ? this.sourceRevision : undefined }, (place: Place) => {
      if (this.origin?.placeId !== place.placeId) {
        pilotMetrics.record('origin_changed', this.autoOrigin ? 'afterAuto' : 'manual');
        this.autoOrigin = false;
      }
      this.origin = place;
      this.originFallback = '';
      this.rebuild();
    });
  }

  private pickCustomGoal(): void {
    pickerBroker.open({ title: '我的终点在哪？', role: 'personGoal', currentPlaceId: this.goal?.placeId,
      tripPlaces: this.tripPlaces(false),
      recoveryRevision: this.recovering ? this.sourceRevision : undefined }, (place: Place) => {
      if (this.goal?.placeId !== place.placeId) {
        pilotMetrics.record('destination_changed', place.placeId === this.profile?.homePlaceId ||
          place.placeId === this.profile?.workPlaceId ? 'default' : 'manual');
      }
      this.goal = place;
      this.goalKind = 'custom';
      this.rebuild();
    });
  }

  private goalChoices(): PlaceOption[] {
    if (this.goal) return [];
    const options = this.vehicleChoices();
    const result: PlaceOption[] = [];
    for (const v of this.vehicles) {
      if (!v.usable || result.some(o => o.place.placeId === v.goalPlaceId)) continue;
      const option = options.find(o => o.place.placeId === v.goalPlaceId);
      if (!option || !option.place.coord) continue;
      const duplicate = options.some(o => o.place.placeId !== v.goalPlaceId && samePlaceText(o.name, option.name));
      const label = '我的终点也选' + option.name +
        (duplicate ? '（' + vehicleKindLabel(v.kind) + '最后停的地方）' : '');
      result.push({ place: option.place, name: option.name, label, hint: '', ambiguous: false });
    }
    return result;
  }

  private shortcutPoint(role: 'home' | 'work'): Place | null {
    const id = role === 'home' ? this.profile?.homePlaceId : this.profile?.workPlaceId;
    return this.commonPlaces.find(p => p.placeId === id) ?? null;
  }

  private shortcutLabel(role: 'home' | 'work'): string {
    const label = role === 'home' ? '家' : '公司';
    const point = this.shortcutPoint(role);
    if (!point) return '设置' + label;
    const other = this.shortcutPoint(role === 'home' ? 'work' : 'home');
    const hint = other && point.placeId !== other.placeId && this.displayPlace(point) === this.displayPlace(other) ? placeAddressHint(point) : '';
    return (this.goal?.placeId === point.placeId ? '✓ ' : '') + label + (hint ? ' · ' + hint : '');
  }

  private shortcut(role: 'home' | 'work'): void {
    if (!this.ready || this.busy) return;
    const point = this.shortcutPoint(role);
    if (point) { this.choosePersonGoal(point.placeId, role); return; }
    pickerBroker.open({ title: '选择终点', role: 'personGoal', setupShortcut: role, tripPlaces: this.tripPlaces(false),
      recoveryRevision: this.recovering ? this.sourceRevision : undefined }, (place: Place) => {
      if (this.goal?.placeId !== place.placeId) {
        pilotMetrics.record('destination_changed', place.placeId === this.profile?.homePlaceId ||
          place.placeId === this.profile?.workPlaceId ? 'default' : 'manual');
      }
      this.goal = place;
      this.goalKind = 'custom';
    });
  }

  private async choosePersonGoal(id: string, role?: 'home' | 'work'): Promise<void> {
    if (!this.ready || this.busy) return;
    if (role ? this.shortcutPoint(role)?.placeId !== id : this.goal || !this.vehicles.some(v => v.usable && v.goalPlaceId === id)) return;
    const tick = this.visit;
    this.busy = true;
    this.errorText = '';
    try {
      await recovery.guard();
      const place = await this.checkedPlace(id);
      if (tick !== this.visit) return;
      if (!place?.coord || (place.expiresAtMs !== undefined && Date.now() >= place.expiresAtMs)) {
        this.errorText = '这个地点已不可用，请重新选择终点。';
        return;
      }
      if (this.goal?.placeId !== place.placeId) {
        pilotMetrics.record('destination_changed', place.placeId === this.profile?.homePlaceId ||
          place.placeId === this.profile?.workPlaceId ? 'default' : 'manual');
      }
      this.goal = place;
      this.goalKind = 'custom';
      await this.rebuild();
    } catch (_) {
      if (tick === this.visit) this.errorText = '未能设置终点，请重新选择。';
    } finally {
      if (tick === this.visit) this.busy = false;
    }
  }

  private missingLabel(): string {
    if (!this.origin) return this.locatingOrigin ? '手动选择起点' : '选择我的起点';
    if (!this.alreadyDone && !this.errand) return '选择办事地点';
    if (!this.goal) return '选择我的终点';
    const v = this.vehicles.find(item => item.usable && (!item.currentPlaceId || !item.goalPlaceId));
    return v ? '选择' + vehicleKindLabel(v.kind) + (v.currentPlaceId ? '最后停在哪' : '现在的位置') : '';
  }

  private fillMissing(): void {
    if (!this.ready || this.busy) return;
    if (!this.origin) { this.pickOrigin(); return; }
    if (!this.alreadyDone && !this.errand) { this.pickErrand(); return; }
    if (!this.goal) { this.pickCustomGoal(); return; }
    const v = this.vehicles.find(item => item.usable && (!item.currentPlaceId || !item.goalPlaceId));
    if (v) this.pickVehiclePlace(v, !v.currentPlaceId);
  }

  private toggleVehicle(vehicleId: string, usable: boolean): void {
    if (this.busy || this.moving.length) return;
    const item = this.vehicles.find(v => v.vehicleId === vehicleId);
    if (!item || item.usable === usable) return;
    pilotMetrics.record('vehicle_toggle', (item.kind === 'car' ? 'car.' : 'bike.') + (usable ? 'on' : 'off'));
    this.vehicles = this.withSelection([vehicleId], usable);
    this.rebuild();
  }

  private withSelection(ids: string[], usable: boolean): VehicleToggle[] {
    const next: VehicleToggle[] = [];
    for (const v of this.vehicles) {
      const copy: VehicleToggle = {
        vehicleId: v.vehicleId,
        kind: v.kind,
        currentPlaceId: v.currentPlaceId,
        goalPlaceId: v.goalPlaceId,
        usable: ids.includes(v.vehicleId) ? usable : v.usable,
        currentLabel: v.currentLabel,
        goalLabel: v.goalLabel
      };
      next.push(copy);
    }
    return next;
  }

  private closeMoves(): void {
    this.moving = [];
    this.omitted = [];
  }

  onBackPress(): boolean {
    if (!this.moving.length) { this.countWaitExit(); return false; }
    this.closeMoves();
    return true;
  }

  private toggleMove(id: string, on: boolean = this.omitted.includes(id)): void {
    if (this.busy || !this.moving.some(v => v.vehicleId === id)) return;
    if (on !== this.omitted.includes(id)) return;
    this.omitted = on ? this.omitted.filter(item => item !== id) : this.omitted.concat([id]);
  }

  // Use the same identity and 8 m tolerance as the planner. Two map labels
  // can describe one spot, and equal labels can refer to distinct entrances.
  private async movesToReview(): Promise<VehicleToggle[]> {
    const active = this.vehicles.filter(v => v.usable);
    if (active.length < 2) return [];
    const moving: VehicleToggle[] = [];
    for (const v of active) {
      if (v.currentPlaceId === v.goalPlaceId) continue;
      const from = await this.checkedPlace(v.currentPlaceId);
      const to = await this.checkedPlace(v.goalPlaceId);
      if (!from?.coord || !to?.coord || from.coord.system !== 'GCJ02' || to.coord.system !== 'GCJ02') {
        throw new Error('车位已失效，请重新选择。');
      }
      if (!samePlace({ id: from.placeId, name: from.label, lat: from.coord.lat, lng: from.coord.lng, system: 'GCJ02' },
        { id: to.placeId, name: to.label, lat: to.coord.lat, lng: to.coord.lng, system: 'GCJ02' })) moving.push(v);
    }
    return moving;
  }

  private async acceptMoves(): Promise<void> {
    if (!this.ready || this.busy || this.moving.length < 2 || this.omitted.length >= this.moving.length) return;
    const excluded = this.omitted.slice();
    pilotMetrics.record('multi_vehicle_confirm', excluded.length ? 'one' : 'both');
    this.closeMoves();
    // The normal form owns the draft. Recovery still owns all its old cars
    // until a replacement plan is explicitly started.
    if (!this.recovering && excluded.length) this.vehicles = this.withSelection(excluded, false);
    await this.confirm(excluded);
  }

  private countWaitExit(): void {
    if (!this.planningText || !this.waitingSince) return;
    pilotMetrics.record('plan_wait_exit', (this.firstReady ? 'ready.' : 'waiting.') + elapsedBucket(this.waitingSince));
    this.waitingSince = 0;
  }

  private stopPlanningWait(): void {
    this.countWaitExit();
    this.visit++; this.stopWaiting?.(); this.stopWaiting = null;
    this.cancelWait?.(); this.cancelWait = null;
    this.planningText = ''; this.busy = false;
  }

  private async confirm(reviewed?: string[]): Promise<void> {
    if (this.busy || !this.ready || this.moving.length) return;
    const visit = this.visit;
    this.errorText = '';
    this.planningIssue = '';
    this.firstReady = false;
    if (!this.origin || !this.goal || (!this.alreadyDone && !this.errand)) {
      pilotMetrics.record('confirm_blocked', 'place');
      this.errorText = '请先补齐出发处、终点和仍需前往的办事点。'; return;
    }
    if (!this.recovering && this.activeCount() === 0) {
      pilotMetrics.record('confirm_blocked', 'vehicle');
      this.errorText = '本次至少要确认一辆车'; return;
    }
    const incomplete = this.vehicles.find(v => v.usable && (!v.currentPlaceId || !v.goalPlaceId));
    if (incomplete) {
      pilotMetrics.record('confirm_blocked', 'vehicle');
      this.errorText = '请补齐' + vehicleKindLabel(incomplete.kind) + '的实际位置和归处。'; return;
    }
    this.busy = true;
    try {
      const allowed = await verifyPage();
      if (visit !== this.visit) return;
      if (!allowed) { pilotMetrics.record('confirm_blocked', 'permission'); this.errorText = '查新路线需要联网许可。可返回查看本机记录。'; return; }
      if (reviewed === undefined) {
        const moving = await this.movesToReview();
        if (visit !== this.visit) return;
        if (moving.length >= 2) {
          this.moving = moving;
          pilotMetrics.record('multi_vehicle_dialog', 'two');
          return;
        }
      }
      const count = this.activeCount() - (this.recovering ? reviewed?.length ?? 0 : 0);
      const bucket = count === 0 ? 'none' : count === 1 ? 'one' : reviewed !== undefined ? 'twoMoveBoth' : 'twoOther';
      this.waitingSince = Date.now();
      pilotDiagnostic.clear();
      this.planningText = '正在核对行程…';
      let tripId = '';
      const progress = (stage: string, elapsedSec?: number): void => {
        if (this.visit === visit) this.planningText = stageText(stage, elapsedSec);
      };
      let available: SavedJourneyV2;
      if (this.recovering) {
        const vehicles = this.toVehicles();
        for (const v of vehicles) v.usableThisTrip = !reviewed?.includes(v.vehicleId);
        const input: RemainingInput = { originId: this.origin.placeId, personGoalId: this.goal.placeId,
          errandId: this.alreadyDone ? undefined : this.errand?.placeId, vehicles };
        pilotMetrics.record('confirm_submit', bucket);
        const pending = journeyServiceV2.planRemaining(this.sourceRevision, input, progress);
        this.cancelWait = journeyServiceV2.cancelWaitFor(progress);
        available = await pending;
        tripId = available.tripId;
      } else {
        await this.rebuild();
        if (visit !== this.visit) return;
        if (!this.draftId || this.errorText) { pilotMetrics.record('confirm_blocked', 'other'); return; }
        this.busy = true;
        const confirmed = await tripService.confirmTrip(this.draftId, { vehicles: this.toVehicles() });
        if (visit !== this.visit) return;
        if (!confirmed.ok) { pilotMetrics.record('confirm_blocked', 'other'); this.errorText = errorOf(confirmed).message; return; }
        tripId = confirmed.data.tripId;
        pilotMetrics.record('confirm_submit', bucket);
        const early = new Promise<SavedJourneyV2>(resolve => {
          this.stopWaiting = journeyServiceV2.subscribePlanning((state: JourneyPlanningState) => {
            if (state.tripId === tripId && state.phase === 'early' && state.saved !== null) {
              if (visit === this.visit) this.firstReady = true;
              resolve(state.saved);
            }
          });
        });
        const pending = journeyServiceV2.planTrip(tripId, progress);
        this.cancelWait = journeyServiceV2.cancelWaitFor(progress);
        available = await Promise.race([early, pending]);
      }
      if (visit !== this.visit) return;
      await recovery.guard();
      if (visit !== this.visit) return;
      this.firstReady = available.journey.presentations.some(view => view.canStart);
      const state = journeyServiceV2.planningState();
      if (!this.recovering && (state?.tripId !== tripId || state.saved?.calculationId !== available.calculationId)) {
        this.errorText = '本次条件已变化，请重新核对。'; return;
      }
      AppStorage.setOrCreate('activeTripId', tripId);
      await router.pushUrl({ url: 'pages/JourneyPlanPage', params: {
        planningTripId: tripId, planningRunId: state?.runId ?? 0
      } });
    } catch (error) {
      if (this.visit === visit) {
        if (!this.planningText) pilotMetrics.record('confirm_blocked', 'other');
        if (!pilotDiagnostic.summary('planning')) pilotDiagnostic.capture('planning', 'other');
        this.planningIssue = pilotDiagnostic.summary('planning');
        this.errorText = '未能生成方案。可重试或返回核对。' + (error as Error).message;
      }
    } finally {
      if (this.visit === visit) {
        this.stopWaiting?.(); this.stopWaiting = null;
        this.cancelWait = null;
        this.planningText = ''; this.busy = false;
      }
    }
  }

  private activeCount(): number {
    return this.vehicles.filter((v: VehicleToggle) => v.usable).length;
  }

  @Builder
  quickChoice(v: VehicleToggle, option: PlaceOption) {
    Button({ type: ButtonType.Normal }) {
      Column({ space: 2 }) {
        Text((v.currentPlaceId === option.place.placeId ? '✓' : '') + option.label)
          .fontSize(15).lineHeight(22).fontWeight(FontWeight.Medium)
          .fontColor(option.ambiguous ? TripStyle.muted : v.currentPlaceId === option.place.placeId ? TripStyle.accent : TripStyle.ink)
        if (option.hint) {
          Text(option.hint).fontSize(14).lineHeight(20).fontColor(TripStyle.muted)
        }
      }
    }.constraintSize({ minHeight: 44, minWidth: 44, maxWidth: '96%' }).padding({ left: 4, right: 4, top: 8, bottom: 8 })
      .backgroundColor(v.currentPlaceId === option.place.placeId ? TripStyle.soft : TripStyle.surface)
      .border({ width: 1, color: v.currentPlaceId === option.place.placeId ? TripStyle.accent : TripStyle.line })
      .borderRadius(12).margin({ right: 3, bottom: 0 }).enabled(!option.ambiguous && !this.busy)
      .accessibilityText(this.spokenChoice(v, option))
      .onClick(() => this.chooseVehiclePlace(v.vehicleId, option))
  }

  @Builder
  vehicleSwitch(v: VehicleToggle, review: boolean) {
    Column() {
      Toggle({ type: ToggleType.Switch, isOn: review ? !this.omitted.includes(v.vehicleId) : v.usable })
        .selectedColor(TripStyle.accent).enabled(!this.busy)
        .accessibilityText(vehicleKindLabel(v.kind) + '纳入规划')
        .onChange((on: boolean) => {
          if (review) this.toggleMove(v.vehicleId, on);
          else this.toggleVehicle(v.vehicleId, on);
        })
      Text((review ? !this.omitted.includes(v.vehicleId) : v.usable) ? '纳入规划' : '本次不用')
        .fontSize(14).lineHeight(20).fontColor(TripStyle.muted)
    }.constraintSize({ minHeight: 44 })
  }

  @Builder
  vehicleSection(v: VehicleToggle) {
    Column() {
      Row({ space: 6 }) {
        if (v.usable) {
          Button({ type: ButtonType.Normal }) {
            Column({ space: 2 }) {
              Row({ space: 7 }) {
                TripIcon({ name: v.kind === 'car' ? 'car' : 'bike', edge: 21 })
                Text(vehicleKindLabel(v.kind)).fontSize(18).fontWeight(FontWeight.Bold).fontColor(TripStyle.ink)
              }.width('100%').justifyContent(FlexAlign.Start)
              Row({ space: 6 }) {
                Text(this.positionField(v)).fontSize(16).lineHeight(23)
                  .fontColor(v.currentPlaceId ? TripStyle.accent : TripStyle.warning).flexShrink(1)
                TripIcon({ name: 'next', edge: 17 })
              }.width('100%').justifyContent(FlexAlign.Start)
              if (this.vehicleHint(v.currentPlaceId, false, true)) {
                Text(this.vehicleHint(v.currentPlaceId, false, true)).fontSize(14).lineHeight(20).fontColor(TripStyle.muted).width('100%')
              }
            }.width('100%')
          }.layoutWeight(1).constraintSize({ minHeight: 52 }).padding({ top: 4, bottom: 4 }).backgroundColor(TripStyle.surface)
            .accessibilityText(vehicleKindLabel(v.kind) + '，' + this.spokenPosition(v, true) + '，点按选择其他位置')
            .onClick(() => this.pickVehiclePlace(v, true))
        } else {
          Text(vehicleKindLabel(v.kind)).fontSize(18).fontWeight(FontWeight.Bold).fontColor(TripStyle.muted).layoutWeight(1)
        }
        if (!this.recovering) {
          this.vehicleSwitch(v, false)
        }
      }.width('100%').constraintSize({ minHeight: 44 })
      if (v.usable) {
        if (this.recovering && this.vehiclesWithNotes.includes(v.vehicleId)) {
          Text('改车位会保留备注。已取车请返回确认。')
            .fontSize(14).lineHeight(21).fontColor(TripStyle.warning).width('100%')
        }
        Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
          ForEach(this.vehicleChoices(), (option: PlaceOption) => {
            this.quickChoice(v, option)
          }, (option: PlaceOption) => option.place.placeId + '/' + option.label + '/' + option.hint + '/' + v.currentPlaceId)
        }.width('100%')
        if (this.vehicleChoices().some(o => o.ambiguous)) {
          Text(this.online ? '同名难区分，点车位搜索地址。' : '同名难区分，点车位核对原选地点。')
            .fontSize(14).lineHeight(21).fontColor(TripStyle.warning).width('100%')
        }
        TripPlaceField({ label: '最后停到', value: this.goalPosition(v), hint: this.vehicleHint(v.goalPlaceId),
          spoken: vehicleKindLabel(v.kind) + '，' + this.spokenPosition(v, false) + '，点按更改',
          action: () => this.pickVehiclePlace(v, false) })
      }
    }.width('100%').padding({ left: 12, right: 12, top: 0, bottom: 0 })
      .backgroundColor(TripStyle.surface).borderRadius(16)
  }

  @Builder
  personSection() {
    Column() {
      TripPlaceField({ label: '我的起点', value: this.originText(), hint: this.originHint(), action: () => this.pickOrigin() })
      if (!this.alreadyDone) {
        Divider().color(TripStyle.line)
        TripPlaceField({ label: '办事地点', value: this.errand ? this.displayPlace(this.errand) : '选择办事地点',
          hint: this.errand ? this.fieldHint(this.errand) : '', action: () => this.pickErrand() })
      }
      Divider().color(TripStyle.line)
      TripPlaceField({ label: '我的终点', value: this.goal ? this.displayPlace(this.goal) : '选择终点',
        hint: this.goal ? this.fieldHint(this.goal) : '', action: () => this.pickCustomGoal() })
    }.width('100%').padding({ left: 12, right: 12 }).backgroundColor(TripStyle.panel).borderRadius(12)
  }

  @Builder
  goalShortcuts() {
    Column() {
      if (!this.goal) {
        ForEach(this.goalChoices(), (choice: PlaceOption) => {
          TripButton({ label: choice.label, kind: 'secondary', available: !this.busy,
            action: () => this.choosePersonGoal(choice.place.placeId) }).margin({ bottom: 10 })
        }, (choice: PlaceOption) => choice.place.placeId + '/' + choice.label)
      }
      if (this.shortcutPoint('home') || this.shortcutPoint('work')) {
        Row({ space: 8 }) {
          Text('终点选').fontSize(15).fontColor(TripStyle.muted)
          if (this.shortcutPoint('home')) {
            TripLink({ label: this.shortcutLabel('home'), icon: 'home', spoken: '我的终点，' + this.shortcutLabel('home'),
              available: !this.busy, action: () => this.shortcut('home') }).layoutWeight(1)
          }
          if (this.shortcutPoint('work')) {
            TripLink({ label: this.shortcutLabel('work'), icon: 'work', spoken: '我的终点，' + this.shortcutLabel('work'),
              available: !this.busy, action: () => this.shortcut('work') }).layoutWeight(1)
          }
        }.width('100%')
      }
    }.width('100%').padding({ left: 12, right: 12 })
  }

  @Builder
  moveOption(v: VehicleToggle) {
    Row({ space: 8 }) {
      Column({ space: 3 }) {
        Row({ space: 7 }) {
          TripIcon({ name: v.kind === 'car' ? 'car' : 'bike', edge: 21 })
          Text(vehicleKindLabel(v.kind)).fontSize(18).fontWeight(FontWeight.Bold).fontColor(TripStyle.ink)
        }.width('100%').justifyContent(FlexAlign.Start)
        Text(this.positionField(v)).fontSize(15).lineHeight(22).fontColor(TripStyle.ink).width('100%')
        if (this.vehicleHint(v.currentPlaceId)) {
          Text(this.vehicleHint(v.currentPlaceId)).fontSize(14).lineHeight(20).fontColor(TripStyle.muted).width('100%')
        }
        if (!this.omitted.includes(v.vehicleId)) {
          Text('最后停到  ' + this.goalPosition(v)).fontSize(15).lineHeight(22).fontColor(TripStyle.ink).width('100%')
          if (this.vehicleHint(v.goalPlaceId)) {
            Text(this.vehicleHint(v.goalPlaceId)).fontSize(14).lineHeight(20).fontColor(TripStyle.muted).width('100%')
          }
        }
      }.layoutWeight(1).onClick(() => this.toggleMove(v.vehicleId))
        .accessibilityGroup(true).accessibilityText(vehicleKindLabel(v.kind) + '，' + this.spokenPosition(v, true) +
          (this.omitted.includes(v.vehicleId) ? '，本次不用' : '，' + this.spokenPosition(v, false)))
      this.vehicleSwitch(v, true)
    }.width('100%').padding({ left: 12, right: 12, top: 8, bottom: 8 }).borderRadius(12)
      .backgroundColor(this.omitted.includes(v.vehicleId) ? TripStyle.bg : TripStyle.soft)
  }

  @Builder
  moveDialog() {
    Stack() {
      Column().width('100%').height('100%').backgroundColor('#660C211F').onClick(() => this.closeMoves())
      Column({ space: 12 }) {
        Text('这' + this.moving.length.toString() + '辆车都要挪吗？')
          .fontSize(21).fontWeight(FontWeight.Bold).fontColor(TripStyle.ink).width('100%')
        Scroll() {
          Column({ space: 10 }) {
            if (this.recovering) {
              Text('开始新方案后，将清除未选车辆的停车位置和备注。')
                .fontSize(15).lineHeight(22).fontColor(TripStyle.muted).width('100%')
            }
            ForEach(this.moving, (v: VehicleToggle) => {
              this.moveOption(v)
            }, (v: VehicleToggle) => v.vehicleId)
          }.width('100%')
        }.width('100%').layoutWeight(1).align(Alignment.Top)
        if (this.omitted.length === this.moving.length) {
          Text('至少保留一辆需要移动的车').fontSize(14).fontColor(TripStyle.warning).width('100%')
        }
        Row({ space: 10 }) {
          TripButton({ label: '取消', kind: 'secondary', action: () => this.closeMoves() }).layoutWeight(2)
          TripButton({ label: '确认计算', available: this.omitted.length < this.moving.length && !this.busy,
            action: () => this.acceptMoves() }).layoutWeight(3)
        }.width('100%')
      }.width('92%').height('94%').constraintSize({ maxWidth: 440, maxHeight: 438 +
          (this.recovering ? 54 : 0) + (this.moving.length > 2 ? 84 : 0) +
          (this.omitted.length === this.moving.length ? 30 : 0) })
        .padding(18).borderRadius(20).backgroundColor(TripStyle.surface)
    }.width('100%').height('100%')
  }

  @Builder
  form() {
    Column({ space: 8 }) {
      TripHeader({ title: this.recovering ? '核对剩下的路' : '确认这趟行程', back: () => { this.countWaitExit(); router.back(); } })
      if (this.ready && this.shortForm) {
        TripRouteSummary({ text: this.shortRoute() })
      } else if (this.ready) {
        // A long address can scroll within the header, independently of the vehicles.
        Scroll() {
          this.personSection()
        }.width('100%').constraintSize({ maxHeight: '42%' }).align(Alignment.Top).enabled(!this.busy)
      }
      Scroll() {
        Column({ space: 8 }) {
          if (this.errorText && this.planningIssue) {
            FeedbackPanel({ source: 'planning', stage: 'planning', preview: this.planningIssue })
          }
          if (!this.ready && this.errorText) {
            TripButton({ label: '重新读取', kind: 'secondary', action: () => this.refresh() })
            TripButton({ label: '查看行程记录', kind: 'plain', action: () => openRecovery() })
          } else if (!this.ready) {
            Text('正在读取行程…').fontSize(15).fontColor(TripStyle.muted).width('100%')
          } else {
            if (this.shortForm) { this.personSection() }
            if (this.recovering) {
              TripNotice({ message: (this.alreadyDone ? '已办完，只排余程。' : '请核对人和车的位置。') +
                (this.settled ? ' ' + this.settled : '') })
            }
            if (!this.goal || this.shortcutPoint('home') || this.shortcutPoint('work')) {
              this.goalShortcuts()
            }
            ForEach(this.vehicles, (v: VehicleToggle) => {
              this.vehicleSection(v)
            }, (v: VehicleToggle) => JSON.stringify(v) + JSON.stringify(this.vehicleChoices().map(o =>
              o.place.placeId + '/' + o.label + '/' + this.vehicleHint(o.place.placeId, true))))
            if (!this.shortcutPoint('home') || !this.shortcutPoint('work')) {
              TripFold({ label: '设置常用地点', icon: 'settings', open: this.setupOpen,
                action: () => { this.setupOpen = !this.setupOpen; } })
              if (this.setupOpen) {
                Column() {
                  if (!this.shortcutPoint('home')) {
                    TripRow({ label: '设置家并用作终点', icon: 'home', action: () => this.shortcut('home') })
                  }
                  if (!this.shortcutPoint('work')) {
                    TripRow({ label: '设置公司并用作终点', icon: 'work', action: () => this.shortcut('work') })
                  }
                }.width('100%').padding({ left: 14, right: 14 }).backgroundColor(TripStyle.surface).borderRadius(12)
              }
            }
          }
        }.width('100%').enabled(!this.busy)
      }.layoutWeight(1).width('100%').align(Alignment.Top)
      if (this.errorText) {
        TripNotice({ message: this.errorText, kind: 'error' })
      } else if (this.ready && !this.recovering && this.activeCount() === 0) {
        TripNotice({ message: '至少选一辆车。已停到位的车可不动。', kind: 'warning' })
      }
      if (this.ready && !this.online) {
        TripButton({ label: '查看联网设置', action: () => router.pushUrl({ url: 'pages/PrivacyPage' }) })
      } else if (this.planningText) {
        Text(this.planningText).fontSize(15).fontColor(TripStyle.muted)
        TripButton({ label: '停止等待，修改行程', kind: 'secondary', action: () => this.stopPlanningWait() })
      } else if (this.ready && this.missingLabel()) {
        TripButton({ label: this.missingLabel(), available: !this.busy, action: () => this.fillMissing() })
      } else if (this.ready) {
        TripButton({ label: this.recovering ? '计算余程' : '比较往返方案',
          available: this.online && !this.busy && (this.recovering || this.activeCount() > 0), action: () => this.confirm() })
      }
    }.width('100%').height('100%').padding({ left: 16, right: 16, top: 8, bottom: 12 }).backgroundColor(TripStyle.bg)
      .onAreaChange((_before: Area, after: Area) => { this.shortForm = Number(after.height) < 480; })
      .enabled(this.moving.length === 0).accessibilityLevel(this.moving.length ? 'no-hide-descendants' : 'auto')
  }

  build() {
    Stack() {
      this.form()
      if (this.moving.length) { this.moveDialog() }
    }.width('100%').height('100%')
  }
}
