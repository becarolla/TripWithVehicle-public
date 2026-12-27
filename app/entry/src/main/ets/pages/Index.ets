import { pilotMetrics } from '../application/PilotMetrics';
import { openFeedback } from '../application/FeedbackService';
import { Point } from '@trip/planner-core';
import { routeLabelKey } from '../components/JourneyText';
import { TripButton, TripHeader, TripNotice, TripRow, TripStyle, TripLink, TripIcon, TripFold } from '../components/TripUI';
import { recovery } from '../application/RecoveryService';
import { routePlaceText } from '../components/PlaceNames';
import { confirmTripEnd, openRecovery } from '../components/PageAccess';
import { router } from '@kit.ArkUI';
import { tripService } from '../application/TripService';
import { ActiveJourneyV2, journeyServiceV2, JourneyPlanningState, SavedJourneyV2 } from '../application/JourneyServiceV2';
import { ActiveTrip, Profile, vehicleKindLabel, errorOf } from '../application/Contracts';
import { destinationProgressLabel } from '../components/DestinationStages';
import { needsShortcutName, placeDescription, savedPlaceLabel } from '../components/Format';
import { pickerBroker } from '../components/PlacePicker';
import { privacyService } from '../application/PrivacyService';
import { hostedSession, openAgreement } from '../application/HostedPrivacy';
import { HUAWEI_HOSTED } from '../config/PrivacyPublication';
import { RecoverySnapshot, RecoveryVehicle } from '../application/RecoveryTypes';
import { Place } from '../domain/Models';
import { TripExample } from '../components/TripExample';

interface DefaultSummary {
  kind: string;
  name: string;
}

@Entry
@Component
struct Index {
  @State privacyChoice: string = 'loading';
  @State waitingForAgreement: boolean = false;
  @State ready: boolean = false;
  @State profile: Profile | null = null;
  @State active: ActiveTrip | null = null;
  @State activeV2: ActiveJourneyV2 | null = null;
  @State recentErrand: string = '';
  @State busy: boolean = false;
  @State errorText: string = '';
  @State facts: RecoverySnapshot | null = null;
  @State needsReview: boolean = false;
  @State settingsOpen: boolean = false;
  @State vehicleDefaults: DefaultSummary[] = [];
  @State parkingNames: string[] = [];
  @State parkingExpanded: boolean = false;
  @State showExampleOffer: boolean = false;
  @State exampleOpen: boolean = false;
  @State shortcutNotice: string = '';
  @State viewport: number = 0;
  @State renewing: boolean = false;
  @State endedRevision: string = '';
  @State clearing: boolean = false;
  @State draftErrandId: string = '';
  private resumeDraftId: string = '';
  @State homeLabel: string = '';
  @State workLabel: string = '';
  @State unnamedHome: boolean = false;
  @State unnamedWork: boolean = false;
  @State historyOpen: boolean = false;
  private pickedRole: 'home' | 'work' = 'home';
  private pickedPlace: string = '';
  private shortcutBeforePick: string = '';
  private shortcutWrite: Promise<string> | null = null;
  private leaveAfterShortcut: boolean = false;
  private unwatchFacts: (() => void) | null = null;
  private deciding: boolean = false;
  private localLabels: Map<string, string> = new Map<string, string>();
  private recentTripId: string = '';
  private recentRunId: number = 0;
  private stopWatching: (() => void) | null = null;
  private visit: number = 0;

  private homeCounted: boolean = false;
  private openingFeedback: boolean = false;

  private async feedback(): Promise<void> {
    if (this.openingFeedback) return;
    this.openingFeedback = true;
    const tick = this.visit;
    try {
      const message = await openFeedback('home');
      if (tick === this.visit && message) this.errorText = message;
    } finally { this.openingFeedback = false; }
  }

  private homeReady(): void {
    if (this.leaveAfterShortcut) {
      this.leaveAfterShortcut = false;
      if (this.shortcutNotice && !this.errorText) this.leaveSettings();
    }
    if (this.profile || this.endedRevision || this.canEnd() || this.draftErrandId || this.recentErrand ||
      this.needsReview || this.errorText) this.showExampleOffer = false;
    this.ready = true;
    if (this.homeCounted) return;
    this.homeCounted = true;
    pilotMetrics.record('home_view', (this.facts?.state === 'live' ? 'active.' : 'idle.') +
      (this.hasVehicles() ? 'configured' : 'empty'));
  }

