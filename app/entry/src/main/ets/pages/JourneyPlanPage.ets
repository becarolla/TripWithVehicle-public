import { pilotMetrics, planMode } from '../application/PilotMetrics';
import { FeedbackPanel } from '../components/FeedbackPanel';
import { pilotDiagnostic } from '../application/PilotDiagnostic';
import { markVisible } from '../application/PilotPlanning';
import { savedPlaceLabel } from '../components/Format';
import { TripStyle, TripButton, TripHeader, TripNotice, TripIcon, TripFold } from '../components/TripUI';
import { StagePath } from '../components/StagePath';
import { recovery } from '../application/RecoveryService';
import { verifyPage, openRecovery } from '../components/PageAccess';
import { router } from '@kit.ArkUI';
import { JourneyPlan, Point } from '@trip/planner-core';
import { journeyServiceV2, roadsideStops, SavedJourneyV2, JourneyPlanningState, RECONFIRM_JOURNEY } from '../application/JourneyServiceV2';
import { tripService } from '../application/TripService';
import { journeyPlaceNames, profilePlaceName, routeLabelKey, instructionPlaceName, journeyMeters, comparisonTimes, journeyTripTime, stageText, noPlanMessage,
  FinalStop, JourneyOverview, journeyOverview } from '../components/JourneyText';

import { DestinationStage, destinationRanges, describeDestination } from '../components/DestinationStages';

interface JourneyCard {
  id: string;
  time: string;
  walk: string;
  transfers: string;
  hasTransit: boolean;
  operations: number;
  overview: JourneyOverview;
  tradeoff: string;
  longestWalk: string;
  canStart: boolean;
  noSteps: boolean;
  conditions: string[];
  outbound: DestinationStage[];
  returning: DestinationStage[];
  errand: string;
  outboundTime: string;
  returnTime: string;
  roundTripDifference: string;
  directDrive: string;
}

interface PlanPageParams {
  planningTripId?: string;
  planningRunId?: number;
  fromHistory?: boolean;
}

@Entry
@Component
struct JourneyPlanPage {
  @State cards: JourneyCard[] = [];
  @State coverageNote: string = '';
  @State busy: boolean = false;
  @State busyText: string = '';
  @State comparing: boolean = false;
  @State early: boolean = false;
  @State moreChoices: boolean = false;
  @State errorText: string = '';
  @State tripSummary: string = '';
  @State errandName: string = '';
  @State timeBasis: string = '';
  @State revision: number = 0;
  @State selectedId: string = '';
  @State routeOpen: boolean = false;
  @State returnSide: boolean = false;
  @State notesOpen: boolean = false;
  @State resumePage: string = '';
  @State recheckInputs: boolean = false;
  @State remaining: boolean = false;
  @State replacing: boolean = false;
  @State settled: string = '';
  @State drivingReference: string = '';
  @State question: string = '';
  private askedPlan: string = '';
  private askParking: boolean = false;
  private stop: (() => void) | null = null;
  private saved: SavedJourneyV2 | null = null;
  private openingConfirmation: boolean = false;
  private fullResult: SavedJourneyV2 | null = null;
  private targetTrip: string = '';
  private runId: number = 0;
  private displayedRun: number = 0;
  private visit: number = 0;
  private unsubscribe: (() => void) | null = null;
  private homeId?: string;
  private workId?: string;
  private localLabels: Map<string, string> = new Map<string, string>();
  private scroller: Scroller = new Scroller();
  private revealDetails: boolean = false;
  private historical: boolean = false;
  private lastViewed: string = '';
  private started: boolean = false;
  private leaving: boolean = false;
  @State issue: string = '';

  private readyCount(): string {
    const n = this.cards.filter(item => item.canStart && !item.noSteps).length;
    return n === 0 ? 'zero' : n === 1 ? 'one' : 'many';
  }

  private visibleResult(): void {
    const saved = this.saved;
    if (!saved?.calculationId || this.historical || this.resumePage || this.recheckInputs ||
      (this.comparing && !this.early) || this.question || this.routeOpen) return;
    const phase = saved.journey.preview ? 'early' : 'final';
    const key = saved.calculationId + '.' + phase;
    if (key === this.lastViewed) return;
    this.lastViewed = key;
    const ready = this.readyCount();
    pilotMetrics.record('plan_view', ready + '.' + phase);
    if (ready !== 'zero') markVisible(saved.calculationId);
  }

  private modeFor(id: string): string {
    const plan = this.saved?.journey.result.plans.find(item => item.id === id);
    return plan ? planMode(plan) : 'other';
  }

  private noteIssue(fallback: string): void {
    if (!pilotDiagnostic.summary('compare')) pilotDiagnostic.capture('compare', fallback);
    this.issue = pilotDiagnostic.summary('compare');
  }

  private toggleDetails(): void {
    this.notesOpen = !this.notesOpen;
    if (this.notesOpen) pilotMetrics.record('plan_details_view', this.modeFor(this.selectedId));
    this.revealDetails = this.notesOpen;
  }

  private revealExpandedContent(): void {
    if (!this.revealDetails) return;
    this.revealDetails = false;
    if (this.notesOpen && !this.routeOpen && !this.question) this.scroller.scrollEdge(Edge.Bottom);
  }

