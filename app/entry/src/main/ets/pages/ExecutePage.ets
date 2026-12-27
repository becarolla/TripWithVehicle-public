import { TripStyle, TripHeader, TripButton, TripNotice, TripLink, TripRow, TripFold } from '../components/TripUI';
import { recovery } from '../application/RecoveryService';
import { confirmTripEnd, verifyPage, openRecovery } from '../components/PageAccess';
import { router, promptAction } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { tripService } from '../application/TripService';
import { actionForStep, ActiveTrip, Progress, StepProgress, errorOf } from '../application/Contracts';
import { Action, Plan, TripContext, legEstimateFor } from '../domain/Models';
import { actionText, modeText, placeLabel } from '../components/Format';

@Entry
@Component
struct ExecutePage {
  @State active: ActiveTrip | null = null;
  @State trip: TripContext | null = null;
  @State plan: Plan | null = null;
  @State progress: Progress | null = null;
  @State handoffNote: string = '';
  @State errorText: string = '';
  @State busy: boolean = false;
  @State outcome: string = '';
  @State managing: boolean = false;
  @State showSteps: boolean = false;
  private tripId: string = '';

  private stop: (() => void) | null = null;
  private tripRevision: string = '';
  private epoch: number = 0;
  private visible: boolean = false;
  onPageShow(): void {
    this.visible = true;
    this.stop?.();
    this.stop = recovery.subscribe(() => this.load());
    this.load();
  }
  onPageHide(): void {
    this.visible = false;
    this.stop?.(); this.stop = null; this.reset();
  }
  private leaveManagement(): void {
    this.managing = false;
    this.showSteps = false;
  }

  onBackPress(): boolean {
    if (!this.managing) return false;
    this.leaveManagement();
    return true;
  }

  private reset(): void {
    this.leaveManagement();
    this.epoch++; this.active = null; this.trip = null; this.plan = null; this.progress = null;
    this.outcome = ''; this.tripRevision = '';
    this.tripId = ''; this.errorText = ''; this.handoffNote = ''; this.busy = false;
  }
  private async load(): Promise<void> {
    this.reset();
    if (!recovery.isForeground()) return;
    const tick = this.epoch;
    try {
      await verifyPage();
      const facts = await recovery.read();
      if (tick !== this.epoch) return;
      if (facts.state === 'ended') {
        this.managing = false;
        this.outcome = facts.completed ? '行程已完成' : '行程已提前结束';
        return;
      }
      if (facts.state === 'needsReview' || facts.state === 'blocked') {
        this.errorText = facts.reason || '旧行程需要重新核对。'; return;
      }
      await this.loadValid(tick);
      if (tick === this.epoch) this.tripRevision = this.tripId === facts.tripId ? facts.revision : '';
    } catch (_) {
      if (tick === this.epoch) this.errorText = '未能确认旧记录，请重试或返回。';
    }
  }
  private async loadValid(tick: number): Promise<void> {
    const result = await tripService.getActiveTrip();
    if (tick !== this.epoch) return;
    if (!result.ok) {
      this.errorText = errorOf(result).message;
      return;
    }
    const active = result.data;
    if (active === null) {
      this.errorText = '没有进行中的行程';
      this.active = null;
      return;
    }
    this.active = active;
    this.trip = active.trip;
    this.progress = active.progress;
    this.tripId = active.trip.tripId;
    let chosen: Plan | null = null;
    for (const plan of active.plans.candidatePlans) {
      if (active.progress.planId !== undefined && plan.planId === active.progress.planId) {
        chosen = plan;
      }
    }
    if (chosen === null && active.plans.candidatePlans.length > 0) {
      chosen = active.plans.candidatePlans[0];
    }
    this.plan = chosen;
  }

  private currentStepLabel(): string {
    const progress = this.progress;
    const plan = this.plan;
    const trip = this.trip;
    if (progress === null || plan === null || trip === null) {
      return '';
    }
    if (progress.state === 'completed') {
      return '全部步骤已完成';
    }
    if (progress.state === 'abandoned') {
      return '行程已提前结束';
    }
    if (progress.stepIndex >= progress.steps.length) {
      return '全部步骤已完成';
    }
    const step = progress.steps[progress.stepIndex];
    const action = actionForStep(plan, step);
    if (action === undefined) {
      return '第 ' + (step.stepIndex + 1).toString() + ' 步';
    }
    if (action.type === 'walk' || action.type === 'drive' || action.type === 'ebike' || action.type === 'transit') {
      const mode = action.type === 'walk' ? '步行' : action.type === 'drive' ? '开车' :
        action.type === 'ebike' ? '骑电瓶车' : '乘公共交通';
      return placeLabel(trip, action.fromPlaceId) + '出发\n' + mode + '到' + placeLabel(trip, action.toPlaceId);
    }
    return actionText(action, trip);
  }