  onPageShow(): void {
    this.homeCounted = false;
    this.unwatchFacts?.();
    this.unwatchFacts = recovery.subscribe(() => this.restart());
    this.restart();
  }
  private restart(): void {
    this.exampleOpen = false;
    this.localLabels.clear();
    this.stopWatching?.();
    this.stopWatching = null;
    this.active = null; this.activeV2 = null; this.profile = null;
    this.unnamedHome = false; this.unnamedWork = false;
    this.homeLabel = ''; this.workLabel = ''; this.historyOpen = false;
    this.vehicleDefaults = []; this.parkingNames = [];
    this.facts = null;
    this.endedRevision = ''; this.clearing = false;
    this.resumeDraftId = ''; this.draftErrandId = ''; this.recentErrand = ''; this.needsReview = false; this.shortcutNotice = ''; this.errorText = '';
    this.busy = this.deciding;
    this.ready = false;
    this.privacyChoice = 'loading';
    this.visit++;
    this.waitingForAgreement = !hostedSession.ready();
    if (!this.waitingForAgreement && !this.deciding && recovery.isForeground()) this.loadHome(this.visit);
  }
  private async loadHome(visit: number): Promise<void> {
    try {
      const choice = await privacyService.state();
      const renew = choice === 'required' && await privacyService.needsRenewal();
      await recovery.guard();
      this.renewing = renew;
      if (visit !== this.visit) return;
      this.privacyChoice = choice;
      if (choice === 'required') {
        if (!renew) pilotMetrics.record('first_open','fresh');
        return;
      }
      this.watchPlanning();
      await this.refresh(visit);
    } catch (_) {
      if (visit !== this.visit) return;
      this.privacyChoice = 'error';
      this.errorText = '暂时无法读取本机数据，请重试。';
    }
  }
  private watchPlanning(): void {
    this.stopWatching?.();
    this.stopWatching = journeyServiceV2.subscribePlanning((state: JourneyPlanningState) => {
      if (state.saved !== null) this.showRecent(state.saved, state.runId);
    });
  }
  onPageHide(): void {
    this.localLabels.clear();
    this.unwatchFacts?.(); this.unwatchFacts = null;
    this.ready = false; this.privacyChoice = 'loading';
    this.visit++;
    this.stopWatching?.();
    this.stopWatching = null;
  }
  private showRecent(saved: SavedJourneyV2 | null, runId: number): void {
    this.recentErrand = !saved ? '' : saved.recoveryRevision ? '核对余程' :
      this.localLabels.get(routeLabelKey(saved.journey.input.errand)) || routePlaceText(saved.journey.input.errand.name);
    this.recentTripId = saved?.tripId ?? '';
    this.recentRunId = runId;
  }
  private async retryAgreement(): Promise<void> {
    if (this.busy) return;
    this.busy = true;
    this.errorText = '';
    await hostedSession.retry();
    if (!hostedSession.ready()) this.errorText = '暂时无法确认签署状态，请检查应用是否通过官方渠道安装。';
    this.busy = false;
  }

  private openPrivacy(section: string = 'settings'): void {
    if (HUAWEI_HOSTED && (section === 'terms' || section === 'privacy')) {
      const visit = this.visit;
      openAgreement(section === 'terms').then(message => {
        if (visit === this.visit && message) this.errorText = message;
      });
      return;
    }
    router.pushUrl({ url: 'pages/PrivacyPage', params: { section } });
  }
  private async choosePrivacy(accept: boolean): Promise<void> {
    if (this.busy) return;
    const firstChoice = this.privacyChoice === 'required' && !this.renewing;
    this.busy = true; this.deciding = true;
    let error = '';
    try {
      if (accept) await privacyService.accept();
      else await privacyService.decline();
    } catch (failure) {
      error = (failure as Error).message + ' 可重选或仅看可用本机资料。';
    } finally {
      this.deciding = false; this.busy = false;
    }
    if (!this.unwatchFacts || !recovery.isForeground()) return;
    if (error) { this.privacyChoice = 'required'; this.errorText = error; return; }
    // Only offer on the first successful choice. No extra persisted tour state.
    this.showExampleOffer = firstChoice;
    this.restart();
  }
  private async localAccess(): Promise<void> {
    if (this.busy) return;
    this.busy = true; this.deciding = true;
    try {
      await privacyService.useLocalOnly();
      if (!this.unwatchFacts || !recovery.isForeground()) return;
      this.privacyChoice = 'declined';
      this.ready = false;
      await this.refresh(this.visit);
    } catch (_) {
      this.privacyChoice = 'error';
      this.errorText = '未能核对可用范围。可重试、查看隐私与数据或退出。';
    } finally {
      this.deciding = false; this.busy = false;
    }
  }
  private openRecent(): void {
    pilotMetrics.record('recent_trip_opened', 'plan');
    router.pushUrl({ url: 'pages/JourneyPlanPage', params: { planningTripId: this.recentTripId, planningRunId: this.recentRunId, fromHistory: true } });
  }

  private async savePicked(role: 'home' | 'work', id: string): Promise<string> {
    try {
      const result = await tripService.saveShortcut(role, id, this.shortcutBeforePick);
      return result.ok ? '' : errorOf(result).message;
    } catch (_) {
      return '暂时无法确认保存结果。';
    }
  }