  onBackPress(): boolean {
    if (this.question) { this.question = ''; return true; }
    if (!this.routeOpen) {
      if (this.saved && !this.leaving && !this.started && !this.resumePage && !this.historical) {
        this.leaving = true;
        pilotMetrics.record('plan_back_edit', this.readyCount());
        pilotMetrics.record('plan_abandoned', this.readyCount());
      }
      return false;
    }
    this.showDirection(false, false);
    return true;
  }
  private showDirection(open: boolean, returning: boolean): void {
    if (open && (!this.routeOpen || (this.remaining || returning) !== this.returnSide)) {
      pilotMetrics.record('route_steps_view', this.remaining || returning ? 'return' : 'outbound');
    }
    this.routeOpen = open;
    this.returnSide = this.remaining || returning;
    this.scroller.scrollTo({ xOffset: 0, yOffset: 0 });
  }
  onPageShow(): void {
    const args = router.getParams() as PlanPageParams;
    if (!this.targetTrip && args?.planningTripId) {
      this.historical = !!args.fromHistory;
      this.targetTrip = args.planningTripId;
      this.runId = args.planningRunId ?? 0;
    }
    this.stop?.();
    this.stop = recovery.subscribe(() => this.refresh());
    this.refresh();
  }
  private reset(): void {
    this.localLabels.clear();
    this.visit++;
    this.unsubscribe?.(); this.unsubscribe = null;
    this.saved = null; this.fullResult = null; this.cards = []; this.coverageNote = ''; this.notesOpen = false; this.revealDetails = false;
    this.early = false; this.moreChoices = false; this.comparing = false; this.busy = false;
    this.tripSummary = ''; this.errandName = ''; this.selectedId = ''; this.errorText = ''; this.issue = ''; this.drivingReference = '';
    this.question = ''; this.askedPlan = ''; this.resumePage = ''; this.routeOpen = false;
    this.remaining = false; this.replacing = false; this.settled = ''; this.displayedRun = 0;
    this.busyText = ''; this.recheckInputs = false; this.openingConfirmation = false;
  }
  private refresh(): void {
    this.reset();
    if (recovery.isForeground()) this.load(this.visit);
  }
  onPageHide(): void {
    this.stop?.(); this.stop = null;
    this.reset();
  }
  private async load(visit: number): Promise<void> {
    try {
      await verifyPage();
      if (visit !== this.visit) return;
      const active = await journeyServiceV2.active();
      if (visit !== this.visit) return;
      if (active !== null && active.status === 'running') {
        this.resumePage = 'pages/JourneyExecutePage';
      } else {
        const legacy = await tripService.getActiveTrip();
        if (visit !== this.visit) return;
        this.resumePage = legacy.ok && legacy.data !== null && legacy.data.progress.state === 'running' ? 'pages/ExecutePage' : '';
      }
      const current = journeyServiceV2.planningState();
      const saved = current !== null && current.tripId === this.targetTrip && current.saved !== null
        ? current.saved : await journeyServiceV2.load();
      const labels = await journeyServiceV2.displayLabels(saved?.journey.input.points ?? []);
      if (visit !== this.visit) return;
      this.localLabels = labels;
      const profileResult = await tripService.loadProfile();
      if (visit !== this.visit) return;
      if (saved?.recoveryRevision) {
        const facts = await recovery.read();
        if (visit !== this.visit) return;
        if (facts.revision !== saved.recoveryRevision) {
          this.reset(); this.errorText = '原行程已变化，请重新核对余程。'; return;
        }
        this.resumePage = '';
      }
      const recheck = saved !== null && !saved.recoveryRevision && !this.resumePage && await journeyServiceV2.needsConfirmation(saved);
      if (visit !== this.visit) return;
      this.recheckInputs = recheck;
      const profile = profileResult.ok ? profileResult.data : null;
      this.homeId = profile?.homePlaceId;
      this.workId = profile?.workPlaceId;
      // Read the latest result immediately after subscribing, once the page
      // has its local labels and knows whether this trip can still be started.
      this.unsubscribe = journeyServiceV2.subscribePlanning((state: JourneyPlanningState) => {
        if (visit === this.visit) this.updatePlanning(state);
      });
      const state = journeyServiceV2.planningState();
      if (!this.targetTrip) this.targetTrip = saved?.tripId ?? state?.tripId ?? '';
      if (state !== null && state.tripId === this.targetTrip && state.runId >= this.runId) {
        if (state.saved === null && this.saved === null && saved?.tripId === this.targetTrip) this.present(saved);
        this.updatePlanning(state);
      } else if (saved !== null && saved.tripId === this.targetTrip) {
        this.comparing = false;
        this.early = false;
        this.present(saved);
      } else {
        this.errorText = '没有找到这趟行程，请返回首页查看最近方案。';
      }
    } catch (error) { if (visit === this.visit) this.errorText = (error as Error).message; }
  }