  private estimateNote(): string {
    const plan = this.plan;
    const action = this.currentAction();
    if (plan === null || action === null) {
      return '';
    }
    return legEstimateFor(plan, action.legId) !== undefined
      ? '电瓶车按自行车路线估时，取骑行时间的六成。'
      : '';
  }

  private currentAction(): Action | null {
    const progress = this.progress;
    const plan = this.plan;
    if (progress === null || plan === null) {
      return null;
    }
    if (progress.stepIndex >= progress.steps.length) {
      return null;
    }
    const step = progress.steps[progress.stepIndex];
    const action = actionForStep(plan, step);
    return action === undefined ? null : action;
  }

  private isErrandStep(): boolean {
    const progress = this.progress;
    if (progress === null || progress.stepIndex >= progress.steps.length) {
      return false;
    }
    return progress.steps[progress.stepIndex].kind === 'errand';
  }


  private async openOnly(): Promise<void> {
    const progress = this.progress;
    if (progress === null || this.busy) {
      return;
    }
    this.busy = true;
    this.errorText = '';
    const tick = this.epoch;
    const current = (): boolean => this.visible && tick === this.epoch && recovery.isForeground();
    try { await recovery.guard(); } catch (_) {
      if (current()) { this.busy = false; this.errorText = '请重新核对旧行程。'; }
      return;
    }
    if (!current()) return;
    const result = await tripService.openNavigation(this.tripId, progress.stepIndex, current);
    if (!current()) return;
    this.busy = false;
    if (!result.ok) {
      this.errorText = errorOf(result).message;
      return;
    }
    const handoff = result.data;
    let note = handoff.note === undefined ? '' : handoff.note;
    if (handoff.method === 'manualText') {
      note = note + ' 可主动复制当前步骤，自行核对。';
    }
    this.handoffNote = note;
  }

  private async copyCurrent(): Promise<void> {
    const progress = this.progress;
    const trip = this.trip;
    const action = this.currentAction();
    if (progress === null || trip === null || action === null) {
      return;
    }
    const text = actionText(action, trip);
    await this.copyText(text, false);
  }

  private async copyText(text: string, silent: boolean): Promise<void> {
    try {
      const tick = this.epoch;
      await recovery.guard();
      if (tick !== this.epoch) return;
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      const board = pasteboard.getSystemPasteboard();
      await board.setData(data);
      if (!silent) {
        promptAction.showToast({ message: '已复制：' + text });
      }
    } catch (error) {
      this.errorText = '未能复制，请重试。';
    }
  }

  private async completeStep(): Promise<void> {
    const progress = this.progress;
    if (progress === null || this.busy) {
      return;
    }
    this.busy = true;
    this.errorText = '';
    const tick = this.epoch;
    try { await recovery.guard(); } catch (_) { this.busy = false; this.errorText = '请重新核对旧行程。'; return; }
    if (tick !== this.epoch) return;
    const result = await tripService.completeLeg(this.tripId, progress.stepIndex);
    if (tick !== this.epoch) return;
    this.busy = false;
    if (!result.ok) {
      this.errorText = errorOf(result).message;
      return;
    }
    this.handoffNote = '';
    await this.load();
  }

  private async abandon(): Promise<void> {
    if (this.busy || !this.active) return;
    if (!this.tripRevision) { this.errorText = '行程已变化，请重新核对。'; return; }
    const tick = this.epoch;
    this.busy = true;
    this.errorText = '';
    try {
      const ended = await confirmTripEnd(this.getUIContext(), this.tripRevision, () => this.visible && tick === this.epoch);
      if (ended && this.visible) {
        try { await router.replaceUrl({ url: 'pages/Index' }); }
        catch (_) { this.errorText = '行程已结束，请返回首页。'; }
      }
    } catch (error) {
      if (tick === this.epoch) this.errorText = '未能确认行程已结束，请重新核对。' + (error as Error).message;
    } finally { if (tick === this.epoch) this.busy = false; }
  }

