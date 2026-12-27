import { pilotMetrics } from '../application/PilotMetrics';
import { chineseName, routePlaceText } from '../components/PlaceNames';
import { TripStyle, TripButton, TripHeader, TripNotice, TripLink, TripRow } from '../components/TripUI';
import { StagePath } from '../components/StagePath';
import { fixHint } from '../components/Format';
import { recovery } from '../application/RecoveryService';
import { confirmTripEnd, verifyPage, openRecovery } from '../components/PageAccess';
import { KeyboardAvoidMode, router } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { ParkingPoint, Point, Station } from '@trip/planner-core';
import { ActiveJourneyV2, ActiveRouteOffer, JourneyPlanningState, journeyServiceV2 } from '../application/JourneyServiceV2';
import { ParkingFix, BikeGateChoice, BikeGatePrompt, BikeGateReminder, bikeParkingGate, bikePickupGate, bikeReturnGate, returnParkingText } from '../application/BikeParkingGate';
import { BikeGateOption, markBikeParkingSpot, viewBikeParkingSpot } from '../application/BikeGateLookup';
import { normalizeGateLabel, stationBaseName } from '../application/BikeGateNames';
import { hasPlaceName, instructionPlaceName, journeyMeters, journeyPlaceNames } from '../components/JourneyText';
import { tripService } from '../application/TripService';
import { DestinationRange, DestinationStage, StageNavigation, describeDestination, destinationRanges, destinationProgressLabel } from '../components/DestinationStages';

interface RouteChangeView {
  gain: string;
  headline: string;
  checkpoint: string;
  current: DestinationStage | null;
  alternative: DestinationStage | null;
  sameStops: boolean;
}

function displayStation(name: string): string {
  return (stationBaseName(name) || name) + '站';
}

function activeDestination(active: ActiveJourneyV2, range: DestinationRange, names: Map<string, string>,
  nextIndex: number = range.start): DestinationStage {
  const pickup = bikePickupGate(active, range);
  const recordedName = pickup === null ? undefined : pickup.confirmed && pickup.gate ?
    displayStation(pickup.stationName) + ' ' + pickup.gate + '附近' : '标记的停车位置';
  return describeDestination(active.execution.steps, range, active.execution.plan, names, active.roadsidePointIds ?? [], nextIndex, recordedName,
    returnParkingText(bikeReturnGate(active, range)));
}

function remainingStops(active: ActiveJourneyV2, names: Map<string, string>): DestinationStage[] {
  const execution = active.execution;
  return destinationRanges(execution.steps).filter(r => r.end > execution.nextStepIndex).map(r =>
    activeDestination(active, r, names, Math.max(r.start, execution.nextStepIndex)));
}

function changeView(active: ActiveJourneyV2, offer: ActiveRouteOffer, oldNames: Map<string, string>,
  newNames: Map<string, string>): RouteChangeView {
  const current = remainingStops(active, oldNames);
  const alternative: ActiveJourneyV2 = { tripId: active.tripId, errandName: active.errandName, status: active.status,
    execution: offer.execution, roadsidePointIds: offer.roadsidePointIds, bikeGateRecords: active.bikeGateRecords };
  const proposed = remainingStops(alternative, newNames);
  let i = 0;
  while (i < current.length && i < proposed.length && current[i].range.phase === proposed[i].range.phase &&
    current[i].destination === proposed[i].destination && current[i].instruction === proposed[i].instruction) i++;
  const sameStops = i === current.length && i === proposed.length;
  if (sameStops) i = 0;
  const timeGain = '省' + Math.floor(offer.savedSeconds / 60).toString() + '分钟';
  const walkGain = '少走' + journeyMeters(offer.savedWalkingM);
  const transferGain = '少换乘' + offer.fewerTransfers.toString() + '次';
  const gains: string[] = [];
  if (offer.savedSeconds >= 60) gains.push(timeGain);
  if (offer.savedWalkingM >= 1) gains.push(walkGain);
  if (offer.fewerTransfers > 0) gains.push(transferGain);
  const headline = offer.mainGain === 'time' ? timeGain : offer.mainGain === 'walk' ? walkGain : transferGain;
  const checkpoint = oldNames.has(offer.checkpoint.id) || hasPlaceName(offer.checkpoint)
    ? instructionPlaceName(offer.checkpoint, oldNames) : offer.stepIndex === 0 ? '本次出发点' : '刚确认到达的地点';
  return { gain: '预计' + gains.join('，'), headline: '预计' + headline, checkpoint: checkpoint, current: current[i] ?? null,
    alternative: proposed[i] ?? null, sameStops: sameStops };
}