  private updatePlanning(state: JourneyPlanningState): void {
    if (state.tripId !== this.targetTrip || state.runId < this.runId) return;
    if (state.saved && (state.saved.tripId !== this.targetTrip || (state.phase === 'complete' && state.saved.journey.preview))) return;
    const changed = state.runId !== this.runId;
    const current = this.fullResult ?? this.saved;
    if (state.phase === 'early') {
      if (!state.saved?.journey.preview || this.leaving || this.started) return;
      // Only expand the current preview. A late first card must not replace
      // a comparison, a failed round or the published final result.
      if (!changed && this.displayedRun === state.runId && current &&
        (!this.early || state.saved.calculationId !== current.calculationId ||
          state.saved.journey.presentations.length <= current.journey.presentations.length ||
          !state.saved.journey.presentations.some(view => view.planId === this.selectedId))) return;
    }
    if (!changed && this.displayedRun === state.runId && current?.calculationId && state.phase === 'complete') {
      if (!state.saved || state.saved.calculationId !== current.calculationId) return;
      // A second completion only supplies a read-only estimate. Keep the
      // displayed object used by start(), the selection and all open details.
      if (current === state.saved && !current.journey.preview) {
        if (!this.moreChoices && current.journey.result.directDrive?.complete === false &&
          !this.busy && !this.started && !this.leaving) {
          this.drivingReference = this.drivingNote(current);
        }
        return;
      }
    }
    this.runId = state.runId;
    if (changed) {
      this.early = false;
      this.moreChoices = false;
      this.fullResult = null;
      this.drivingReference = '';
    }
    this.comparing = state.phase === 'planning' || state.phase === 'early';
    if (state.phase === 'planning') return;
    if (state.phase === 'failed') {
      if (state.saved !== null) {
        this.present(state.saved, this.displayedRun === state.runId);
        this.displayedRun = state.runId;
      }
      this.early = false;
      this.noteIssue('other');
      this.errorText = state.saved?.journey.preview === true ? '其他路线暂不可用，可按当前方案出发。' : state.error;
      return;
    }
    if (state.saved === null) return;
    if (state.phase === 'early') {
      this.early = true;
      this.errorText = '';
      this.present(state.saved, this.displayedRun === state.runId);
    } else if ((this.early || this.moreChoices) && this.displayedRun === state.runId &&
      !state.saved.journey.presentations.some(view => view.planId === this.selectedId)) {
      // 用户正在查看的首条路线可能没有进入最终推荐，仍可按原路线开始。
      this.early = false;
      this.fullResult = state.saved;
      this.moreChoices = true;
    } else {
      this.early = false;
      this.moreChoices = false;
      this.fullResult = null;
      this.present(state.saved, this.displayedRun === state.runId);
    }
    this.displayedRun = state.runId;
  }
  private showAllChoices(): void {
    if (this.fullResult === null) return;
    this.showDirection(false, false);
    this.moreChoices = false;
    this.present(this.fullResult, false);
    this.fullResult = null;
  }
  private drivingNote(saved: SavedJourneyV2): string {
    const reference = saved.journey.result.directDrive;
    if (!reference || saved.journey.preview || this.historical || this.replacing || this.remaining || this.resumePage || this.recheckInputs ||
      !saved.journey.input.vehicles?.some(v => v.kind === 'car') || this.cards.some(card => !!card.directDrive) ||
      !Number.isFinite(reference.drivingSec) || reference.drivingSec <= 0) return '';
    const drive = journeyTripTime(reference.drivingSec);
    const label = '参考 · 直接开车往返约';
    if (reference.complete) {
      if (!reference.parkingConfirmed || !Number.isFinite(reference.roundTripSec) || reference.roundTripSec < reference.drivingSec) return '';
      return label + journeyTripTime(reference.roundTripSec) + '，其中开车约' + drive;
    }
    if (reference.roundTripSec !== reference.drivingSec) return '';
    return label + drive + '，仅计行车，停车未核实' +
      (saved.journey.input.returnDepartureSec === undefined ? '，按最早返程估算' : '');
  }
  private present(saved: SavedJourneyV2, keepSelection: boolean = true): void {
    this.question = '';
    const expanding = keepSelection && this.saved?.journey.preview && this.saved.calculationId === saved.calculationId;
    this.saved = saved;
    this.replacing = !!saved.recoveryRevision;
    this.remaining = saved.journey.input.startPhase === 'return';
    this.settled = (saved.settledVehicles ?? []).map(v => (v.kind === 'car' ? '汽车' : '电瓶车') +
      '已归位' + (v.goal ? ' · ' + savedPlaceLabel(v.goal) : '')).join('，');
    if (this.replacing) this.resumePage = '';
    const input = saved.journey.input;
    const display = (p: Point): string => this.localLabels.get(routeLabelKey(p)) || profilePlaceName(p, this.homeId, this.workId) || '选定位置';
    this.errandName = this.remaining ? '' : display(input.errand);
    this.tripSummary = display(input.origin) + ' → ' +
      (this.remaining ? '' : display(input.errand) + ' → ') + display(input.personGoal);
    this.timeBasis = saved.journey.result.comparisonTimeBasis === 'travelWithEvents'
      ? '含取车和停车，不含办事和未知等待' : '不含取车、停车、办事和未知等待';
    const cards: JourneyCard[] = [];
    const wholeTrip = !this.remaining && !this.replacing;
    // Retain the positions of existing cards while alternatives arrive.
    // Compute numbered comparisons in display order without changing the
    // order of the planner's snapshot used for execution or storage.
    const choices = saved.journey.presentations.slice();
    if (expanding) {
      const order = this.cards.map(card => card.id);
      const rank = (id: string): number => order.includes(id) ? order.indexOf(id) : order.length;
      choices.sort((a, b) => rank(a.planId) - rank(b.planId));
    }
    const comparisonReference = choices.every(view => view.canStart) ? '比最快方案' : '比最快可出发方案';
    for (const view of choices) {
      const plan = saved.journey.result.plans.find((p: JourneyPlan) => p.id === view.planId);
      if (plan === undefined) continue;
      const times = comparisonTimes(view, choices);
      const direct = wholeTrip && view.directDrive?.complete &&
        view.directDrive.planId === plan.id ? view.directDrive : undefined;
      const differences: string[] = [];
      const referenceTime = choices.find(item => item.planId === view.referencePlanId)?.comparedTimeSec;
      if (view.comparedTimeSec !== null && referenceTime !== null && referenceTime !== undefined &&
        !(wholeTrip && choices.some(item => item.roundTripDifference))) {
        const minutes = Math.ceil(view.comparedTimeSec / 60) - Math.ceil(referenceTime / 60);
        if (minutes !== 0) differences.push(comparisonReference + (minutes < 0 ? '省' : '多') + Math.abs(minutes).toString() + '分钟');
      }
      if (view.difference.walkingM !== null && Math.round(Math.abs(view.difference.walkingM)) !== 0) differences.push(
        (differences.length === 0 ? comparisonReference : '') + (view.difference.walkingM < 0 ? '少走' : '多走') +
          journeyMeters(Math.abs(view.difference.walkingM)));
      const roadside = roadsideStops(saved.journey, plan);
      const names = journeyPlaceNames(plan, saved.journey.candidates.stations, saved.journey.candidates.parking,
        this.homeId, this.workId, this.localLabels);
      const stages = destinationRanges(view.steps).map(range => describeDestination(view.steps, range, plan, names, roadside));
      cards.push({ id: plan.id, time: (view.comparedTimeSec === null ? '' : '约') + journeyTripTime(view.comparedTimeSec),
        overview: journeyOverview(saved.journey, plan, roadside, names),
        tradeoff: differences.join('，'), longestWalk: journeyMeters(plan.totals.longestWalkM),
        hasTransit: plan.actions.some(a => a.kind === 'travel' && a.mode === 'transit'),
        walk: this.walkLabel(plan), transfers: plan.totals.transitTransfers === null
          ? '未提供' : plan.totals.transitTransfers.toString() + '次',
        operations: plan.totals.vehicleOperations, canStart: view.canStart, noSteps: plan.actions.length === 0,
        conditions: plan.parkingClaims.map(claim => '需确认可停' + (claim.kind === 'ebike' ? '电瓶车' : '汽车') +
          '：' + instructionPlaceName(claim.point, names)),
        outbound: stages.filter(s => s.range.phase === 'outbound'),
        returning: stages.filter(s => s.range.phase === 'return'), errand: display(input.errand),
        outboundTime: wholeTrip ? times.outboundTime : '', returnTime: wholeTrip ? times.returnTime : '',
        roundTripDifference: wholeTrip && !cards.some(card => !!card.roundTripDifference) ? times.roundTripDifference : '',
        directDrive: direct ? '直接开车往返 · 其中开车约' + journeyTripTime(direct.drivingSec) : '' });
    }
    this.cards = cards;
    this.drivingReference = this.drivingNote(saved);
    if (!keepSelection || !cards.some((card: JourneyCard) => card.id === this.selectedId)) {
      this.selectedId = cards[0]?.id ?? '';
    }
    const result = saved.journey.result;
    this.coverageNote = '';
    if (!saved.journey.preview) {
      if (result.gaps.some(g => g.kind === 'route' && g.detail === '查询失败')) {
        this.coverageNote = '部分路段查询失败';
      } else if (result.gaps.some(g => g.detail === '查询失败')) {
        this.coverageNote = '部分地点查询失败';
      } else if (result.truncated || saved.journey.candidates?.truncated || result.gaps.some(g => g.kind === 'budget')) {
        this.coverageNote = '仅比较了部分走法';
      }
    }
    this.revision++;
    this.errorText = cards.length ? '' : noPlanMessage(result, input.vehicles?.length ?? 0);
    this.issue = '';
    if (this.readyCount() === 'zero' && !this.historical && !this.resumePage) this.noteIssue('noPlan');
  }
  private confirm(planId: string): void {
    const card = this.cards.find((p: JourneyCard) => p.id === planId);
    if (card === undefined) return;
    this.askedPlan = planId;
    this.scroller.scrollTo({ xOffset: 0, yOffset: 0 });
    this.askParking = true;
    this.question = '确认以下地点对这辆车可用后重新计算。不能保证实时空位。\n' + card.conditions.join('\n');
  }
  private answer(): void {
    const id = this.askedPlan;
    if (!this.question || this.busy || id !== this.selectedId) return;
    this.question = '';
    if (this.askParking) this.recalculate(id);
    else this.start(id);
  }
  private async openNewConfirmation(): Promise<void> {
    const saved = this.saved;
    if (!saved || this.openingConfirmation) return;
    if (saved.recoveryRevision) { openRecovery(); return; }
    this.openingConfirmation = true;
    pilotMetrics.record('plan_back_edit', this.readyCount());
    try {
      const session = await tripService.startPlanningSession();
      if (!session.ok) { this.errorText = '请先返回首页，确认车辆档案后再规划。'; return; }
      const input = saved.journey.input;
      const goal = input.personGoal.id;
      const goalKind = goal === saved.profileBasis?.home ? 'home' : goal === saved.profileBasis?.work ? 'work' : 'custom';
      if (this.historical) pilotMetrics.record('planning_entry', 'history');
      await router.pushUrl({ url: 'pages/ConfirmPage', params: { recentErrandId: input.errand.id,
        goalId: goal, goalKind: goalKind, vehicleIds: input.vehicles.map(v => v.id) } });
    } catch (error) { this.errorText = (error as Error).message; }
    finally { this.openingConfirmation = false; }
  }
  private async recalculate(planId?: string): Promise<void> {
    if (this.busy || this.comparing || this.saved === null || this.question) return;
    if (this.recheckInputs) { await this.openNewConfirmation(); return; }
    if (planId === undefined) pilotMetrics.record('plan_recalculate', this.readyCount() === 'zero' ? 'empty' : 'ready');
    this.historical = false;
    this.issue = '';
    pilotDiagnostic.clear();
    const displayed = this.saved;
    this.comparing = true; this.early = false;
    this.moreChoices = false; this.fullResult = null;
    this.busyText = '正在重新计算…'; this.errorText = '';
    this.showDirection(false, false); this.notesOpen = false;
    const visit = this.visit;
    try {
      const update = (stage: string, elapsedSec?: number): void => {
        if (this.visit === visit && !this.early) this.busyText = stageText(stage, elapsedSec);
      };
      if (planId === undefined) await journeyServiceV2.replan(update, displayed);
      else await journeyServiceV2.confirmParking(planId, update, displayed);
    } catch (error) {
      if (this.visit === visit && (error as Error).message === RECONFIRM_JOURNEY) {
        this.comparing = false; this.recheckInputs = true; await this.openNewConfirmation(); return;
      }
      if (this.visit === visit && (error as Error).message !== '本次规划已取消') {
        this.comparing = false;
        const state = journeyServiceV2.planningState();
        if (state?.phase !== 'failed' || state.tripId !== this.targetTrip) {
          this.noteIssue('other');
          this.errorText = (error as Error).message;
        }
      }
    }
  }
  private async start(id: string): Promise<void> {
    if (this.busy || this.saved === null || (this.comparing && !this.early)) return;
    const displayed = this.saved;
    this.busy = true; this.busyText = '正在开始行程…'; this.errorText = '';
    const tick = this.visit;
    try {
      await recovery.guard();
      if (tick !== this.visit) return;
      const expanded = displayed.journey.preview && this.saved?.journey.preview &&
        this.saved.calculationId === displayed.calculationId && this.saved.tripId === displayed.tripId;
      if ((this.saved !== displayed && !expanded) || this.selectedId !== id) {
        this.errorText = '方案已更新，请核对后再开始。';
        return;
      }
      await journeyServiceV2.start(id, displayed);
      this.started = true;
      if (tick === this.visit) await router.pushUrl({ url: 'pages/JourneyExecutePage' });
    }
    catch (error) {
      if (tick !== this.visit) return;
      if ((error as Error).message === RECONFIRM_JOURNEY) { this.recheckInputs = true; await this.openNewConfirmation(); }
      else this.errorText = (error as Error).message;
    } finally {
      if (tick === this.visit) { this.busy = false; this.busyText = ''; }
    }
  }
  private choose(card: JourneyCard): void {
    if (this.busy || (this.comparing && !this.early) || this.selectedId === card.id) return;
    this.question = '';
    const from = this.cards.findIndex(item => item.id === this.selectedId);
    const to = this.cards.findIndex(item => item.id === card.id);
    if (to < 0) return;
    if (from >= 0 && from < 3 && to < 3) {
      pilotMetrics.record('plan_switch', (from + 1).toString() + '.' + (to + 1).toString() + '.' + this.modeFor(card.id));
    }
    this.selectedId = card.id;
    this.routeOpen = false; this.returnSide = false;
    this.notesOpen = false;
  }
  private leave(): void {
    if (!this.onBackPress()) router.back();
  }

