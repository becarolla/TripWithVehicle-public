import { pilotMetrics } from '../application/PilotMetrics';
import { pilotDiagnostic } from '../application/PilotDiagnostic';
import { FeedbackPanel } from '../components/FeedbackPanel';
import { TripButton, TripHeader, TripNotice, TripRow, TripStyle, TripIcon, TripLink } from '../components/TripUI';
import { placeDescription } from '../components/Format';
import { routePlaceText } from '../components/PlaceNames';
import { router } from '@kit.ArkUI';
import { recovery } from '../application/RecoveryService';
import { RecoveryEdit, RecoverySnapshot, RecoveryVehicle, VehicleFact, TaskFact } from '../application/RecoveryTypes';
import { vehicleKindLabel } from '../application/Contracts';
import { Place } from '../domain/Models';
import { confirmTripEnd, verifyPage } from '../components/PageAccess';
import { pickerBroker } from '../components/PlacePicker';

function factLabel(value: VehicleFact): string {
  if (value === 'pendingPickup') return '停在途中，待取';
  if (value === 'parked') return '已停好';
  if (value === 'withPerson') return '已在身边';
  if (value === 'atGoal') return '已停到计划地点';
  return '实际状态待核对';
}

function placeText(place: Place): string {
  return placeDescription(place);
}

@Entry
@Component
struct RecoveryPage {
  @State data: RecoverySnapshot | null = null;
  @State online: boolean = false;
  @State busy: boolean = false;
  @State errorText: string = '';
  @State message: string = '';
  @State editing: string = '';
  @State noteText: string = '';
  @State finishing: boolean = false;
  @State decisionText: string = '';
  @State correcting: string = '';
  @State details: boolean = false;
  @State discard: boolean = false;
  private pendingEdit: RecoveryEdit | null = null;
  private stop: (() => void) | null = null;
  private epoch: number = 0;
  private visible: boolean = false;
  private viewedParking: boolean = false;
  @State recoveryIssue: string = '';

  private noteIssue(): void {
    if (!pilotDiagnostic.summary('recovery')) pilotDiagnostic.capture('recovery', 'other');
    this.recoveryIssue = pilotDiagnostic.summary('recovery');
  }
  private pickedRevision: string = '';