  private async refresh(visit: number): Promise<void> {
    this.errorText = '';
    let savedError = '';
    if (this.pickedPlace) {
      if (!this.shortcutWrite && this.privacyChoice === 'accepted') {
        this.shortcutWrite = this.savePicked(this.pickedRole, this.pickedPlace);
      }
      savedError = this.shortcutWrite ? await this.shortcutWrite : '联网选择已变化，请重新选择常用地点。';
      if (visit !== this.visit) return;
    }
    const facts = await recovery.read();
    if (visit !== this.visit) return;
    this.errorText = savedError;
    this.facts = facts;
    this.endedRevision = facts.state === 'ended' ? facts.revision : '';
    this.needsReview = facts.state === 'needsReview' || facts.state === 'blocked';
    const profileResult = await tripService.loadProfile();
    if (visit !== this.visit) return;
    if (profileResult.ok) {
      this.profile = profileResult.data;
    } else {
      this.errorText = errorOf(profileResult).message;
    }
    const home = this.profile?.homePlaceId ? await tripService.loadPlaceById(this.profile.homePlaceId) : null;
    const work = this.profile?.workPlaceId ? await tripService.loadPlaceById(this.profile.workPlaceId) : null;
    if (visit !== this.visit) return;
    this.unnamedHome = needsShortcutName(home);
    this.unnamedWork = needsShortcutName(work);
    this.homeLabel = home ? placeDescription(home) : '';
    this.workLabel = work ? placeDescription(work) : '';
    if (this.pickedPlace) {
      const label = this.pickedRole === 'home' ? '家' : '公司';
      const confirmed = this.pickedRole === 'home' ? home : work;
      if (confirmed?.placeId === this.pickedPlace && !savedError) this.shortcutNotice = '已保存' + label + '的位置';
      else this.errorText = label + '的位置未确认。' + (this.errorText || '请核对后重选。');
      this.pickedPlace = '';
      this.shortcutBeforePick = '';
      this.shortcutWrite = null;
    }
    if (this.settingsOpen && this.profile) {
      await this.readDefaults(this.profile, visit);
      if (visit !== this.visit) return;
    }
    if (this.needsReview) { this.homeReady(); return; }
    const activeResult = await tripService.getActiveTrip();
    if (visit !== this.visit) return;
    if (activeResult.ok) {
      this.active = activeResult.data;
    }
    const execution = await journeyServiceV2.active();
    if (visit !== this.visit) return;
    const recent = await journeyServiceV2.load();
    if (visit !== this.visit) return;
    const points: Point[] = [];
    if (recent) points.push(recent.journey.input.errand);
    const errand = execution?.execution?.steps?.find(s => s.kind === 'errand');
    if (errand) points.push(errand.to);
    const labels = await journeyServiceV2.displayLabels(points);
    if (visit !== this.visit) return;
    this.localLabels = labels;
    this.activeV2 = execution;
    // A live record without a readable step must still be recoverable and endable.
    if (facts.state === 'live' && !this.inTrip()) this.needsReview = true;
    const state = journeyServiceV2.planningState();
    if (state !== null && state.saved !== null) this.showRecent(state.saved, state.runId);
    else this.showRecent(recent, 0);
    if (facts.state !== 'live' && this.privacyChoice === 'accepted') {
      const draft = await tripService.loadDraft();
      const session = await tripService.getSession();
      if (visit !== this.visit) return;
      if (draft.ok && draft.data && !draft.data.confirmed && draft.data.sessionId === session?.sessionId) {
        this.resumeDraftId = draft.data.draftId;
        this.draftErrandId = draft.data.errandPlaceId ?? '';
      }
    }
    if (visit === this.visit) this.homeReady();
  }

  private vehicleKinds(): string {
    return this.profile?.vehicles.map(v => vehicleKindLabel(v.kind)).join('、') ?? '';
  }

  private hasVehicles(): boolean {
    const profile = this.profile;
    return profile !== null && profile.vehicles.length > 0;
  }

  private async startPlanning(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.showExampleOffer = false;
    if (this.needsReview) { openRecovery(); return; }
    if (this.inTrip() && this.activeV2 !== null && this.activeV2.status === 'running') {
      pilotMetrics.record('trip_resumed', this.returning() ? 'return' : 'outbound');
      router.pushUrl({ url: 'pages/JourneyExecutePage' }); return;
    }
    if (this.inTrip() && this.active !== null && this.active.progress.state === 'running') {
      pilotMetrics.record('trip_resumed', this.returning() ? 'return' : 'outbound');
      router.pushUrl({ url: 'pages/ExecutePage' }); return;
    }
    if (this.privacyChoice !== 'accepted') {
      this.openPrivacy(); return;
    }
    pilotMetrics.record('planning_entry', 'home');
    if (!this.hasVehicles()) {
      this.openProfile(true); return;
    }
    this.busy = true;
    this.errorText = '';
    const tick = this.visit;
    try {
      if (!await this.stillFree(tick)) return;
      const result = await tripService.startPlanningSession();
      if (tick !== this.visit) return;
      if (!result.ok) {
        this.errorText = errorOf(result).message;
        return;
      }
      pickerBroker.cancel();
      await router.pushUrl({ url: 'pages/SearchPage' });
    } catch (_) {
      if (tick === this.visit) this.errorText = '暂时无法开始规划，请重试。';
    } finally { if (tick === this.visit) this.busy = false; }
  }

  private openProfile(thenPlan: boolean = false, shortcutId: string = '', showPlaces: boolean = false): void {
    this.showExampleOffer = false;
    router.pushUrl({ url: 'pages/ProfilePage', params: { thenPlan, shortcutId, showPlaces } });
  }

  private openExample(): void {
    if (!this.ready || this.waitingForAgreement || this.busy ||
      (this.privacyChoice !== 'accepted' && this.privacyChoice !== 'declined')) return;
    this.showExampleOffer = false;
    this.exampleOpen = true;
  }

  private closeExample(): void {
    this.exampleOpen = false;
  }

  private async clearFinished(): Promise<void> {
    if (this.busy || !this.clearing || !this.endedRevision) return;
    const revision = this.endedRevision;
    this.busy = true;
    try {
      await recovery.clearEnded(revision);
      this.restart();
    } catch (_) {
      this.errorText = '未能确认清除成功，请重新读取并核对。';
    } finally { this.busy = false; }
  }

  private waitingCars(): string {
    if (!this.facts || !this.canEnd()) return '';
    return this.facts.vehicles.filter(v => v.status === 'pendingPickup')
      .map(v => vehicleKindLabel(v.kind)).join('和');
  }

  private inTrip(): boolean {
    return this.facts?.state === 'live' && (this.activeV2?.status === 'running' || this.active?.progress.state === 'running');
  }

  private canEnd(): boolean {
    return this.facts?.state === 'live' || this.facts?.state === 'needsReview' || this.facts?.state === 'blocked';
  }