  private durationLabel(card: JourneyCard, stacked: boolean = false): string {
    const scope = this.remaining || this.replacing ? '余程' : '往返';
    return scope + (card.time === '时间待定' ? '' : '路上') + (stacked ? '\n' : '') + card.time;
  }

  private modeLabel(card: JourneyCard): string {
    const out = card.overview.outboundModes;
    const back = card.overview.returnModes;
    if (this.remaining) return back || '核对落点';
    if (!out) return back ? '返程 ' + back : '原地办事';
    if (!back) return '去程 ' + out;
    if (out === back && !this.replacing) return card.directDrive && out === '开车' ? '' : out + '往返';
    return '去 ' + out + '，回 ' + back;
  }

  private cardSpeech(card: JourneyCard, picked: boolean): string {
    const index = this.cards.findIndex(item => item.id === card.id);
    const parts: string[] = [this.cards.length > 1 ? '第' + (index + 1).toString() + '条方案' : '',
      picked ? '已选' : '点按选择', this.modeLabel(card), this.durationLabel(card),
      card.outboundTime, card.returnTime, card.directDrive, card.roundTripDifference, card.walk, this.transferHint(card),
      '取车停车共' + card.operations.toString() + '次', card.overview.pickups.join('，'),
      card.overview.returnLine ? '返程首乘' + card.overview.returnLine : '',
      card.noSteps ? '无剩余步骤' : card.canStart ? '' : '停车待确认'];
    return parts.filter(part => part.length > 0).join('，');
  }