  onPageShow(): void {
    this.visible = true;
    this.viewedParking = false;
    this.stop?.();
    this.stop = recovery.subscribe(() => {
      this.cancelEdit();
      this.cancelEnd();
      this.message = '';
      this.pickedRevision = '';
      this.reload();
    });
    this.reload();
  }
  onPageHide(): void {
    this.visible = false;
    this.stop?.();
    this.stop = null;
    this.epoch++;
    this.data = null;
    this.busy = false;
    this.cancelEdit();
    this.cancelEnd();
    this.errorText = '';
    this.message = '';
  }
  onBackPress(): boolean {
    if (this.busy) return true;
    if (this.decisionText || this.editing) { this.cancelEdit(); return true; }
    if (this.finishing) { this.cancelEnd(); return true; }
    if (this.correcting) { this.correcting = ''; return true; }
    if (this.details) { this.details = false; return true; }
    return false;
  }
  private async reload(): Promise<void> {
    const tick = ++this.epoch;
    this.data = null;
    this.online = false;
    this.busy = false;
    this.errorText = '';
    this.recoveryIssue = '';
    if (!this.visible || !recovery.isForeground()) return;
    try {
      const allowed = await verifyPage();
      const result = await recovery.read();
      if (tick !== this.epoch) return;
      this.online = allowed;
      this.data = result;
      if (!this.viewedParking && result.vehicles.some(v => !!v.note || !!v.gate || (this.needsDecision(v) && !!v.point))) {
        this.viewedParking = true;
        pilotMetrics.record('parking_viewed', 'recovery');
      }
      if (result.state === 'blocked' || result.state === 'needsReview') this.noteIssue();
      if (this.pickedRevision && this.pickedRevision !== result.revision) {
        this.cancelEdit();
        this.errorText = '记录已变化，请重新核对这辆车。';
      }
      this.pickedRevision = '';
    } catch (_) {
      if (tick === this.epoch) {
        this.noteIssue();
        this.errorText = '暂时无法核对本机记录。请重试，或回首页核对联网选择及清理状态。';
      }
    }
  }
  private unfinished(data: RecoverySnapshot): boolean {
    return data.state === 'live' || data.state === 'needsReview' || data.state === 'blocked';
  }
  private cancelEdit(): void {
    this.pendingEdit = null;
    this.correcting = ''; this.details = false; this.discard = false;
    this.editing = '';
    this.noteText = '';
    this.decisionText = '';
  }
  private cancelEnd(): void {
    this.finishing = false;
  }
  private async askEnd(): Promise<void> {
    const value = this.data;
    if (!value || !this.unfinished(value) || this.busy) return;
    const tick = this.epoch;
    this.busy = true;
    this.errorText = '';
    try {
      const ended = await confirmTripEnd(this.getUIContext(), value.revision, () => this.visible && tick === this.epoch);
      if (ended && this.visible) await this.returnHome();
    } catch (error) {
      if (tick === this.epoch) this.errorText = '未能确认行程已结束，请重新核对。' + (error as Error).message;
    } finally { if (tick === this.epoch) this.busy = false; }
  }
  private async returnHome(): Promise<void> {
    try { await router.replaceUrl({ url: 'pages/Index' }); }
    catch (_) { this.errorText = '行程已结束，请返回首页。'; }
  }
  private ask(edit: RecoveryEdit, text: string): void {
    this.pendingEdit = edit;
    this.discard = edit.note === '' || edit.status === 'withPerson' || edit.status === 'atGoal';
    this.decisionText = text;
    this.errorText = '';
    this.message = '';
  }
  private task(value: TaskFact): void {
    this.ask({ task: value }, value === 'done' ? '确认已经办完？重新安排时只计算剩下的路。' :
      '确认事情还没有办完？重新安排时会保留办事这一步。');
  }
  private fact(v: RecoveryVehicle, status: VehicleFact): void {
    const hasLocation = !!(v.point || v.gate || v.reference);
    const removed = v.note ? (hasLocation ? '备注和位置' : '备注') : (hasLocation ? '位置' : '');
    const warning = removed && (status === 'withPerson' || status === 'atGoal') ?
      '确认后会清除这次停车的' + removed + '，无法恢复。' : '';
    this.ask({ vehicleId: v.id, status }, '确认' + vehicleKindLabel(v.kind) + '现在' + factLabel(status) + '？' +
      warning + '如果原路线不再适用，需要重新安排。');
  }
  private pick(v: RecoveryVehicle): void {
    const revision = this.data?.revision;
    if (!revision || this.busy || this.data?.state === 'ended') return;
    pickerBroker.open({ role: 'vehicleAccess', title: '核对' + vehicleKindLabel(v.kind) + '实际位置' }, (place: Place) => {
      this.pickedRevision = revision;
      const changed = v.status === 'atGoal' || v.status === 'withPerson';
      const message = changed ? '确认车已停在新选的位置？这会将车辆状态改为已停好。' :
        v.note ? '确认更正同一次停放的位置并保留本人线索？如果车已经移走，请取消，先确认已在身边，再记录新的停放处。' :
        '确认这是这辆车的实际停放处？';
      this.ask({ vehicleId: v.id, placeId: place.placeId }, message + '继续行程前需重新核对余程。');
    });
  }
  private when(ms?: number): string {
    if (ms === undefined || !Number.isFinite(ms)) return '时间待核对';
    const d = new Date(ms);
    const year = d.getFullYear() === new Date().getFullYear() ? '' : d.getFullYear().toString() + '年';
    const time = d.getHours().toString().padStart(2, '0') + ':' + d.getMinutes().toString().padStart(2, '0');
    return year + (d.getMonth() + 1).toString() + '月' + d.getDate().toString() + '日 ' + time;
  }