@Entry
@Component
struct JourneyExecutePage {
  @State active: ActiveJourneyV2 | null = null;
  @State current: DestinationStage | null = null;
  @State following: DestinationStage | null = null;
  @State stops: DestinationStage[] = [];
  @State managing: boolean = false;
  @State routeOpen: boolean = false;
  @State returnSide: boolean = false;
  @State progressLabel: string = '';
  @State loaded: boolean = false;
  @State note: string = '';
  @State outcome: string = '';
  @State errorText: string = '';
  @State busy: boolean = false;
  @State change: RouteChangeView | null = null;
  @State comparingChange: boolean = false;
  @State parkingGate: BikeGatePrompt | null = null;
  @State returnGate: BikeGateReminder | null = null;
  @State pickupSpot: Point | null = null;
  @State editingGate: boolean = false;
  @State gateText: string = '';
  @State markedSpot: ParkingFix | null = null;
  @State nearbyGates: BikeGateOption[] = [];
  @State locatingGate: boolean = false;
  @State gateHint: string = '';
  private markRevision: number = 0;
  private offer: ActiveRouteOffer | null = null;
  private stopWatching: (() => void) | null = null;
  private offerTimer: number | undefined = undefined;
  private tripRevision: string = '';
  private loadRevision: number = 0;
  private mapRun: number = 0;
  private visible: boolean = false;
  private stopFacts: (() => void) | null = null;
  private clearVisibleRoute(): void {
    this.loadRevision++;
    this.mapRun++;
    this.stopWatching?.(); this.stopWatching = null;
    if (this.offerTimer !== undefined) clearTimeout(this.offerTimer);
    this.active = null; this.current = null; this.following = null; this.stops = [];
    this.managing = false; this.routeOpen = false; this.change = null; this.offer = null; this.comparingChange = false;
    this.note = ''; this.outcome = ''; this.errorText = ''; this.loaded = false; this.busy = false;
    this.parkingGate = null; this.returnGate = null; this.pickupSpot = null; this.closeGateEditor();
    this.progressLabel = ''; this.labelsForTrip = ''; this.labelsForPlan = ''; this.labelsForOffer = '';
    this.stationNames.clear(); this.alternativeNames.clear();
  }
  private refresh(): void {
    this.clearVisibleRoute();
    if (!this.visible || !recovery.isForeground()) return;
    this.stopWatching = journeyServiceV2.subscribePlanning((state: JourneyPlanningState) => {
      if (state.phase === 'complete' && (this.active === null || state.tripId === this.active.tripId)) this.load();
    });
    this.load();
  }
  private previousKeyboardMode?: KeyboardAvoidMode;
  private labelsForTrip: string = '';
  private labelsForPlan: string = '';
  private labelsForOffer: string = '';
  private stationNames: Map<string, string> = new Map<string, string>();
  private alternativeNames: Map<string, string> = new Map<string, string>();
  private scroller: Scroller = new Scroller();
  onPageShow(): void {
    const ui = this.getUIContext();
    if (this.previousKeyboardMode === undefined) this.previousKeyboardMode = ui.getKeyboardAvoidMode();
    ui.setKeyboardAvoidMode(KeyboardAvoidMode.RESIZE);
    this.visible = true;
    this.stopFacts?.();
    this.stopFacts = recovery.subscribe(() => this.refresh());
    this.refresh();
  }
  onPageHide(): void {
    if (this.previousKeyboardMode !== undefined) {
      this.getUIContext().setKeyboardAvoidMode(this.previousKeyboardMode);
      this.previousKeyboardMode = undefined;
    }
    this.visible = false;
    this.stopFacts?.(); this.stopFacts = null; this.clearVisibleRoute();
    this.stopWatching?.();
    this.stopWatching = null;
    this.loadRevision++;
    this.markRevision++;
    this.locatingGate = false;
    this.comparingChange = false;
    if (this.offerTimer !== undefined) clearTimeout(this.offerTimer);
  }
  onBackPress(): boolean {
    if (this.editingGate) { this.closeGateEditor(); return true; }
    if (this.comparingChange) { this.reviewChange(false); return true; }
    if (this.managing) { this.manage(false); return true; }
    if (!this.routeOpen) return false;
    this.showRoute(false);
    this.manage(true);
    return true;
  }