  private async askEnd(): Promise<void> {
    if (!this.canEnd() || !this.facts || this.busy) return;
    const revision = this.facts.revision;
    const tick = this.visit;
    this.busy = true;
    this.errorText = '';
    try {
      const ended = await confirmTripEnd(this.getUIContext(), revision, () => tick === this.visit);
      if (ended && tick === this.visit) this.restart();
    } catch (error) {
      if (tick === this.visit) this.errorText = '未能确认行程已结束，请重新核对。' + (error as Error).message;
    } finally { if (tick === this.visit) this.busy = false; }
  }

  private async stillFree(tick: number): Promise<boolean> {
    if (!this.facts) return !this.canEnd();
    const current = await recovery.read();
    if (tick !== this.visit) return false;
    if (current.state === 'empty' || current.state === 'ended') return true;
    this.restart();
    return false;
  }

  private parkingLabel(): string {
    return '查看' + this.waitingCars() + '停车记录';
  }

  private mainLabel(): string {
    if (this.needsReview) return '核对行程和车辆';
    if (this.inTrip()) return '继续行程';
    if (this.privacyChoice !== 'accepted') return '选择是否联网';
    return this.hasVehicles() ? '搜索办事地点' : '添加第一辆车';
  }

  private editShortcut(role: 'home' | 'work'): void {
    if (this.privacyChoice !== 'accepted') { this.openPrivacy(); return; }
    const previous = role === 'home' ? this.profile?.homePlaceId : this.profile?.workPlaceId;
    this.shortcutNotice = ''; this.errorText = '';
    pickerBroker.open({ title: role === 'home' ? '设置家在哪里' : '设置公司在哪里', role, hideSetup: true },
      place => { this.pickedRole = role; this.pickedPlace = place.placeId; this.shortcutBeforePick = previous ?? ''; },
      () => { this.errorText = '暂时打不开地点搜索，请重试。'; });
  }

  private async useShortcut(role: 'home' | 'work'): Promise<void> {
    if (this.busy) return;
    const id = role === 'home' ? this.profile?.homePlaceId : this.profile?.workPlaceId;
    if (!id) { this.enterSettings(); return; }
    if (this.privacyChoice !== 'accepted') { this.openPrivacy(); return; }
    if (this.needsReview || this.inTrip()) {
      this.errorText = '还有一趟未结束。可继续当前行程，或结束后再用常用地点规划。'; return;
    }
    const tick = this.visit;
    this.busy = true; this.errorText = '';
    try {
      if (!await this.stillFree(tick)) return;
      const point = await tripService.loadPlaceById(id);
      if (tick !== this.visit) return;
      if (!point) { this.errorText = '地点已失效，请重新设置。'; return; }
      pilotMetrics.record('planning_entry', role === 'home' ? 'homeShortcut' : 'workShortcut');
      if (!this.hasVehicles()) { this.openProfile(true, id); return; }
      const session = await tripService.startPlanningSession();
      if (tick !== this.visit) return;
      if (!session.ok) { this.errorText = errorOf(session).message; return; }
      const selected = await tripService.adoptPlace(point, 'errand');
      if (tick !== this.visit) return;
      if (!selected.ok) { this.errorText = errorOf(selected).message; return; }
      pickerBroker.cancel();
      pilotMetrics.record('search_selected', 'saved');
      AppStorage.setOrCreate('pendingErrandId', selected.data.placeId);
      await router.pushUrl({ url: 'pages/ConfirmPage' });
    } catch (_) {
      if (tick === this.visit) this.errorText = '暂时不能使用这个地点，请重试或更改地点。';
    } finally { if (tick === this.visit) this.busy = false; }
  }

  private tripProgress(): string {
    if (this.needsReview) return '行程待恢复';
    const execution = this.activeV2?.execution;
    if (execution && execution.nextStepIndex < execution.steps.length) {
      return destinationProgressLabel(execution.steps, execution.nextStepIndex);
    }
    const old = this.active?.progress;
    if (old && old.stepIndex < old.steps.length) return '第 ' + (old.stepIndex + 1).toString() + ' / ' + old.steps.length.toString() + ' 步';
    return this.facts?.task === 'done' ? '返程' : '行程进行中';
  }

  private errandLabel(): string {
    if (this.activeV2?.remainingOnly) return '';
    const step = this.activeV2?.execution?.steps?.find(s => s.kind === 'errand');
    const local = step ? this.localLabels.get(routeLabelKey(step.to)) : undefined;
    if (local) return local;
    if (this.facts?.errand) return savedPlaceLabel(this.facts.errand);
    if (this.activeV2?.errand) return savedPlaceLabel(this.activeV2.errand);
    if (this.active?.trip.errand) return savedPlaceLabel(this.active.trip.errand);
    if (this.activeV2?.errandName) return routePlaceText(this.activeV2.errandName);
    return '';
  }

  private returning(): boolean {
    return this.facts?.task === 'done' || this.activeV2?.remainingOnly === true;
  }

  private tripTitle(): string {
    if (this.returning()) {
      const goal = this.facts?.personGoal;
      const name = goal ? savedPlaceLabel(goal) : '';
      if (name && !/^(所选地点|地点待核对|定位点（|暂无中文地名)/.test(name)) {
        return '返程到' + name;
      }
      return this.needsReview ? '已办完，核对返程' : '继续返程';
    }
    const place = this.errandLabel();
    return place ? '办事点 · ' + place : '核对人和车的位置';
  }