  private needsDecision(v: RecoveryVehicle): boolean {
    return v.status === 'pendingPickup' || v.status === 'parked' || v.status === 'unknown';
  }
  private async commit(complete: boolean): Promise<void> {
    const value = this.data;
    const edit = this.pendingEdit;
    if (!value || this.busy || !this.unfinished(value) || (complete ? !this.finishing : !edit)) return;
    const tick = this.epoch;
    this.busy = true;
    this.errorText = '';
    this.message = '';
    try {
      await recovery.guard();
      if (tick !== this.epoch) return;
      if (complete) {
        await recovery.end(value.revision, true);
        if (this.visible) await this.returnHome();
        return;
      }
      if (edit) await recovery.updateFact(value.revision, edit);
      if (tick !== this.epoch) return;
      this.cancelEdit();
      this.message = '已按本次确认更新。';
      await this.reload();
    } catch (error) {
      if (tick === this.epoch) this.errorText = '未能确认保存成功。请重试或重新读取核对。' + (error as Error).message;
    } finally {
      if (tick === this.epoch) this.busy = false;
    }
  }
  private async plan(): Promise<void> {
    const value = this.data;
    if (!value || this.busy) return;
    const unknown = value.vehicles.find(v => v.status === 'unknown');
    if (unknown) {
      this.errorText = '请先核对' + vehicleKindLabel(unknown.kind) + '是否待取、已在身边或已归位，再安排余程。';
      return;
    }
    const tick = this.epoch;
    this.busy = true;
    try {
      await recovery.guard();
      if (tick !== this.epoch) return;
      await router.pushUrl({ url: 'pages/ConfirmPage', params: { recoveryRevision: value.revision } });
    } catch (_) {
      if (tick === this.epoch) this.errorText = '无法进入余程核对，请重新读取。';
    } finally {
      if (tick === this.epoch) this.busy = false;
    }
  }

  private pending(v: RecoveryVehicle): boolean {
    return v.status === 'pendingPickup' || v.status === 'parked';
  }
  private ordered(value: RecoverySnapshot): RecoveryVehicle[] {
    // A car with an unknown status must not push the vehicle waiting for pickup below the fold.
    return value.vehicles.filter(v => v.status === 'pendingPickup')
      .concat(value.vehicles.filter(v => v.status === 'parked'))
      .concat(value.vehicles.filter(v => v.status === 'unknown'))
      .concat(value.vehicles.filter(v => !this.needsDecision(v)));
  }
  private routeWarning(value: RecoverySnapshot): string {
    if (value.state !== 'needsReview' && value.state !== 'blocked') return '';
    return value.reason || '原路线不能直接继续，请核对实际位置。';
  }
  private missingLocation(v: RecoveryVehicle): string {
    if (v.note || v.point || v.gate || v.status === 'withPerson') return '';
    if (v.status === 'atGoal') return v.goal ? '' : '已确认停到指定地点，具体地址暂不可用。';
    if (v.reference) return '没有记下实际停车位置。';
    if (v.status === 'unknown') return '没有可用的停车记录，请核对。';
    return '暂时没有可用的停车位置。';
  }
  private nextAction(value: RecoverySnapshot): string {
    if (value.state === 'empty' || value.state === 'ended') return '';
    if (value.state === 'live') return '继续原来的行程';
    if (value.task === 'unknown') return '确认事情办完了吗';
    const unknown = value.vehicles.find(v => v.status === 'unknown');
    if (unknown) return '核对' + vehicleKindLabel(unknown.kind) + '在哪里';
    return value.canPlan ? (value.task === 'done' ? '安排剩下的路' : '重新安排这趟行程') : '';
  }
  private proceed(value: RecoverySnapshot): void {
    if (value.state === 'live') {
      pilotMetrics.record('trip_resumed', value.task === 'done' ? 'return' : 'outbound');
      router.pushUrl({ url: value.legacy ? 'pages/ExecutePage' : 'pages/JourneyExecutePage' });
    } else if (value.task === 'unknown') this.correcting = 'task';
    else {
      const unknown = value.vehicles.find(v => v.status === 'unknown');
      if (unknown) this.correcting = unknown.id;
      else if (value.canPlan) this.plan();
    }
  }
  private pageTitle(): string {
    if (this.data?.state === 'ended') return '行程记录';
    if (this.decisionText) return '请确认';
    if (this.editing) return this.data?.vehicles.some(v => v.id === this.editing && !!v.note) ? '修改停车备注' : '添加停车备注';
    if (this.correcting) return '核对实际情况';
    if (this.finishing) return '确认行程完成';
    if (this.details) return '调整或结束行程';
    return this.data && this.data.vehicles.length && !this.data.vehicles.some(v => this.needsDecision(v))
      ? '行程和停车记录' : '停车记录';
  }
  private cancelOrBack(): void {
    this.errorText = ''; this.message = '';
    if (!this.onBackPress()) router.back();
  }
  private openNote(v: RecoveryVehicle): void {
    this.noteText = ''; this.editing = v.id;
    this.errorText = ''; this.message = '';
  }
  private askDeleteNote(v: RecoveryVehicle): void {
    this.ask({ vehicleId: v.id, note: '' }, '删除' + vehicleKindLabel(v.kind) + '这次的停车备注？删除后无法找回。');
  }
  private async saveNote(v: RecoveryVehicle): Promise<void> {
    if (!this.noteText.trim()) return;
    const edit: RecoveryEdit = { vehicleId: v.id, note: this.noteText.trim() };
    if (v.note) {
      this.ask(edit, '用这段新文字替换' + vehicleKindLabel(v.kind) + '原来的停车备注？');
      return;
    }
    this.pendingEdit = edit;
    await this.commit(false);
  }
  @Builder
  location(v: RecoveryVehicle) {
    Column({ space: 6 }) {
      Row({ space: 8 }) {
        TripIcon({ name: v.kind === 'car' ? 'car' : 'bike' })
        Text(vehicleKindLabel(v.kind) + ' · ' + factLabel(v.status))
          .fontSize(18).lineHeight(27).fontWeight(FontWeight.Bold).fontColor(TripStyle.ink).layoutWeight(1)
      }.width('100%')
      if (v.note) {
        Text(v.note).fontSize(20).lineHeight(30).fontWeight(FontWeight.Medium).fontColor(TripStyle.ink).width('100%')
        Text('本人备注' + (v.noteAtMs ? ' · ' + this.when(v.noteAtMs) : '')).fontSize(14).lineHeight(21)
          .fontColor(TripStyle.muted).width('100%')
      }
      if (v.gate) {
        Text('停车站口　' + routePlaceText(v.gate)).fontSize(16).lineHeight(24).fontColor(TripStyle.ink).width('100%')
      }
      if (v.point) {
        Text('记录的位置　' + placeText(v.point)).fontSize(16).lineHeight(24).fontColor(TripStyle.ink).width('100%')
      }
      if (this.missingLocation(v)) {
        Text(this.missingLocation(v)).fontSize(16).lineHeight(24).fontColor(TripStyle.ink).width('100%')
      }
      if (v.reference && this.needsDecision(v)) {
        Text('计划参考点　' + placeText(v.reference) + '（车位待核对）')
          .fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%')
      }
      if (v.status === 'atGoal' && v.goal) {
        Text(placeText(v.goal)).fontSize(16).lineHeight(24).fontColor(TripStyle.ink).width('100%')
      }
      if (this.correcting === v.id) {
        Text('上次确认　' + this.when(v.confirmedAtMs)).fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%')
        if (v.goal && v.status !== 'atGoal') {
          Text('最后停到　' + placeText(v.goal)).fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%')
        }
      }
    }.width('100%')
  }