  @Builder
  management() {
    Column() {
      TripRow({ label: '停车记录', icon: 'parking', action: () => openRecovery() })
      if (this.progress?.state === 'running' && !this.isErrandStep() && this.currentAction() !== null) {
        Divider().color(TripStyle.line)
        TripRow({ label: '复制当前步骤', hint: '写入系统剪贴板', icon: 'note', available: !this.busy,
          action: () => this.copyCurrent() })
      }
      if (this.progress !== null && this.plan !== null && this.trip !== null) {
        Divider().color(TripStyle.line)
        TripFold({ label: '全部步骤', icon: 'route', open: this.showSteps,
          action: () => { this.showSteps = !this.showSteps; } })
        if (this.showSteps) {
          ForEach(this.progress.steps, (step: StepProgress) => {
            Row({ space: 8 }) {
              Text((step.stepIndex + 1).toString() + '. ' + modeText(step.kind))
                .layoutWeight(1).fontSize(16).lineHeight(24).fontColor(TripStyle.ink)
              Text(step.done ? '已完成' : this.progress?.stepIndex === step.stepIndex ? '当前步' : '未开始')
                .fontSize(14).lineHeight(21).fontColor(TripStyle.muted)
            }.width('100%').padding({ top: 6, bottom: 6 })
          }, (step: StepProgress) => JSON.stringify(step))
        }
      }
      Divider().color(TripStyle.line)
      TripRow({ label: '回首页', icon: 'home', action: () => router.back({ url: 'pages/Index' }) })
    }.width('100%').padding({ left: 12, right: 12 }).borderRadius(TripStyle.radius).backgroundColor(TripStyle.surface)
  }

  @Builder
  current() {
    if (this.progress !== null) {
      Column({ space: TripStyle.gap }) {
        if (this.progress.state === 'running') {
          Text('第 ' + (this.progress.stepIndex + 1).toString() + ' / ' + this.progress.steps.length.toString() + ' 步')
            .fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%')
        }
        Text(this.currentStepLabel()).width('100%').fontSize(22).lineHeight(30)
          .fontColor(TripStyle.ink).fontWeight(FontWeight.Bold)
        if (this.estimateNote()) {
          Text(this.estimateNote()).fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%')
        }
        if (this.handoffNote) { TripNotice({ message: this.handoffNote, kind: 'warning' }) }
      }.width('100%').padding(12).borderRadius(TripStyle.radius).backgroundColor(TripStyle.surface)
    }
  }

  build() {
    Column({ space: TripStyle.gap }) {
      if (this.managing) {
        TripHeader({ title: '行程选项', back: () => this.leaveManagement() })
      } else {
        TripHeader({ title: '旧行程', back: () => router.back(), extraLabel: this.outcome ? '' : '行程选项',
          extraAction: () => { this.managing = true; } })
      }
      Scroll() {
        Column({ space: TripStyle.gap }) {
          if (this.errorText) {
            TripNotice({ message: this.errorText, kind: 'error' })
            TripButton({ label: '重新读取', kind: 'secondary', action: () => this.load() })
          }
          if (this.outcome) {
            TripNotice({ message: this.outcome })
          } else if (this.managing) {
            this.management()
          } else {
            this.current()
          }
        }.width('100%')
      }.layoutWeight(1).width('100%').align(Alignment.Top)
      if (this.managing && this.progress?.state === 'running') {
        TripLink({ label: '提前结束', icon: 'end', danger: true, available: !this.busy, action: () => this.abandon() })
        TripButton({ label: '返回当前步骤', available: !this.busy, action: () => this.leaveManagement() })
      } else if (!this.managing && this.progress?.state === 'running') {
        if (!this.isErrandStep() && this.currentAction() !== null) {
          TripRow({ label: '用花瓣地图导航', icon: 'route', hint: '将本步地点和出行方式交给花瓣',
            available: !this.busy, action: () => this.openOnly() })
        }
        TripButton({ label: this.busy ? '处理中…' : this.isErrandStep() ? '已办完' : '本步完成',
          available: !this.busy, action: () => this.completeStep() })
      } else if (!this.managing && (this.progress !== null || this.outcome)) {
        TripLink({ label: '查看行程记录', icon: 'parking', action: () => openRecovery() })
        TripButton({ label: '返回首页', action: () => router.replaceUrl({ url: 'pages/Index' }) })
      } else if (!this.managing) {
        TripButton({ label: '查看行程记录', action: () => openRecovery() })
      }
    }.width('100%').height('100%').padding({ left: TripStyle.inset, right: TripStyle.inset, top: 6, bottom: 10 }).backgroundColor(TripStyle.bg)
  }
}