  private carState(v: RecoveryVehicle): string {
    if (v.status === 'pendingPickup') return '途中待取';
    if (v.status === 'parked') return '已停放';
    if (v.status === 'atGoal') return '已停到计划地点';
    if (v.status === 'withPerson') return '在身边';
    return '位置待核对';
  }

  private heading(): string {
    if (this.privacyChoice !== 'accepted') return '正在使用本机功能';
    return this.hasVehicles() ? '这趟去哪儿办事？' : '比较整趟怎么走';
  }

  private guidance(): string {
    if (this.showExampleOffer) return '电瓶车或汽车接地铁，回来去哪取车？';
    if (this.privacyChoice !== 'accepted') return '仍可查看本机记录。查地点和路线需联网。';
    if (!this.hasVehicles()) return '添加车辆，看看去程、取车和返程怎么走';
    return this.homeLabel || this.workLabel ? '' : '一起安排人和车的去程、取车和返程';
  }

  private mainIcon(): string {
    if (this.needsReview || this.inTrip()) return 'route';
    if (this.privacyChoice !== 'accepted') return 'privacy';
    return this.hasVehicles() ? 'search' : 'plus';
  }

  private shortcutActive(): boolean {
    return this.privacyChoice === 'accepted' && !this.needsReview && !this.inTrip();
  }

  private toggleHistory(): void {
    this.historyOpen = !this.historyOpen;
    this.clearing = false;
  }

  @Builder
  firstUse() {
    Text(this.renewing ? '定位可以显示附近地名了' : '允许联网规划路线吗？')
      .fontSize(24).lineHeight(34).fontWeight(FontWeight.Bold).fontColor(TripStyle.ink).width('100%')
    Text('查地点和路线会向华为地图发送所需地点、坐标、出行方式和时间。')
      .fontSize(16).lineHeight(24).fontColor(TripStyle.ink).width('100%')
    Text('定位另行询问。允许后，新行程会定位起点并用精确坐标查附近地名。也可手动选点。')
      .fontSize(16).lineHeight(24).fontColor(TripStyle.ink).width('100%')
    Text('车辆和行程存在本机。地图资料最多保留 30 天，可能提前失效。联网选择可随时更改。')
      .fontSize(15).lineHeight(23).fontColor(TripStyle.muted).width('100%')
    Column() {
      TripRow({ label: '隐私说明', action: () => this.openPrivacy('privacy') })
      Divider().color(TripStyle.line)
      TripRow({ label: '用户协议', action: () => this.openPrivacy('terms') })
    }.width('100%').padding({ left: 16, right: 16 }).borderRadius(TripStyle.radius).backgroundColor(TripStyle.surface)
    if (this.renewing) {
      Text('选择前暂不展示原地图资料。重新同意后，只恢复仍可用的部分。')
        .fontSize(15).lineHeight(23).fontColor(TripStyle.muted).width('100%')
    }

  }

  private enterSettings(): void {
    this.settingsOpen = true;
    this.errorText = '';
    if (this.profile) this.readDefaults(this.profile, this.visit);
  }

  private async readDefaults(profile: Profile, visit: number): Promise<void> {
    try {
      const places = await tripService.profilePlaces(profile);
      if (visit !== this.visit || !this.settingsOpen) return;
      const label = (id: string): string => {
        const place = places.find((p: Place) => p.placeId === id);
        if (!place) return '请重新选择';
        const name = savedPlaceLabel(place);
        return places.some(p => p.placeId !== id && savedPlaceLabel(p) === name) ? placeDescription(place) : name;
      };
      this.vehicleDefaults = profile.vehicles.map((v): DefaultSummary => {
        return { kind: vehicleKindLabel(v.kind), name: label(v.goalPlaceId) };
      });
      this.parkingNames = profile.knownParkingPlaceIds.map(label).reverse();
    } catch (_) {
      if (visit === this.visit && this.settingsOpen) this.errorText = '暂时无法读取停放点，请进入车辆设置核对。';
    }
  }

  private leaveSettings(): void {
    this.parkingExpanded = false;
    this.parkingNames = []; this.vehicleDefaults = [];
    this.settingsOpen = false; this.shortcutNotice = ''; this.errorText = '';
    if (this.busy) this.restart();
  }

  private async nameShortcut(role: 'home' | 'work'): Promise<void> {
    const id = role === 'home' ? this.profile?.homePlaceId : this.profile?.workPlaceId;
    if (!id || this.busy || this.privacyChoice !== 'accepted' || !this.settingsOpen) return;
    const tick = this.visit;
    this.busy = true; this.shortcutNotice = ''; this.errorText = '';
    try {
      const result = await tripService.nameShortcut(role, id, () => tick === this.visit && this.settingsOpen);
      if (tick !== this.visit) return;
      if (!result.ok) { this.errorText = errorOf(result).message; return; }
      const text = placeDescription(result.data);
      if (id === this.profile?.homePlaceId) { this.homeLabel = text; this.unnamedHome = false; }
      if (id === this.profile?.workPlaceId) { this.workLabel = text; this.unnamedWork = false; }
      this.shortcutNotice = '已补充附近地名，原位置未变。';
    } catch (_) {
      if (tick === this.visit) this.errorText = '未能确认地名，请稍后重试。';
    } finally {
      if (tick === this.visit) this.busy = false;
    }
  }