  private walkLabel(plan: JourneyPlan): string {
    const meters = plan.totals.walkingM;
    if (meters === null) return '步行待定';
    const distance = '共走' + journeyMeters(meters);
    if (meters !== 0 || plan.totals.longestWalkM !== 0) return distance;
    // A rounded zero alone cannot establish that the route contains no walking.
    let travelled = false;
    for (const action of plan.actions) {
      if (action.kind !== 'travel') continue;
      const route = action.quote;
      if (action.mode === 'walk' || route.mode === 'walk' || !route.detailComplete || !route.includesAccessEgress ||
        route.walkingM !== 0 || route.longestWalkM !== 0 || route.missingDetails?.length !== 0 || !route.sections?.length ||
        route.sections.some(part => part.mode === 'walk')) return distance;
      travelled = true;
    }
    return travelled ? '无步行段' : distance;
  }

  private transferHint(card: JourneyCard): string {
    if (!card.hasTransit || card.transfers === '0次') return '';
    if (card.transfers === '未提供') return '换乘次数待核对';
    return (this.remaining || this.replacing ? '余程' : '往返') + '公共交通共换乘 ' + card.transfers;
  }

  private compactModes(modes: string): string[] {
    const all = modes.split(' → ').map(s => s === '骑电瓶车' ? '电瓶车' : s === '开车' ? '汽车' : s);
    return all.length > 3 ? Array.from(new Set<string>(all)) : all;
  }