  private async load(): Promise<void> {
    if (!this.visible) return;
    const revision = ++this.loadRevision;
    try {
      await verifyPage();
      const facts = await recovery.read();
      if (revision !== this.loadRevision) return;
      this.outcome = facts.state === 'ended' ? (facts.completed ? '行程已完成。' : '这趟行程已提前结束。') : '';
      if (facts.state === 'needsReview' || facts.state === 'blocked') {
        this.clearVisibleRoute(); this.loaded = true;
        this.errorText = facts.reason || '请先核对仍可用的进度和停车线索。'; return;
      }
      const active = await journeyServiceV2.active();
      if (revision !== this.loadRevision) return;
      if (active?.status === 'running') {
        const execution = active.execution;
        if (active.tripId !== this.active?.tripId || active.executionId !== this.active?.executionId ||
          execution.plan.id !== this.active?.execution.plan.id || execution.nextStepIndex !== this.active?.execution.nextStepIndex) {
          this.closeGateEditor();
        }
        this.parkingGate = bikeParkingGate(active);
        this.returnGate = bikeReturnGate(active);
        let offer: ActiveRouteOffer | null = null;
        try { offer = await journeyServiceV2.routeOffer(active); } catch (_) {}
        if (revision !== this.loadRevision) return;
        const offerId = offer?.planId ?? '';
        if (this.labelsForTrip !== active.tripId || this.labelsForPlan !== execution.plan.id || this.labelsForOffer !== offerId) {
          let stations: Station[] = [];
          let parking: ParkingPoint[] = [];
          try {
            const saved = await journeyServiceV2.load();
            if (saved !== null && saved.tripId === active.tripId) {
              stations = saved.journey.candidates.stations;
              parking = saved.journey.candidates.parking;
            }
          } catch (_) {}
          const points: Point[] = [];
          for (const step of execution.steps) { points.push(step.from, step.to); }
          if (offer) {
            for (const step of offer.execution.steps) { points.push(step.from, step.to); }
          }
          const labels = await journeyServiceV2.displayLabels(points);
          const profileResult = await tripService.loadProfile();
          if (revision !== this.loadRevision) return;
          const profile = profileResult.ok ? profileResult.data : null;
          this.stationNames = journeyPlaceNames(execution.plan, stations, parking, profile?.homePlaceId, profile?.workPlaceId, labels);
          if (offer !== null) this.alternativeNames = journeyPlaceNames(offer.execution.plan, stations, parking,
            profile?.homePlaceId, profile?.workPlaceId, labels);
          this.labelsForTrip = active.tripId;
          this.labelsForPlan = execution.plan.id;
          this.labelsForOffer = offerId;
        }
        if (this.offer?.calculationId !== offer?.calculationId || this.offer?.planId !== offer?.planId ||
          this.offer?.stepIndex !== offer?.stepIndex) this.comparingChange = false;
        this.offer = offer;
        this.change = offer === null ? null : changeView(active, offer, this.stationNames, this.alternativeNames);
        if (this.offerTimer !== undefined) clearTimeout(this.offerTimer);
        if (offer !== null) {
          this.offerTimer = setTimeout(() => {
            if (this.comparingChange) this.note = '新走法的估时已过期，继续按当前路线走。';
            this.offer = null; this.change = null; this.comparingChange = false;
          }, Math.max(0, offer.expiresAtMs - Date.now()));
        }
        const ranges = destinationRanges(execution.steps);
        const index = ranges.findIndex(r => r.start <= execution.nextStepIndex && execution.nextStepIndex < r.end);
        this.stops = ranges.map(r => activeDestination(active, r, this.stationNames));
        this.current = index < 0 ? null : activeDestination(active, ranges[index], this.stationNames, execution.nextStepIndex);
        this.pickupSpot = index < 0 ? null : bikePickupGate(active, ranges[index])?.position ?? null;
        const next = this.stops[index + 1];
        this.following = next !== undefined && next.range.phase === this.current?.range.phase ? next : null;
        this.progressLabel = destinationProgressLabel(execution.steps, execution.nextStepIndex);
      } else {
        this.parkingGate = null; this.returnGate = null; this.pickupSpot = null; this.closeGateEditor();
        this.current = null; this.following = null; this.stops = []; this.routeOpen = false;
        this.offer = null; this.change = null; this.comparingChange = false;
        if (this.offerTimer !== undefined) clearTimeout(this.offerTimer);
      }
      this.tripRevision = active && active.tripId === facts.tripId ? facts.revision : '';
      this.active = active;
    } catch (error) { if (revision !== this.loadRevision) return; this.errorText = (error as Error).message; }
    this.loaded = true;
  }
  private reviewChange(open: boolean): void {
    this.comparingChange = open;
    this.scroller.scrollTo({ xOffset: 0, yOffset: 0 });
  }
  private async decideChange(accept: boolean): Promise<void> {
    const offer = this.offer;
    if (this.busy || offer === null) return;
    this.busy = true; this.note = ''; this.errorText = '';
    try {
      if (accept) {
        await journeyServiceV2.acceptRouteOffer(offer);
        this.routeOpen = false;
        this.note = '已切换，接下来按新路线走。';
      } else {
        await journeyServiceV2.dismissRouteOffer(offer);
      }
      pilotMetrics.record('route_offer_decision', accept ? 'accepted' : 'declined');
      this.reviewChange(false);
    } catch (error) { this.errorText = (error as Error).message; }
    await this.load();
    this.busy = false;
  }
  private showRoute(open: boolean): void {
    this.managing = false;
    this.routeOpen = open;
    this.returnSide = this.current?.range.phase !== 'outbound';
    this.scroller.scrollTo({ xOffset: 0, yOffset: 0 });
  }
  private changeSide(returnSide: boolean): void {
    this.returnSide = this.active?.remainingOnly === true || returnSide;
    this.scroller.scrollTo({ xOffset: 0, yOffset: 0 });
  }
  private openGateEditor(): void {
    this.closeGateEditor();
    this.editingGate = true;
    this.scroller.scrollTo({ xOffset: 0, yOffset: 0 });
  }
  private closeGateEditor(): void {
    this.markRevision++;
    this.locatingGate = false;
    this.editingGate = false;
    this.gateText = '';
    this.gateHint = '';
    this.markedSpot = null;
    this.nearbyGates = [];
  }
  private async locateGate(): Promise<void> {
    const prompt = this.parkingGate;
    if (prompt === null || this.locatingGate || this.busy) return;
    const request = ++this.markRevision;
    this.locatingGate = true;
    this.gateHint = '';
    try {
      const result = await markBikeParkingSpot(prompt.station);
      if (request !== this.markRevision) return;
      this.markedSpot = result.spot;
      this.nearbyGates = result.options;
      this.gateHint = result.options.length > 0 ? '选择停车一侧的站口。' :
        result.lookupFailed ? '站口查询失败，可手填或只记位置。' : '附近未找到站口，可手填或只记位置。';
    } catch (error) {
      if (request !== this.markRevision) return;
      this.gateHint = this.markedSpot === null ? '暂未取得当前位置。可以输入站口，或跳过记录。' :
        '本次定位失败，仍可保存刚才标记的位置。';
    } finally {
      if (request === this.markRevision) this.locatingGate = false;
    }
  }
  private async viewMarkedSpot(): Promise<void> {
    const spot = this.returnGate?.position ?? this.pickupSpot;
    if (!spot) return;
    const tick = this.loadRevision;
    const current = (): boolean => this.visible && tick === this.loadRevision && recovery.isForeground();
    try {
      await recovery.guard();
      if (current()) {
        await viewBikeParkingSpot(spot, current);
        pilotMetrics.record('parking_viewed', 'execution');
      }
    }
    catch (_) { if (current()) this.errorText = '暂未能在地图中打开停车位置。'; }
  }
  private saveGate(): void {
    const gate = normalizeGateLabel(this.gateText);
    if (this.gateText.trim() && !gate) {
      this.gateHint = '请填写一个站口，例如 2号口 或 A1口。';
      return;
    }
    if (!gate && !this.markedSpot) return;
    const choice: BikeGateChoice = { gate: gate, position: this.markedSpot ?? undefined };
    this.complete(choice);
  }
  private async complete(gate?: BikeGateChoice): Promise<void> {
    if (this.busy || this.active === null || this.current === null) return;
    this.busy = true; this.errorText = ''; this.note = '';
    try {
      const active = this.active;
      await recovery.guard();
      if (this.visible && active === this.active) {
        const skipped = !!this.parkingGate && !gate;
        await journeyServiceV2.completeDestination(active.tripId, active.execution.plan.id, active.execution.nextStepIndex, gate);
        if (skipped) pilotMetrics.record('parking_skipped', 'bike');
      }
      this.closeGateEditor();
    } catch (error) { this.errorText = (error as Error).message; }
    await this.load();
    this.busy = false;
  }
  private async navigate(option: StageNavigation): Promise<void> {
    const displayed = this.active;
    if (this.busy || !this.visible || !displayed || !this.current) return;
    const tick = this.loadRevision;
    const run = ++this.mapRun;
    const current = (): boolean => this.visible && tick === this.loadRevision && run === this.mapRun;
    this.busy = true; this.errorText = ''; this.note = '';
    try {
      await recovery.guard();
      if (!current()) return;
      const result = await journeyServiceV2.openMap(option.step, displayed, current);
      if (current()) this.note = result;
    } catch (error) {
      if (current()) {
        this.errorText = (error as Error).message;
        this.scroller.scrollTo({ xOffset: 0, yOffset: 0 });
      }
    } finally {
      if (run === this.mapRun) this.busy = false;
    }
  }
  private errandLabel(active: ActiveJourneyV2): string {
    const step = active.execution.steps.find(s => s.kind === 'errand');
    return step ? instructionPlaceName(step.to, this.stationNames) : routePlaceText(active.errandName);
  }
  private async copy(): Promise<void> {
    if (this.current === null) return;
    try {
      const tick = this.loadRevision;
      await recovery.guard();
      if (tick !== this.loadRevision || !this.visible || !this.current) return;
      const text = this.current.instruction;
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text));
      this.note = '已复制当前目的地和走法';
    } catch (error) { this.errorText = (error as Error).message; }
  }
  private async abandon(): Promise<void> {
    if (this.busy || !this.active) return;
    if (!this.tripRevision) { this.errorText = '行程已变化，请重新核对。'; return; }
    const tick = this.loadRevision;
    this.busy = true;
    this.errorText = '';
    try {
      const ended = await confirmTripEnd(this.getUIContext(), this.tripRevision, () => this.visible && tick === this.loadRevision);
      if (ended && this.visible) {
        try { await router.replaceUrl({ url: 'pages/Index' }); }
        catch (_) { this.errorText = '行程已结束，请返回首页。'; }
      }
    } catch (error) {
      if (tick === this.loadRevision) this.errorText = '未能确认行程已结束，请重新核对。' + (error as Error).message;
    } finally { if (tick === this.loadRevision) this.busy = false; }
  }
  private home(): void { router.replaceUrl({ url: 'pages/Index' }); }

  private leave(): void {
    if (!this.busy && !this.onBackPress()) this.home();
  }

  private confirmStop(): void {
    const gate = this.parkingGate?.plannedGate;
    if (gate) this.complete({ gate: gate } as BikeGateChoice);
    else this.complete();
  }

  @Builder
  stop(label: string, stage: DestinationStage | null) {
    Column({ space: 6 }) {
      if (label) { Text(label).fontSize(14).lineHeight(21).fontColor(TripStyle.accent).width('100%') }
      if (stage !== null) {
        StagePath({ lines: stage.lines })
      } else {
        Text('到这里就完成行程').fontSize(17).fontColor(TripStyle.ink).width('100%')
      }
    }.width('100%').padding(12).backgroundColor(TripStyle.surface).borderRadius(12)
  }

  private markLabel(prompt: BikeGatePrompt): string {
    const first = this.nearbyGates[0];
    if (first && chineseName(prompt.station.name) && first.distanceM + (this.markedSpot?.accuracyM ?? Infinity) <= 150) {
      return '近' + displayStation(prompt.station.name) + first.label + '（请核对站口）';
    }
    return '已定位，未核实附近地名';
  }

  @Builder
  gateForm(prompt: BikeGatePrompt) {
    Column({ space: 12 }) {
      Text(displayStation(prompt.station.name) + '哪个口？')
        .fontSize(22).lineHeight(31).fontWeight(FontWeight.Bold).fontColor(TripStyle.ink).width('100%')
      TextInput({ text: this.gateText, placeholder: '如 2 号口或 A1 口' })
        .constraintSize({ minHeight: 50 }).maxLength(24).width('100%').fontSize(16)
        .backgroundColor(TripStyle.bg).fontColor(TripStyle.ink).placeholderColor(TripStyle.muted)
        .onChange((value: string) => { this.gateText = value; })
        .enterKeyType(EnterKeyType.Done)
        .onSubmit(() => this.getUIContext().getFocusController().clearFocus())
      Text('可手填。查站口会立即发送位置给华为地图。')
        .fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%')
      TripButton({ label: this.locatingGate ? '正在定位…' : this.markedSpot ? '重新定位并查站口' : '定位并查站口',
        kind: 'secondary', available: !this.busy && !this.locatingGate, action: () => this.locateGate() })
      if (this.markedSpot) {
        Text(this.markLabel(prompt) + '  ' + fixHint(this.markedSpot.capturedAtMs, this.markedSpot.accuracyM))
          .width('100%').fontSize(16).lineHeight(24).fontColor(TripStyle.ink)
      }
      if (this.gateHint) { TripNotice({ message: this.gateHint }) }
      ForEach(this.nearbyGates, (gate: BikeGateOption) => {
        TripButton({ label: (this.gateText === gate.label ? '✓ 已选  ' : '') + gate.label + ' · 约' + journeyMeters(gate.distanceM),
          kind: this.gateText === gate.label ? 'secondary' : 'plain', available: !this.locatingGate && !this.busy,
          action: () => { this.gateText = gate.label; } })
      }, (gate: BikeGateOption) => gate.label)
    }.width('100%').padding(12).backgroundColor(TripStyle.surface).borderRadius(12)
    Text('站口和定位会过期。确认停车后，可在「行程选项」→「找车和调整行程」添加备注。')
      .fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%')
    TripButton({ label: '已停好，不记录', kind: 'plain', available: !this.busy, action: () => this.complete() })
  }

  @Builder
  remainingRoute(active: ActiveJourneyV2) {
    if (!active.remainingOnly) {
      Row({ space: 8 }) {
        TripButton({ label: this.returnSide ? '去程' : '✓ 去程', kind: this.returnSide ? 'plain' : 'secondary',
          action: () => this.changeSide(false) }).layoutWeight(1)
        TripButton({ label: this.returnSide ? '✓ 返程' : '返程', kind: this.returnSide ? 'secondary' : 'plain',
          action: () => this.changeSide(true) }).layoutWeight(1)
      }.width('100%')
    }
    Text(active.remainingOnly ? '已办完，只看剩下的路' : (this.returnSide ? '从' : '前往') + this.errandLabel(active) + (this.returnSide ? '出发' : ''))
      .fontSize(16).lineHeight(24).fontColor(TripStyle.muted).width('100%')
    if (!this.stops.some(s => s.range.phase === (this.returnSide ? 'return' : 'outbound'))) {
      TripNotice({ message: this.returnSide ? '没有返程路段。' : '没有去程路段。' })
    }
    ForEach(this.stops.filter(s => s.range.phase === (this.returnSide ? 'return' : 'outbound')),
      (s: DestinationStage) => { this.stop('', s) }, (s: DestinationStage) => s.range.start.toString())
  }
  private afterArrival(stage: DestinationStage): string {
    return stage.pickupHint ? '接着' + stage.pickupHint : '之后去  ' + stage.destination;
  }

  private manage(open: boolean): void {
    if (this.busy) return;
    this.managing = open;
    this.scroller.scrollTo({ xOffset: 0, yOffset: 0 });
  }

  @Builder
  management() {
    Column() {
      TripRow({ label: '整趟路线', icon: 'route', action: () => this.showRoute(true) })
      Divider().color(TripStyle.line)
      TripRow({ label: '找车和调整行程', icon: 'parking', action: () => openRecovery() })
      Divider().color(TripStyle.line)
      TripRow({ label: '复制走法到剪贴板', icon: 'note', action: () => this.copy() })
      Divider().color(TripStyle.line)
      TripRow({ label: '返回首页', icon: 'home', action: () => this.home() })
    }.width('100%').padding({ left: 16, right: 16 }).backgroundColor(TripStyle.surface).borderRadius(12)
    if (this.note) { TripNotice({ message: this.note }) }
    TripButton({ label: '提前结束行程', icon: 'end', kind: 'danger', action: () => this.abandon() })
  }

  @Builder
  nextStop(active: ActiveJourneyV2, stage: DestinationStage) {
    Column({ space: 14 }) {
      StagePath({ lines: stage.lines, current: true })
      if (this.following !== null && !this.returnGate) {
        Divider().color(TripStyle.line)
        Row({ space: 10 }) {
          Text(this.afterArrival(this.following)).fontSize(15).lineHeight(22).fontColor(TripStyle.muted).layoutWeight(1)
          if (this.following.pickupHint) {
            TripLink({ label: '找车', icon: 'parking', available: !this.busy, action: () => openRecovery() })
          }
        }.width('100%')
      }
    }.width('100%').padding(16).backgroundColor(TripStyle.surface).borderRadius(12)
    if (stage.navigation.length > 0 && (this.returnGate?.position || this.pickupSpot !== null)) {
      Text('查看车位会将停车标记发给花瓣地图').fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%')
      TripButton({ label: '在花瓣地图查看车位', icon: 'pin', kind: 'secondary', available: !this.busy, action: () => this.viewMarkedSpot() })
    }
    if (this.parkingGate) {
      TripButton({ label: this.parkingGate.plannedGate ? '改站口或记车位' : '记站口或车位', icon: 'parking', kind: 'secondary',
        available: !this.busy, action: () => this.openGateEditor() })
    } else if (stage.range.end < active.execution.steps.length && (stage.hasVehicle || this.returnGate || this.pickupSpot)) {
      TripLink({ label: '查看或补记车位', icon: 'parking', available: !this.busy, action: () => openRecovery() })
    }
    if (this.change) {
      TripButton({ label: this.change.headline + ' · 比较走法', kind: 'secondary', available: !this.busy, action: () => this.reviewChange(true) })
    }
    if (this.note) { TripNotice({ message: this.note }) }
    if (active.execution.nextStepIndex < active.execution.steps.length && stage.range.end === active.execution.steps.length) {
      Row({ space: 8 }) {
        Text('人和车都到位后再确认').fontSize(15).lineHeight(23).fontColor(TripStyle.ink).layoutWeight(1)
        TripLink({ label: stage.hasVehicle ? '核对车位和行程' : '调整行程', available: !this.busy, action: () => openRecovery() })
      }.width('100%')
    }
  }

  private mapIcon(option: StageNavigation): string {
    const step = option.step;
    if (step.kind === 'walk') return 'walk';
    if (step.kind === 'drive') return 'car';
    if (step.kind === 'ebike') return 'bike';
    return step.transit?.mode === 'bus' ? 'bus' : 'train';
  }

  @Builder
  mapActions() {
    if (this.current !== null && this.current.navigation.length > 0) {
      Text('花瓣地图将接收本段起终点和出行方式')
        .fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%').textAlign(TextAlign.Center)
      Row({ space: 8 }) {
        ForEach(this.current.navigation, (option: StageNavigation) => {
          TripButton({ label: this.current?.navigation.length === 1 ? '花瓣地图 · ' + option.label : option.label,
            icon: this.mapIcon(option), available: !this.busy, action: () => this.navigate(option) }).layoutWeight(1)
        }, (option: StageNavigation) => JSON.stringify(option))
      }.width('100%')
    } else if (this.returnGate?.position || this.pickupSpot !== null) {
      Text('查看车位会将停车标记发给花瓣地图')
        .fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%').textAlign(TextAlign.Center)
      TripButton({ label: '在花瓣地图查看车位', icon: 'pin', available: !this.busy, action: () => this.viewMarkedSpot() })
    }
  }

  build() {
    Column({ space: 10 }) {
      TripHeader({ title: this.managing ? '行程选项' : this.editingGate ? '记录停车位置' : this.comparingChange ? '比较接下来的走法' :
        this.routeOpen ? '本次路线' : this.current !== null ? this.progressLabel : '本次行程', back: () => this.leave(),
        extraLabel: this.current && !this.managing && !this.routeOpen && !this.editingGate && !this.comparingChange ? '行程选项' : '',
        extraAction: () => this.manage(true) })
      Scroll(this.scroller) {
        Column({ space: 10 }) {
          if (this.errorText) { TripNotice({ message: this.errorText, kind: 'error' }) }
          if (this.active !== null && this.current !== null && this.active.status === 'running') {
            if (this.managing) {
              this.management()
            } else if (this.editingGate && this.parkingGate !== null) {
              this.gateForm(this.parkingGate)
            } else if (this.comparingChange && this.change !== null) {
              Text(this.change.gain).fontSize(22).lineHeight(31).fontWeight(FontWeight.Bold).fontColor(TripStyle.accent).width('100%')
              if (this.change.sameStops) {
                this.stop('两条走法先到同一地点', this.change.current)
              } else {
                this.stop('当前走法', this.change.current)
                this.stop('新走法', this.change.alternative)
              }
              TripNotice({ message: '你还在「' + this.change.checkpoint + '」吗？离开后请继续原路线。' })
              TripButton({ label: '继续原路线', kind: 'secondary', available: !this.busy, action: () => this.decideChange(false) })
            } else if (this.routeOpen) {
              this.remainingRoute(this.active)
            } else {
              ForEach([this.current], (stage: DestinationStage) => {
                this.nextStop(this.active!, stage)
              }, (stage: DestinationStage) => JSON.stringify(stage))
            }
          } else if (this.loaded) {
            TripNotice({ message: this.outcome || '当前没有可直接继续的步骤。可以查看行程记录，核对停车位置。' })
            TripButton({ label: '查看行程记录', kind: 'secondary', action: () => openRecovery() })
          }
        }.width('100%').padding({ bottom: 12 })
      }.layoutWeight(1).width('100%').align(Alignment.Top)
      if (this.current !== null && this.active?.status === 'running') {
        if (this.managing) {
          TripButton({ label: '返回当前步骤', action: () => this.manage(false) })
        } else if (this.editingGate && this.parkingGate !== null) {
          TripButton({ label: this.markedSpot !== null && !this.gateText.trim() ? '已停好，只记位置' : '已停好，保存',
            available: !this.busy && !this.locatingGate && (this.gateText.trim().length > 0 || this.markedSpot !== null),
            action: () => this.saveGate() })
        } else if (this.comparingChange && this.change !== null) {
          TripButton({ label: '我还在这里，切换走法', available: !this.busy, action: () => this.decideChange(true) })
        } else if (this.routeOpen) {
          TripButton({ label: '返回当前步骤', action: () => this.showRoute(false) })
        } else {
          this.mapActions()
          TripButton({ label: this.busy ? '处理中…' : this.parkingGate?.plannedGate ?
            '确认停在' + this.parkingGate?.plannedGate + '附近' : this.current.confirm,
            kind: this.current.navigation.length || this.returnGate?.position || this.pickupSpot !== null ? 'secondary' : 'primary',
            available: !this.busy, action: () => this.confirmStop() })
        }
      } else if (this.loaded) {
        TripButton({ label: '返回首页', action: () => this.home() })
      }
    }.padding({ left: 16, right: 16, top: 8, bottom: 12 }).width('100%').height('100%').backgroundColor(TripStyle.bg)
  }
}