  @Builder
  settings() {
    TripHeader({ title: '车辆与常用地点', back: () => this.leaveSettings() })
    Scroll() {
      Column({ space: 12 }) {
        if (this.errorText) { TripNotice({ message: this.errorText, kind: 'error' }) }
        if (this.shortcutNotice) { TripNotice({ message: this.shortcutNotice }) }
        Column() {
          if (this.vehicleDefaults.length) {
            Column({ space: 6 }) {
              Row() {
                Text('车辆和默认停放点').fontSize(14).lineHeight(21).layoutWeight(1).fontColor(TripStyle.muted)
                TripIcon({ name: 'next', edge: 18, color: TripStyle.muted })
              }.width('100%')
              ForEach(this.vehicleDefaults, (item: DefaultSummary) => {
                Row({ space: 6 }) {
                  TripIcon({ name: item.kind === '汽车' ? 'car' : 'bike', edge: 20 })
                  Text(item.kind).fontSize(15).lineHeight(22).fontColor(TripStyle.muted).constraintSize({ minWidth: 46 })
                  Text(item.name).fontSize(16).lineHeight(24).fontWeight(FontWeight.Medium)
                    .layoutWeight(1).fontColor(TripStyle.ink)
                }.width('100%').alignItems(VerticalAlign.Top)
              }, (item: DefaultSummary) => item.kind + '/' + item.name)
            }.width('100%').padding({ top: 10, bottom: 12 }).accessibilityGroup(true).onClick(() => this.openProfile())
          } else {
            TripRow({ icon: 'car', label: this.hasVehicles() ? '车辆和默认停放点' : '添加车辆',
              value: this.vehicleKinds(), action: () => this.openProfile() })
          }
          if (this.parkingNames.length) {
            Divider().color(TripStyle.line)
            TripRow({ icon: 'parking', label: this.vehicleDefaults.length > 1 ? '常停地点 · 两辆车都可选' : '常停地点', value: this.parkingNames[0],
              action: () => this.openProfile(false, '', true) })
            if (this.parkingNames.length > 1) {
              TripFold({ label: '其他常停地点（' + (this.parkingNames.length - 1).toString() + '）',
                open: this.parkingExpanded, action: () => { this.parkingExpanded = !this.parkingExpanded; } })
              if (this.parkingExpanded) {
                ForEach(this.parkingNames.slice(1), (name: string) => {
                  Text(name).fontSize(16).lineHeight(23).fontColor(TripStyle.ink).width('100%').padding({ bottom: 8 })
                }, (name: string, i: number) => i.toString() + name)
              }
            }
          }
        }.width('100%').padding({ left: 16, right: 16 }).backgroundColor(TripStyle.surface).borderRadius(TripStyle.radius)
        Text('常用地点').width('100%').fontSize(18).fontWeight(FontWeight.Bold).fontColor(TripStyle.ink)
        if (this.privacyChoice === 'accepted' && (this.unnamedHome || this.unnamedWork)) {
          Text(this.busy ? '正在查询附近地名…' : '补地名会把该处已存坐标发给华为地图。只补附近名称，不改变位置。')
            .fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%')
        }
        Column() {
          TripRow({ icon: 'home', label: this.homeLabel ? '更改家' : '设置家', value: this.homeLabel,
            action: () => this.editShortcut('home') })
          if (this.privacyChoice === 'accepted' && this.unnamedHome) {
            TripButton({ label: '为家补地名', kind: 'secondary', available: !this.busy, action: () => this.nameShortcut('home') })
              .margin({ bottom: 10 })
          }
          Divider().color(TripStyle.line)
          TripRow({ icon: 'work', label: this.workLabel ? '更改公司' : '设置公司', value: this.workLabel,
            action: () => this.editShortcut('work') })
          if (this.privacyChoice === 'accepted' && this.unnamedWork) {
            TripButton({ label: '为公司补地名', kind: 'secondary', available: !this.busy, action: () => this.nameShortcut('work') })
              .margin({ bottom: 10 })
          }
        }.width('100%').padding({ left: 16, right: 16 }).backgroundColor(TripStyle.surface).borderRadius(TripStyle.radius)
        Text(this.privacyChoice !== 'accepted' ? '选新地点需先开启联网。' : '选好即保存。下次规划可直接选用。')
          .width('100%').fontSize(14).lineHeight(21).fontColor(TripStyle.muted)
        TripLink({ icon: 'route', label: '查看出行示例', action: () => this.openExample() })
      }.width('100%').enabled(!this.busy)
    }.layoutWeight(1).width('100%').align(Alignment.Top)
  }

  @Builder
  recent() {
    TripHeader({ title: '最近行程', back: () => this.toggleHistory() })
    Scroll() {
      Column() {
        if (this.draftErrandId) {
          TripRow({ label: '继续填写上次行程', action: () => {
            pilotMetrics.record('planning_entry', 'history');
            pilotMetrics.record('recent_trip_opened', 'draft');
            AppStorage.setOrCreate('pendingErrandId', this.draftErrandId);
            router.pushUrl({ url: 'pages/ConfirmPage', params: { resumeDraftId: this.resumeDraftId } });
          } })
        }
        if (this.recentErrand) {
          if (this.draftErrandId) { Divider().color(TripStyle.line) }
          TripRow({ label: '上次比较的方案', value: this.recentErrand, action: () => this.openRecent() })
        }
        if (this.endedRevision) {
          if (this.draftErrandId || this.recentErrand) { Divider().color(TripStyle.line) }
          TripRow({ label: this.facts?.completed ? '查看已完成的行程' : '查看提前结束的行程', action: () => { pilotMetrics.record('recent_trip_opened', 'finished'); openRecovery(); } })
          TripLink({ icon: 'delete', label: '清除这次行程记录', danger: true, action: () => { this.clearing = true; } })
        }
      }.width('100%').padding(14).backgroundColor(TripStyle.surface).borderRadius(TripStyle.radius)
    }.layoutWeight(1).width('100%').align(Alignment.Top)
    TripButton({ label: '返回首页', action: () => this.toggleHistory() })
  }