  private modeIcon(name: string): string {
    if (name === '电瓶车') return 'bike';
    if (name === '汽车') return 'car';
    if (name === '地铁' || name === '铁路') return 'train';
    if (name === '公交') return 'bus';
    if (name === '步行') return 'walk';
    return 'route';
  }

  @Builder
  modes(label: string, modes: string) {
    Row({ space: 6 }) {
      if (label) { Text(label).fontSize(14).lineHeight(23).fontColor(TripStyle.muted) }
      Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
        ForEach(this.compactModes(modes), (name: string, index: number) => {
          Row({ space: 3 }) {
            if (index > 0) {
              Text(modes.split(' → ').length > 3 ? '＋' : '→').fontSize(14).fontColor(TripStyle.muted)
            }
            TripIcon({ name: this.modeIcon(name), edge: 17 })
            Text(name).fontSize(16).lineHeight(23).fontWeight(FontWeight.Medium).fontColor(TripStyle.ink)
          }.margin({ right: 3 })
        }, (name: string, index: number) => name + index.toString())
      }.layoutWeight(1)
    }.width('100%').alignItems(VerticalAlign.Top)
  }

  @Builder
  duration(value: string, picked: boolean) {
    Text() {
      ForEach(value.split(/(\d+)/), (part: string) => {
        Span(part).fontSize(/^\d+$/.test(part) ? 32 : 16)
          .fontWeight(/^\d+$/.test(part) ? FontWeight.Bold : FontWeight.Medium)
      }, (part: string, i: number) => i.toString() + part)
    }.fontColor(picked ? TripStyle.accent : TripStyle.ink).width('100%')
  }

  @Builder
  choice(card: JourneyCard, picked: boolean) {
    Column({ space: 7 }) {
      Row({ space: 8 }) {
        Column({ space: 4 }) {
          this.duration(this.durationLabel(card, true), picked)
          Text(card.walk).width('100%').fontSize(16).lineHeight(23).fontColor(TripStyle.ink)
        }.width('37%')
        Column({ space: 2 }) {
          if (card.overview.outboundModes && card.overview.returnModes && card.overview.outboundModes !== card.overview.returnModes) {
            this.modes('去', card.overview.outboundModes)
            this.modes('回', card.overview.returnModes)
          } else if (card.overview.outboundModes || card.overview.returnModes) {
            this.modes(this.remaining ? '' : card.overview.outboundModes && card.overview.returnModes ? (this.replacing ? '' : '往返') :
              card.overview.outboundModes ? '去' : '回', card.overview.outboundModes || card.overview.returnModes)
          } else {
            Text(this.modeLabel(card)).width('100%').fontSize(16).fontColor(TripStyle.ink)
          }
        }.layoutWeight(1)
        if (this.cards.length > 1) {
          if (picked) { TripIcon({ name: 'check', edge: 22 }) }
          else { Row() {}.width(17).height(17).borderRadius(9).border({ width: 1.5, color: TripStyle.muted }) }
        }
      }.width('100%')
      if (card.outboundTime && card.returnTime) {
        Flex({ wrap: FlexWrap.Wrap }) {
          Text(card.outboundTime).fontSize(16).fontWeight(FontWeight.Medium).fontColor(TripStyle.ink).margin({ right: 16 })
          Text(card.returnTime).fontSize(16).fontWeight(FontWeight.Medium).fontColor(TripStyle.ink)
        }.width('100%')
      }
      if (this.transferHint(card)) {
        Text(this.transferHint(card)).width('100%').fontSize(14).lineHeight(21).fontColor(TripStyle.muted)
      }
      if (card.directDrive) {
        Text(card.directDrive).width('100%').fontSize(15).fontColor(TripStyle.ink)
      }
      if (card.roundTripDifference) {
        Text(card.roundTripDifference).width('100%').fontSize(15).fontColor(TripStyle.accent)
      }
      ForEach(card.overview.pickups, (pickup: string) => {
        Row({ space: 6 }) {
          TripIcon({ name: 'parking', edge: 17 })
          Text(pickup).layoutWeight(1).fontSize(15).lineHeight(22).fontColor(TripStyle.ink)
        }.width('100%')
      }, (pickup: string, i: number) => i.toString() + pickup)
      if (card.noSteps || !card.canStart) {
        Text(card.noSteps ? '无剩余步骤' : '停车待确认').fontSize(15).fontColor(TripStyle.warning).width('100%')
      }
      if (card.overview.returnLine && this.cards.some(c => c.id !== card.id &&
        c.overview.returnModes === card.overview.returnModes && c.overview.returnLine !== card.overview.returnLine)) {
        Text('返程首乘 ' + card.overview.returnLine).fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%')
      }
    }.width('100%').padding(14).accessibilityGroup(true)
      .accessibilityText(this.cardSpeech(card, picked))
      .onClick(() => this.choose(card))
  }

  @Builder
  detail(card: JourneyCard) {
    Column({ space: 6 }) {
      ForEach(card.overview.arrivals, (stop: FinalStop) => {
        Row({ space: 8 }) {
          Text('终点').fontSize(14).fontColor(TripStyle.muted)
          Text(stop.place).fontSize(17).lineHeight(24).fontWeight(FontWeight.Bold).fontColor(TripStyle.ink).layoutWeight(1)
          Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.End }) {
            ForEach(stop.who.split('、'), (who: string) => {
              Text(who).fontSize(15).lineHeight(23).fontColor(TripStyle.ink).margin({ left: 8 })
            }, (who: string) => who)
          }.width('53%')
        }.width('100%').accessibilityGroup(true).accessibilityText(stop.who + '，最后在' + stop.place)
      }, (stop: FinalStop) => stop.id)
      if (this.settled) { Text(this.settled).fontSize(15).fontColor(TripStyle.muted).width('100%') }
      if (card.noSteps) {
        TripNotice({ message: '没有剩余路段。核对人和车都到了，再确认完成。' })
      }
      if (card.tradeoff) {
        Text(card.tradeoff).fontSize(16).lineHeight(24).fontWeight(FontWeight.Medium)
          .fontColor(TripStyle.accent).width('100%')
      }
      if (card.overview.scheduleNote) {
        Text(card.overview.scheduleNote).fontSize(14).lineHeight(21).fontColor(TripStyle.warning).width('100%')
      }
      ForEach(card.conditions, (reason: string) => {
        TripNotice({ message: reason, kind: 'warning' })
      }, (reason: string) => reason)
      TripFold({ label: this.coverageNote ? '步行与估时 · ' + this.coverageNote : '步行与估时',
        open: this.notesOpen, action: () => this.toggleDetails() })
      if (this.notesOpen) {
        Text(this.tripSummary).fontSize(16).lineHeight(24).fontColor(TripStyle.ink).width('100%')
        Text((card.walk === '无步行段' ? card.walk : '最长连续步行' + card.longestWalk) +
          '，取车停车共' + card.operations.toString() + '次')
          .fontSize(15).lineHeight(22).fontColor(TripStyle.ink).width('100%')
        if (this.timeBasis) {
          Text(this.timeBasis).fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%')
        }
      }
    }.padding({ left: 12, right: 12, top: 12, bottom: 4 }).width('100%').backgroundColor(TripStyle.surface).borderRadius(12)
  }

  @Builder
  stops(stages: DestinationStage[], empty: string) {
    Column() {
      if (stages.length === 0) {
        Text(empty).fontSize(16).lineHeight(24).fontColor(TripStyle.muted).width('100%').padding(16)
      }
      ForEach(stages, (stop: DestinationStage, index: number) => {
        if (index > 0) { Divider().color(TripStyle.line) }
        Column({ space: 6 }) {
          StagePath({ lines: stop.lines })
        }.padding({ top: 10, bottom: 10 }).width('100%')
      }, (stop: DestinationStage) => this.selectedId + ':' + stop.range.start.toString() + ':' + this.revision.toString())
    }.width('100%').padding({ left: 16, right: 16 }).backgroundColor(TripStyle.surface).borderRadius(16)
  }

  private selectionLabel(): string {
    if (this.resumePage) return '继续进行中的行程';
    if (this.recheckInputs) return '重新核对人和车的位置';
    const card = this.cards.find(c => c.id === this.selectedId);
    if (card?.noSteps) return '核对行程记录';
    if (!card?.canStart) return '确认停车点后重算';
    if (this.replacing) return '采用这条余程';
    if (this.routeOpen && this.returnSide && !this.remaining && card.outbound.length > 0) return '从去程开始';
    return '开始这趟行程';
  }

  private actOnSelection(): void {
    if (this.busy) return;
    if (this.resumePage.length > 0) { router.pushUrl({ url: this.resumePage }); return; }
    if (this.recheckInputs) { this.openNewConfirmation(); return; }
    const selected = this.cards.find((card: JourneyCard) => card.id === this.selectedId);
    if (selected === undefined) return;
    if (selected.noSteps) { openRecovery(); return; }
    if (selected.canStart && this.replacing) {
      this.scroller.scrollTo({ xOffset: 0, yOffset: 0 });
      this.askedPlan = selected.id; this.askParking = false;
      this.question = this.saved?.deferredVehicleIds?.length ?
        '按选中的余程继续？未选车辆不再安排取还，其停车位置和备注也将清除。' :
        '按选中的余程继续？将替换原来的后续步骤，已确认的进度和仍待取的原车不会重置。';
    } else if (selected.canStart) this.start(selected.id);
    else this.confirm(selected.id);
  }

  build() {
    Column({ space: 8 }) {
      TripHeader({ title: this.routeOpen ? '分段行程' : this.remaining ? '余程方案' : this.replacing ? '余程 · 去' + this.errandName : this.errandName ? this.errandName + '往返' : '往返方案', back: () => this.leave(),
        extraLabel: !this.busy && !this.routeOpen && !this.question && !this.comparing && !this.recheckInputs &&
          !this.resumePage && (this.cards.length > 0 || this.replacing) && this.saved !== null ? '重新计算' : '', extraAction: () => this.recalculate() })
      Scroll(this.scroller) {
        Column({ space: 9 }) {
          if (this.question) {
            TripNotice({ message: this.question, kind: 'warning' })
          } else {
            if (this.busy || (this.comparing && !this.early)) {
              TripNotice({ message: this.busyText || '正在比较走法…' })
            } else if (this.comparing && this.early) {
              TripNotice({ message: '可先出发，其他路线仍在比较。' })
            }
            if (this.errorText) {
              TripNotice({ message: this.errorText, kind: 'error' })
                .onAppear(() => this.visibleResult())
            }
            if (this.issue && !this.busy && !this.comparing && !this.routeOpen) {
              FeedbackPanel({ source: 'compare', stage: 'compare', preview: this.issue })
            }
            if (this.recheckInputs && !this.resumePage) {
              TripNotice({ message: '上次方案，请重新核对人和车的位置。' })
            }
            if (this.routeOpen) {
              if (!this.remaining) {
                Row({ space: 8 }) {
                  TripButton({ label: '去程', kind: this.returnSide ? 'plain' : 'secondary',
                    action: () => this.showDirection(true, false) }).layoutWeight(1)
                  TripButton({ label: '返程', kind: this.returnSide ? 'secondary' : 'plain',
                    action: () => this.showDirection(true, true) }).layoutWeight(1)
                }.width('100%')
              }
              ForEach(this.cards, (card: JourneyCard) => {
                if (this.selectedId === card.id) {
                  Text(this.remaining ? '从核对过的位置继续' : (this.returnSide ? '出发地  ' : '办事地点  ') + card.errand)
                    .fontSize(16).lineHeight(24).fontColor(TripStyle.muted).width('100%')
                  if (this.returnSide) { this.stops(card.returning, '没有返程路段。') }
                  else { this.stops(card.outbound, '已在办事地点。') }
                }
              }, (card: JourneyCard) => card.id + this.revision.toString())
            } else {
              ForEach(this.cards, (card: JourneyCard) => {
                Column() {
                  if (this.selectedId === card.id) { this.choice(card, true) }
                  else { this.choice(card, false) }
                }.width('100%').borderRadius(12)
                  .onAppear(() => this.visibleResult())
                  .backgroundColor(this.selectedId === card.id ? TripStyle.soft : TripStyle.surface)
                  .border({ width: this.selectedId === card.id ? 2 : 1, color: this.selectedId === card.id ? TripStyle.accent : TripStyle.line })
              }, (card: JourneyCard) => card.id + ':' + this.revision.toString())
              ForEach(this.cards.filter(c => c.id === this.selectedId), (card: JourneyCard) => {
                this.detail(card)
              }, (card: JourneyCard) => card.id + ':' + this.revision.toString())
              if (this.replacing || (this.errorText && this.cards.length)) {
                TripButton({ label: this.replacing ? '核对剩余行程' : '查看行程记录', kind: 'plain', action: () => openRecovery() })
              }
              // Append below the details and their controls. Arrival never
              // shifts a selectable card or any action under the user's finger.
              if (this.drivingReference) {
                Text(this.drivingReference).width('100%').fontSize(15).fontColor(TripStyle.ink)
                  .padding({ left: 12, right: 12, top: 4, bottom: 4 })
              }
            }
          }
        }.width('100%').padding({ bottom: 12 })
          .onAreaChange(() => this.revealExpandedContent())
      }.layoutWeight(1).width('100%').align(Alignment.Top)
      if (this.question) {
        Row({ space: 8 }) {
          TripButton({ label: '返回重选', kind: 'secondary', action: () => { this.question = ''; } }).layoutWeight(1)
          TripButton({ label: '确认', action: () => this.answer() }).layoutWeight(1)
        }.width('100%')
      } else {
        if (this.moreChoices) {
          TripButton({ label: '查看全部方案', kind: 'secondary', available: !this.busy, action: () => this.showAllChoices() })
        }
        Row({ space: 8 }) {
          if (this.routeOpen) {
            TripButton({ label: '返回比较', kind: 'secondary', action: () => this.showDirection(false, false) }).layoutWeight(1)
          } else if (!this.cards.length && this.saved && !this.comparing && !this.busy &&
            !this.replacing && !this.recheckInputs && !this.resumePage) {
            TripButton({ label: '返回调整', kind: 'secondary', action: () => this.leave() }).layoutWeight(1)
            TripButton({ label: '重新计算', action: () => this.recalculate() }).layoutWeight(1)
          } else if (this.selectedId) {
            TripButton({ label: '分段走法', kind: 'secondary', available: !this.busy && (!this.comparing || this.early),
              action: () => this.showDirection(true, false) }).layoutWeight(1)
          }
          if (this.selectedId || this.resumePage || this.recheckInputs) {
            TripButton({ label: this.selectionLabel(),
              available: !this.busy && (!this.comparing || this.early || !!this.resumePage), action: () => this.actOnSelection() }).layoutWeight(2)
          }
        }.width('100%')
      }
    }.padding({ left: 16, right: 16, top: 8, bottom: 12 }).width('100%').height('100%').backgroundColor(TripStyle.bg)
  }
}