  @Builder
  vehicle(v: RecoveryVehicle) {
    Column({ space: 4 }) {
      this.location(v)
      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween }) {
        if (this.pending(v)) {
          TripLink({ icon: v.note ? 'edit' : 'note', label: v.note ? '改备注' : '添加停车备注',
            spoken: vehicleKindLabel(v.kind) + (v.note ? '，修改停车备注' : '，添加停车备注'),
            action: () => this.openNote(v) })
        } else if (v.note) {
          TripLink({ icon: 'delete', label: '删除备注', danger: true, action: () => this.askDeleteNote(v) })
        }
        TripLink({ label: '核对车位', spoken: vehicleKindLabel(v.kind) + '，核对车位',
          action: () => { this.correcting = v.id; } })
      }.width('100%')
    }.width('100%').padding({ left: 16, right: 16, top: 16, bottom: 4 })
      .backgroundColor(TripStyle.surface).borderRadius(16)
  }

  @Builder
  correction(v: RecoveryVehicle) {
    this.location(v)
    Text('车现在是什么情况？').fontSize(18).fontWeight(FontWeight.Medium).fontColor(TripStyle.ink).width('100%')
    Column() {
      TripRow({ label: '还停在途中，要回来取', action: () => this.fact(v, 'pendingPickup') })
      Divider().color(TripStyle.line)
      TripRow({ label: '已经在我身边', action: () => this.fact(v, 'withPerson') })
      Divider().color(TripStyle.line)
      TripRow({ label: '已停到计划地点', action: () => this.fact(v, 'atGoal') })
      Divider().color(TripStyle.line)
      TripRow({ label: '还不确定', action: () => this.fact(v, 'unknown') })
      if (this.online) {
        Divider().color(TripStyle.line)
        TripRow({ icon: 'pin', label: '重选实际停车地点', action: () => this.pick(v) })
      }
    }.padding({ left: 16, right: 16 }).backgroundColor(TripStyle.surface).borderRadius(16).width('100%')
  }

  @Builder
  editNote(v: RecoveryVehicle) {
    Text(vehicleKindLabel(v.kind) + '停在哪儿？').fontSize(22).lineHeight(32).fontWeight(FontWeight.Bold).width('100%')
      .fontColor(TripStyle.ink)
    if (v.note) {
      Text('原备注 · ' + v.note).fontSize(16).lineHeight(24).fontColor(TripStyle.ink).width('100%')
    }
    TextArea({ text: this.noteText, placeholder: '例如，青禾站西口，便利店旁的第二排' })
      .height(132).fontSize(16).maxLength(200).backgroundColor(TripStyle.surface).onChange((s: string) => { this.noteText = s; })
    Text('备注仅用于本次找车，取车或结束行程后清除。请勿复制地图内容。')
      .fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%')
    if (v.note) {
      TripLink({ icon: 'delete', label: '删除原备注', danger: true, action: () => this.askDeleteNote(v) })
    }
  }

  @Builder
  overview(value: RecoverySnapshot) {
    if (value.state === 'empty') {
      Text('暂无可查看的停车记录').fontSize(20).fontWeight(FontWeight.Medium).fontColor(TripStyle.ink).width('100%')
      TripButton({ label: '返回首页', action: () => router.replaceUrl({ url: 'pages/Index' }) })
    } else if (value.state === 'ended') {
      Text(value.completed ? '行程已完成' : '行程已提前结束')
        .fontSize(20).fontWeight(FontWeight.Medium).fontColor(TripStyle.ink).width('100%')
      if (value.confirmedAtMs) {
        Text('最后确认　' + this.when(value.confirmedAtMs)).fontSize(16).fontColor(TripStyle.muted).width('100%')
      }
    } else {
      ForEach(this.ordered(value), (v: RecoveryVehicle) => {
        this.vehicle(v)
      }, (v: RecoveryVehicle) => v.id + '/' + value.revision)
      if (!value.vehicles.length) {
        Text('这趟行程没有可查看的停车位置。').width('100%').fontColor(TripStyle.ink)
      }
      Text(value.task === 'done' ? '事情已办完' : value.task === 'pending' ? '事情还没办完' : '办事情况待确认')
        .fontSize(16).lineHeight(24).fontColor(TripStyle.ink).width('100%')
      if (!this.online && this.unfinished(value)) {
        Text('可补记停车位置。查新路线需联网。').fontSize(14).lineHeight(21)
          .fontColor(TripStyle.muted).width('100%')
      }
      Column() {
        TripRow({ icon: 'settings', label: this.unfinished(value) ? '调整或结束行程' : '记录详情与管理',
          action: () => { this.details = true; } })
      }.padding({ left: 16, right: 16 }).width('100%').backgroundColor(TripStyle.surface).borderRadius(16)
    }
  }

  @Builder
  manage(value: RecoverySnapshot) {
    Column() {
      if (this.unfinished(value)) {
        TripRow({ icon: 'edit', label: '更正办事进度', action: () => { this.correcting = 'task'; } })
        if (value.state === 'live' && value.canPlan) {
          Divider().color(TripStyle.line)
          TripRow({ icon: 'route', label: '重新安排剩下的路', action: () => this.plan() })
        }
        if (value.task === 'done' && value.vehicles.every(v => v.status === 'atGoal')) {
          Divider().color(TripStyle.line)
          TripRow({ icon: 'check', label: '我也到了终点，确认完成', action: () => { this.finishing = true; } })
        }
        Divider().color(TripStyle.line)
      }
      TripRow({ icon: 'privacy', label: '隐私与数据', action: () => router.pushUrl({ url: 'pages/PrivacyPage' }) })
    }.padding({ left: 16, right: 16 }).width('100%').backgroundColor(TripStyle.surface).borderRadius(16)
    if (this.unfinished(value)) {
      TripLink({ icon: 'end', label: '提前结束行程', danger: true, action: () => this.askEnd() })
    }
    if (value.missing.length) {
      Text('还要核对　' + value.missing.join('、')).fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%')
    }
    ForEach(value.vehicles, (v: RecoveryVehicle) => {
      Text(vehicleKindLabel(v.kind) + ' · ' + factLabel(v.status))
        .fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%')
    }, (v: RecoveryVehicle) => v.id + value.revision)
    if (value.expiresAtMs) {
      Text('地点或路线最晚可用至 ' + this.when(value.expiresAtMs) + '，也可能提前失效。')
        .fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%')
    }
  }

  @Builder
  facts(value: RecoverySnapshot) {
    if (this.decisionText) {
      TripNotice({ message: this.decisionText, kind: this.discard ? 'warning' : 'info' })
      if (this.editing && !this.discard) { Text(this.noteText).width('100%').fontColor(TripStyle.ink) }
    } else if (this.finishing) {
      TripNotice({ message: '确认已到终点，事情办完，所有车都已归位。完成后将清除本次停车位置和备注。' })
    } else if (this.correcting === 'task') {
      Text('这次要办的事，办完了吗？').fontSize(20).lineHeight(30).fontColor(TripStyle.ink).width('100%')
      Column() {
        TripRow({ label: '已经办完', action: () => this.task('done') })
        Divider().color(TripStyle.line)
        TripRow({ label: '还没办完', action: () => this.task('pending') })
      }.padding({ left: 16, right: 16 }).width('100%').backgroundColor(TripStyle.surface).borderRadius(TripStyle.radius)
    } else if (this.editing || this.correcting) {
      ForEach(value.vehicles.filter(v => v.id === (this.editing || this.correcting)), (v: RecoveryVehicle) => {
        if (this.editing) { this.editNote(v) }
        else { this.correction(v) }
      }, (v: RecoveryVehicle) => v.id + '/' + value.revision)
    } else if (this.details && value.state !== 'empty') {
      this.manage(value)
    } else {
      this.overview(value)
    }
  }

  build() {
    Column({ space: 12 }) {
      TripHeader({ title: this.pageTitle(), back: () => this.cancelOrBack(), extraLabel: '首页',
        extraAction: () => { if (!this.busy) router.replaceUrl({ url: 'pages/Index' }); } })
      Scroll() {
        Column({ space: 10 }) {
          if (this.data) {
            this.facts(this.data)
          }
          else if (!this.errorText) { Text('正在核对本机记录…').fontColor(TripStyle.muted) }
          if (this.recoveryIssue || this.errorText) {
            FeedbackPanel({ source: 'recovery', stage: 'recovery', preview: this.recoveryIssue })
          }
          if (this.errorText) {
            TripButton({ label: '重新读取', kind: 'plain', action: () => { this.cancelEdit(); this.cancelEnd(); this.reload(); } })
            TripButton({ label: '隐私与数据', kind: 'plain', action: () => router.pushUrl({ url: 'pages/PrivacyPage' }) })
          }
        }.width('100%').padding({ bottom: 16 }).enabled(!this.busy)
      }.layoutWeight(1).width('100%').align(Alignment.Top)
      if (this.message) { TripNotice({ message: this.message }) }
      if (this.errorText) { TripNotice({ message: this.errorText, kind: 'error' }) }
      if (this.data && (this.editing || this.decisionText)) {
        Row({ space: 8 }) {
          TripButton({ label: '取消', kind: 'secondary', available: !this.busy, action: () => this.cancelEdit() }).layoutWeight(1)
          TripButton({ label: this.decisionText ? '确认' : '保存停车备注', kind: this.discard ? 'destructive' : 'primary',
            available: !this.busy && (!!this.decisionText || !!this.noteText.trim()), action: () => {
              if (this.decisionText) { this.commit(false); return; }
              const vehicle = this.data?.vehicles.find(v => v.id === this.editing);
              if (vehicle) this.saveNote(vehicle);
            } }).layoutWeight(2)
        }.width('100%')
      }
      if (this.data && this.finishing) {
        Row({ space: 8 }) {
          TripButton({ label: '取消', kind: 'secondary', available: !this.busy, action: () => this.cancelEnd() }).layoutWeight(1)
          TripButton({ label: '确认完成', available: !this.busy, action: () => this.commit(true) }).layoutWeight(2)
        }.width('100%')
      }
      if (this.data && !this.details && !this.finishing && !this.editing && !this.correcting && !this.decisionText) {
        if (this.routeWarning(this.data)) {
          TripNotice({ message: this.routeWarning(this.data), kind: 'warning' })
        }
        if (this.nextAction(this.data)) {
          TripButton({ label: this.nextAction(this.data), available: !this.busy, action: () => { if (this.data) this.proceed(this.data); } })
        }
      }
    }.padding({ left: 16, right: 16, top: 6, bottom: 12 }).width('100%').height('100%').backgroundColor(TripStyle.bg)
  }
}