  @Builder
  shortcut(role: 'home' | 'work', label: string) {
    TripRow({ icon: role, label: (role === 'home' ? '家 · ' : '公司 · ') + label.split(' · ')[0],
      hint: label.includes(' · ') ? label.slice(label.indexOf(' · ') + 3) : '',
      action: () => this.useShortcut(role) })
  }

  @Builder
  tools() {
    Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween }) {
      TripLink({ icon: 'settings', label: '车辆与常用地点', action: () => this.enterSettings() })
      TripLink({ icon: 'note', label: '试用反馈', action: () => this.feedback() })
      if (this.draftErrandId || this.recentErrand || this.endedRevision) {
        TripLink({ icon: 'clock', label: '最近行程', action: () => this.toggleHistory() })
      }
      if (!this.canEnd() && !this.showExampleOffer) {
        TripLink({ icon: 'route', label: '出行示例', action: () => this.openExample() })
      }
    }.width('100%')
  }

  @Builder
  summaryLine(icon: string, label: string, value: string) {
    Row({ space: 10 }) {
      Stack() { TripIcon({ name: icon, edge: 21 }) }
        .width(36).height(36).borderRadius(18).backgroundColor(TripStyle.soft)
      Text(label).fontSize(16).lineHeight(23).fontColor(TripStyle.ink)
      Text(value).fontSize(16).lineHeight(23).fontColor(TripStyle.ink).fontWeight(FontWeight.Medium)
        .layoutWeight(1).textAlign(TextAlign.End)
    }.width('100%').accessibilityGroup(true)
  }

  @Builder
  underway(value: RecoverySnapshot) {
    Column({ space: 14 }) {
      Row({ space: 8 }) {
        TripIcon({ name: this.needsReview ? 'alert' : 'route' })
        Text(this.tripProgress()).fontSize(17).fontWeight(FontWeight.Medium)
          .fontColor(this.needsReview ? TripStyle.warning : TripStyle.accent).layoutWeight(1)
      }.width('100%')
      Text(this.tripTitle()).fontSize(26).lineHeight(35).fontWeight(FontWeight.Bold)
        .fontColor(TripStyle.ink).width('100%')
      if (this.needsReview) {
        Text(value.reason || '原路线暂不可用，核对后可重排。')
          .width('100%').fontSize(15).lineHeight(22).fontColor(TripStyle.warning)
      }
      if (value.personGoal || value.vehicles.length || this.errandLabel()) { Divider().color(TripStyle.line) }
      if (this.returning() && this.errandLabel()) { this.summaryLine('work', '办事地点', this.errandLabel()) }
      if (!this.returning() && value.personGoal) { this.summaryLine('pin', '我的终点', savedPlaceLabel(value.personGoal)) }
      ForEach(value.vehicles, (v: RecoveryVehicle) => {
        this.summaryLine(v.kind === 'car' ? 'car' : 'bike', vehicleKindLabel(v.kind), this.carState(v))
      }, (v: RecoveryVehicle) => v.id + value.revision)
    }.padding(18).width('100%').backgroundColor(TripStyle.surface).borderRadius(20)
  }

  @Builder
  newTrip() {
    Column({ space: 8 }) {
      Image($r('app.media.trip_overview')).objectFit(ImageFit.Contain).width('100%')
        .height(Math.min(236, this.viewport * (this.homeLabel || this.workLabel || this.waitingCars() ? 0.33 : 0.47)))
        .accessibilityLevel('no')
      Text(this.heading()).fontSize(25).lineHeight(34).fontWeight(FontWeight.Bold)
        .fontColor(TripStyle.ink).textAlign(TextAlign.Center).width('100%')
      if (this.guidance()) {
        Text(this.guidance()).fontSize(15).lineHeight(22).fontColor(TripStyle.muted).textAlign(TextAlign.Center).width('100%')
      }
    }.width('100%')
  }

  @Builder
  nearbyActions() {
    Column({ space: 10 }) {
      if (this.canEnd()) {
        Column() {
          TripRow({ icon: 'parking', label: this.waitingCars() ? this.parkingLabel() : '停车记录与行程调整',
            action: () => openRecovery() })
        }.padding({ left: 14, right: 14 }).width('100%').backgroundColor(TripStyle.surface).borderRadius(TripStyle.radius)
      }
      if (this.shortcutActive() && (this.homeLabel || this.workLabel)) {
        if (!this.hasVehicles()) {
          Text('也可先选办事地点，再添加车辆。').fontSize(14).lineHeight(21).width('100%').fontColor(TripStyle.muted)
        }
        Column() {
          if (this.homeLabel) { this.shortcut('home', this.homeLabel) }
          if (this.homeLabel && this.workLabel) { Divider().color(TripStyle.line) }
          if (this.workLabel) { this.shortcut('work', this.workLabel) }
        }.width('100%').padding({ left: 16, right: 16 }).backgroundColor(TripStyle.surface).borderRadius(TripStyle.radius)
      }
    }.width('100%')
  }

  @Builder
  homeContent() {
    TripHeader({ title: '带车出行', extraLabel: '隐私与数据', extraAction: () => this.openPrivacy() })
    Scroll() {
      Column({ space: 10 }) {
        this.tools()
        if (this.canEnd() && this.facts) { this.underway(this.facts) }
        else { this.newTrip() }
        this.nearbyActions()
      }.width('100%').constraintSize({ minHeight: this.viewport }).justifyContent(FlexAlign.SpaceBetween).enabled(!this.busy)
    }.layoutWeight(1).width('100%').align(Alignment.Top)
      .onAreaChange((_before: Area, after: Area) => { this.viewport = Number(after.height); })
    if (this.errorText) { TripNotice({ message: this.errorText, kind: 'error' }) }
    if (this.canEnd()) {
      Row({ space: 12 }) {
        TripButton({ label: '结束行程', kind: 'endTrip', available: !this.busy,
          action: () => this.askEnd() }).layoutWeight(4)
        TripButton({ label: this.busy ? '请稍候…' : this.mainLabel(), available: !this.busy,
          action: () => this.startPlanning() }).layoutWeight(5)
      }.width('100%')
    } else {
      if (this.showExampleOffer) {
        Row({ space: 8 }) {
          TripButton({ icon: 'route', kind: 'secondary', label: '用示例试一趟', available: !this.busy,
            action: () => this.openExample() }).layoutWeight(1)
          TripLink({ label: '跳过', spoken: '跳过出行示例', action: () => { this.showExampleOffer = false; } })
        }.width('100%')
      }
      TripButton({ icon: this.mainIcon(), label: this.busy ? '请稍候…' : this.mainLabel(),
        available: !this.busy, action: () => this.startPlanning() })
    }
  }

  onBackPress(): boolean {
    if (this.exampleOpen) { this.closeExample(); return true; }
    if (this.settingsOpen && this.pickedPlace && !this.ready && !this.waitingForAgreement &&
      this.privacyChoice !== 'required' && this.privacyChoice !== 'error') {
      this.leaveAfterShortcut = true;
      return true;
    }
    if (this.clearing) {
      if (!this.busy) this.clearing = false;
      return true;
    }
    if (this.historyOpen) { this.toggleHistory(); return true; }
    if (this.settingsOpen) { this.leaveSettings(); return true; }
    return false;
  }

  @Builder
  clearConfirmation() {
    TripHeader({ title: '清除这次行程记录？', back: () => { this.onBackPress(); } })
    TripNotice({ message: '清除后无法找回这次行程。车辆和常用地点设置不变。', kind: 'warning' })
    if (this.errorText) { TripNotice({ message: this.errorText, kind: 'error' }) }
    Row({ space: 8 }) {
      TripButton({ label: '取消', kind: 'secondary', available: !this.busy, action: () => { this.clearing = false; } }).layoutWeight(1)
      TripButton({ label: '确认清除', kind: 'destructive', available: !this.busy, action: () => this.clearFinished() }).layoutWeight(2)
    }.width('100%')
  }

  @Builder
  landing() {
    TripHeader({ title: '带车出行', extraLabel: '隐私与数据', extraAction: () => this.openPrivacy() })
    Scroll() {
      Column({ space: 10 }) {
        if (this.errorText) { TripNotice({ message: this.errorText, kind: 'error' }) }
        if (this.privacyChoice === 'required') {
          this.firstUse()
        } else if (this.privacyChoice === 'error') {
          TripButton({ label: '重新读取', action: () => this.restart() })
          TripNotice({ message: '临时本机会先清理不能继续保留的地点、路线和车位。还有车没取，请先自行记下停车处。', kind: 'warning' })
          TripButton({ label: '先用本机', kind: 'secondary', action: () => this.localAccess() })
        } else if (!this.ready || this.privacyChoice === 'loading') {
          Text('正在读取行程…').fontColor(TripStyle.muted)
        }
      }.width('100%').padding({ bottom: 20 })
    }.layoutWeight(1).width('100%').align(Alignment.Top)
    if (this.privacyChoice === 'required') {
      Text('只用本机会清除失去保留依据的地点、路线和车位，可能需重选。本人有效备注仍可看。还有车没取，请先记下停车处。')
        .fontSize(14).lineHeight(20).fontColor(TripStyle.ink).width('100%')
      TripButton({ label: HUAWEI_HOSTED ? '开启联网规划' : '同意并开启联网规划', available: !this.busy, action: () => this.choosePrivacy(true) })
      TripButton({ label: HUAWEI_HOSTED ? '仅使用本机' : '不同意，只用本机', kind: 'secondary', available: !this.busy, action: () => this.choosePrivacy(false) })
      if (this.errorText) {
        TripButton({ label: '先用本机，也会清理上述资料', kind: 'plain', available: !this.busy, action: () => this.localAccess() })
      }
    }
  }

  build() {
    Column({ space: 12 }) {
      if (this.waitingForAgreement) {
        TripHeader({ title: '带车出行' })
        TripNotice({ message: this.errorText || '请先在系统提示中完成协议确认，再选择是否联网规划。' })
        TripButton({ label: '核对系统协议', available: !this.busy, action: () => this.retryAgreement() })
      } else if (this.ready && this.endedRevision && this.clearing) { this.clearConfirmation() }
      else if (!this.ready || (this.privacyChoice !== 'accepted' && this.privacyChoice !== 'declined')) { this.landing() }
      else if (this.exampleOpen) { TripExample({ onExit: () => this.closeExample() }) }
      else if (this.settingsOpen) { this.settings() }
      else if (this.historyOpen) { this.recent() }
      else { this.homeContent() }
    }.width('100%').height('100%').padding({ left: 16, right: 16, top: 6, bottom: 12 }).backgroundColor(TripStyle.bg)
  }
}
