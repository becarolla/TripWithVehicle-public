import { pilotMetrics } from '../application/PilotMetrics';
import { TripButton, TripHeader, TripNotice, TripRow, TripStyle, TripFold, TripIcon, TripLink } from '../components/TripUI';
import { recovery } from '../application/RecoveryService';
import { verifyPage, openRecovery } from '../components/PageAccess';
import { router } from '@kit.ArkUI';
import { tripService } from '../application/TripService';
import { Profile, vehicleKindLabel, errorOf } from '../application/Contracts';
import { Place, VehicleKind } from '../domain/Models';
import { PickerRequest, pickerBroker } from '../components/PlacePicker';
import { savedPlaceLabel, placeHint } from '../components/Format';

interface ProfileParams { thenPlan?: boolean; shortcutId?: string; showPlaces?: boolean }

interface ProfileChange {
  field: string;
  placeId?: string;
  update: (profile: Profile) => boolean;
  matches: () => boolean;
  writing?: Promise<string>;
}

interface VehicleEdit {
  vehicleId: string;
  kind: VehicleKind;
  goal: Place | null;
}

@Entry
@Component
struct ProfilePage {
  @State vehicles: VehicleEdit[] = [];
  @State home: Place | null = null;
  @State work: Place | null = null;
  @State parkingPlaces: Place[] = [];
  private shownProfile: Profile | null = null;
  @State busy: boolean = false;
  @State errorText: string = '';
  @State loaded: boolean = false;
  @State showPlaces: boolean = false;
  private pending: ProfileChange | null = null;
  private pickerToken: number = -1;
  private backAfterSave: boolean = false;

  private stop: (() => void) | null = null;
  private epoch: number = 0;
  @State shortcutId: string = '';
  @State liveTrip: boolean = false;
  @State thenPlan: boolean = false;
  @State optionsOpen: boolean = false;
  @State removing: string = '';
  @State removingParking: string = '';

  aboutToAppear(): void {
    const args = router.getParams() as ProfileParams | undefined;
    this.thenPlan = args?.thenPlan === true;
    this.shortcutId = args?.shortcutId ?? '';
    this.showPlaces = args?.showPlaces === true;
  }

  @State protectedIds: string[] = [];

  onPageShow(): void {
    this.stop?.();
    this.stop = recovery.subscribe(() => this.refresh());
    this.refresh();
  }
  onPageHide(): void {
    this.stop?.(); this.stop = null;
    this.epoch++; this.loaded = false; this.busy = false; this.backAfterSave = false; this.errorText = '';
  }
  private async refresh(): Promise<void> {
    if (this.busy) return;
    const tick = ++this.epoch;
    this.loaded = false;
    this.errorText = '';
    if (!recovery.isForeground()) return;
    const change = this.pending;
    this.busy = change !== null;
    try {
      await verifyPage();
      if (tick !== this.epoch) return;
      const facts = await recovery.read();
      if (tick !== this.epoch) return;
      this.liveTrip = facts.state !== 'ended' && facts.state !== 'empty';
      this.protectedIds = this.liveTrip ? facts.vehicles.map(v => v.id) : [];
      // Keep the request until its result is visible. A new page visit may resume
      // validation, but must join a write that is already in flight.
      const issue = change ? await this.commit(change, tick) : '';
      if (tick !== this.epoch) return;
      await this.load(tick);
      if (tick !== this.epoch || !change) return;
      if (this.loaded) {
        this.pending = null;
        if (!change.matches()) {
          this.errorText = change.field + '未生效。' + (issue || '请核对后重试。');
        } else if (issue && !change.writing) {
          this.errorText = issue;
        }
      }
    } catch (_) {
      if (tick === this.epoch) this.errorText = (change?.field ?? '档案') + '暂时无法核对。请重新读取。';
    } finally {
      if (tick === this.epoch) {
        this.busy = false;
        if (this.backAfterSave) {
          this.backAfterSave = false;
          if (this.loaded && !this.errorText) router.back();
        }
      }
    }
  }

  private async load(tick: number): Promise<void> {
    const result = await tripService.loadProfile();
    if (tick !== this.epoch) return;
    if (!result.ok) {
      this.errorText = errorOf(result).message;
      return;
    }
    const profile = result.data;
    const edits: VehicleEdit[] = [];
    for (const vehicle of profile?.vehicles ?? []) {
      const goal = vehicle.goalPlaceId ? await tripService.loadPlaceById(vehicle.goalPlaceId) : null;
      edits.push({ vehicleId: vehicle.vehicleId, kind: vehicle.kind, goal });
    }
    const home = profile?.homePlaceId ? await tripService.loadPlaceById(profile.homePlaceId) : null;
    const work = profile?.workPlaceId ? await tripService.loadPlaceById(profile.workPlaceId) : null;
    const parking: Place[] = [];
    for (const id of profile?.knownParkingPlaceIds ?? []) {
      const place = await tripService.loadPlaceById(id);
      if (place) parking.push(place);
    }
    if (tick !== this.epoch) return;
    this.shownProfile = profile;
    this.vehicles = edits;
    this.home = home;
    this.work = work;
    this.parkingPlaces = parking;
    this.loaded = true;
  }

  private hasKind(kind: VehicleKind): boolean {
    return this.vehicles.some(v => v.kind === kind);
  }

  private pick(request: PickerRequest, update: (profile: Profile, id: string) => boolean,
    matches: (id: string) => boolean): void {
    if (this.busy || !this.loaded || this.pending || (pickerBroker.current() && this.pickerToken === pickerBroker.token())) return;
    this.errorText = '';
    pickerBroker.open(request, (place: Place) => {
      // SearchPage resolves the picker before router.back(). Apply one change
      // on return, against the latest profile and the current in-trip locks.
      const id = place.placeId;
      this.pending = { field: request.title.replace(/^(选择|添加)/, ''), placeId: id,
        update: (profile: Profile): boolean => update(profile, id), matches: (): boolean => matches(id) };
    }, () => { this.errorText = '没有打开选地点的页面，请再选一次。'; });
    this.pickerToken = pickerBroker.token();
  }

  private addVehicle(kind: VehicleKind): void {
    if (this.hasKind(kind)) return;
    this.pick({ hideSetup: true, title: '选择' + vehicleKindLabel(kind) + '默认停放点', role: 'vehicleHome',
      chooseKindOnBack: !this.vehicles.length }, (profile: Profile, id: string): boolean => {
      if (profile.vehicles.some(v => v.kind === kind)) return false;
      profile.vehicles.push({ vehicleId: 'v-' + kind + '-' + Math.floor(Math.random() * 100000).toString(), kind, goalPlaceId: id });
      return true;
    }, (id: string): boolean => this.vehicles.some(v => v.kind === kind && v.goal?.placeId === id));
  }

  private pickGoal(index: number): void {
    const vehicle = this.vehicles[index];
    if (!vehicle) return;
    const vehicleId = vehicle.vehicleId;
    const original = this.shownProfile?.vehicles.find(v => v.vehicleId === vehicleId)?.goalPlaceId;
    this.pick({ hideSetup: true, title: '选择' + vehicleKindLabel(vehicle.kind) + '默认停放点',
      role: 'vehicleHome', currentPlaceId: vehicle.goal?.placeId }, (profile: Profile, id: string): boolean => {
      const existing = profile.vehicles.find(v => v.vehicleId === vehicleId);
      if (!existing || existing.goalPlaceId !== original) return false;
      existing.goalPlaceId = id;
      return true;
    }, (id: string): boolean => this.vehicles.some(v => v.vehicleId === vehicleId && v.goal?.placeId === id));
  }

  private pickHome(): void {
    this.pick({ hideSetup: true, title: '选择家的位置', role: 'home' }, (profile: Profile, id: string): boolean => {
      if (profile.homePlaceId !== this.shownProfile?.homePlaceId) return false;
      profile.homePlaceId = id;
      return true;
    }, (id: string): boolean => this.home?.placeId === id);
  }

  private pickWork(): void {
    this.pick({ hideSetup: true, title: '选择公司的位置', role: 'work' }, (profile: Profile, id: string): boolean => {
      if (profile.workPlaceId !== this.shownProfile?.workPlaceId) return false;
      profile.workPlaceId = id;
      return true;
    }, (id: string): boolean => this.work?.placeId === id);
  }

  private pickParking(): void {
    this.pick({ hideSetup: true, title: '添加常停地点', role: 'parking' }, (profile: Profile, id: string): boolean => {
      if (!profile.knownParkingPlaceIds.includes(id)) profile.knownParkingPlaceIds.push(id);
      return true;
    }, (id: string): boolean => this.parkingPlaces.some(p => p.placeId === id));
  }

  private removalPrompt(): string {
    const car = this.vehicles.find(v => v.vehicleId === this.removing);
    if (car) return '移除' + vehicleKindLabel(car.kind) + '？移除后不再参与规划。';
    const point = this.parkingPlaces.find(p => p.placeId === this.removingParking);
    return point ? '从常停地点中移除“' + this.nameOf(point) + '”？' : '此项已变化，请返回核对。';
  }

  private cancelRemoval(): void {
    this.removing = '';
    this.removingParking = '';
  }

  private async removeVehicle(vehicleId: string): Promise<void> {
    if (this.busy || !this.loaded || this.pending || !vehicleId || this.removing !== vehicleId) return;
    this.cancelRemoval();
    this.pending = {
      field: '移除车辆', matches: (): boolean => !this.vehicles.some(v => v.vehicleId === vehicleId),
      update: (profile: Profile): boolean => {
        if (this.protectedIds.includes(vehicleId) || profile.vehicles.length < 2 ||
          !profile.vehicles.some(v => v.vehicleId === vehicleId)) return false;
        profile.vehicles = profile.vehicles.filter(v => v.vehicleId !== vehicleId);
        return true;
      }
    };
    await this.refresh();
  }

  private async removeParking(placeId: string): Promise<void> {
    if (this.busy || !this.loaded || this.pending || !placeId || this.removingParking !== placeId) return;
    this.cancelRemoval();
    this.pending = {
      field: '移除常停地点', matches: (): boolean => !this.parkingPlaces.some(p => p.placeId === placeId),
      update: (profile: Profile): boolean => {
        profile.knownParkingPlaceIds = profile.knownParkingPlaceIds.filter(id => id !== placeId);
        return true;
      }
    };
    await this.refresh();
  }

  private async commit(change: ProfileChange, tick: number): Promise<string> {
    if (change.writing) return change.writing;
    const current = await tripService.loadProfile();
    if (tick !== this.epoch) return '';
    if (!current.ok) return errorOf(current).message;
    const expected = JSON.stringify(current.data);
    const profile: Profile = current.data ?? {
      profileId: '', vehicles: [], knownParkingPlaceIds: [], updatedAtSec: 0
    };
    const previousSize = profile.vehicles.length;
    if (change.placeId !== undefined) {
      const place = await tripService.loadPlaceById(change.placeId);
      if (tick !== this.epoch) return '';
      if (!place) return '地点已失效，请重新选择。';
    }
    if (profile.profileId !== (this.shownProfile?.profileId ?? '') || !change.update(profile)) {
      return '车辆或行程已变化，请核对后重试。';
    }
    change.writing = this.persist(profile, previousSize, expected);
    return change.writing;
  }

  private async persist(profile: Profile, previousSize: number, expected: string): Promise<string> {
    try {
      const saved = await tripService.saveProfile(profile, expected);
      if (saved.ok) {
        const size = profile.vehicles.length;
        const created = previousSize === 0 && size > 0;
        const action = created ? 'created' : size > previousSize ? 'added' : size < previousSize ? 'removed' : 'edited';
        const kinds = size > 1 ? 'both' : size === 0 ? 'none' : profile.vehicles[0].kind === 'car' ? 'car' : 'bike';
        pilotMetrics.record(created ? 'profile_created' : 'profile_updated', action + '.' + kinds);
        return '';
      }
      return errorOf(saved).message;
    } catch (_) {
      return '未能确认保存结果，请核对后重试。';
    }
  }

  private async continuePlanning(): Promise<void> {
    if (!this.loaded || !this.thenPlan || this.busy || !this.vehicles.length) return;
    this.errorText = '';
    const tick = this.epoch;
    this.busy = true;
    try {
      await verifyPage();
      if (tick !== this.epoch) return;
      const session = await tripService.startPlanningSession();
      if (tick !== this.epoch) return;
      if (!session.ok) { this.errorText = '车辆已保存。' + errorOf(session).message; return; }
      pickerBroker.cancel();
      if (this.shortcutId) {
        const p = await tripService.loadPlaceById(this.shortcutId);
        if (tick !== this.epoch) return;
        if (p) {
          const selected = await tripService.adoptPlace(p, 'errand');
          if (tick !== this.epoch) return;
          if (selected.ok) {
            pilotMetrics.record('search_selected', 'saved');
            AppStorage.setOrCreate('pendingErrandId', selected.data.placeId);
            await router.replaceUrl({ url: 'pages/ConfirmPage' }); return;
          }
        }
        this.shortcutId = '';
        this.errorText = '车已保存。常用地点已不可用，请重新选办事地点。';
        return;
      }
      await router.replaceUrl({ url: 'pages/SearchPage' });
    } catch (_) {
      if (tick === this.epoch) this.errorText = '车辆已保存。暂时打不开地点搜索，可重试或从首页继续。';
    } finally { if (tick === this.epoch) this.busy = false; }
  }

  private title(): string {
    if (!this.vehicles.length) return '添加车辆';
    if (this.thenPlan && this.vehicles.length === 1) return '设置' + vehicleKindLabel(this.vehicles[0].kind);
    return '车辆和默认停放点';
  }

  private nameOf(p: Place): string {
    return savedPlaceLabel(p, this.home?.placeId, this.work?.placeId);
  }

  private back(): void {
    if (!this.onBackPress()) router.back();
  }
  onBackPress(): boolean {
    if (this.busy) {
      if (!this.loaded) this.backAfterSave = true;
      return true;
    }
    if (this.removing || this.removingParking) { this.cancelRemoval(); return true; }
    return false;
  }

  @Builder
  chooseKind() {
    Text('先选车型，再设默认停放点')
      .width('100%').fontSize(18).lineHeight(27).fontWeight(FontWeight.Medium).fontColor(TripStyle.ink)
    Column() {
      TripRow({ icon: 'car', label: '汽车', action: () => this.addVehicle('car') })
      Divider().color(TripStyle.line)
      TripRow({ icon: 'bike', label: '电瓶车', action: () => this.addVehicle('ebike') })
    }.padding({ left: 16, right: 16 }).width('100%').backgroundColor(TripStyle.surface).borderRadius(16)
    Text('两种车都有？选好第一辆后可再添加。').fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%')
  }

  @Builder
  vehicleEditor(v: VehicleEdit, index: number) {
    Column() {
      if (!this.thenPlan || this.vehicles.length > 1) {
        Row({ space: 8 }) {
          TripIcon({ name: v.kind === 'car' ? 'car' : 'bike' })
          Text(vehicleKindLabel(v.kind)).fontSize(18).fontWeight(FontWeight.Bold).fontColor(TripStyle.ink).layoutWeight(1)
          if (this.vehicles.length > 1 && !this.protectedIds.includes(v.vehicleId)) {
            TripLink({ label: '移除', spoken: '移除' + vehicleKindLabel(v.kind), danger: true,
              action: () => { this.removing = v.vehicleId; } })
          }
        }.width('100%').constraintSize({ minHeight: 44 })
      }
      if (v.goal) {
        TripRow({ icon: 'parking', label: '默认停放点', value: this.nameOf(v.goal), hint: placeHint(v.goal),
          action: () => this.pickGoal(index) })
      } else {
        TripRow({ icon: 'parking', label: '默认停放点', value: '请重新选择', action: () => this.pickGoal(index) })
      }
      if (this.liveTrip && this.protectedIds.includes(v.vehicleId)) {
        Divider().color(TripStyle.line)
        TripRow({ icon: 'route', label: '查看行程中的停车记录', action: () => openRecovery() })
      }
    }.padding({ left: 16, right: 16 }).width('100%').backgroundColor(TripStyle.surface).borderRadius(16)
  }

  @Builder
  placeFields() {
    Divider().color(TripStyle.line)
    TripRow({ icon: 'home', label: '家', value: this.home ? this.nameOf(this.home) : '选择地点',
      hint: this.home ? placeHint(this.home) : '', action: () => this.pickHome() })
    Divider().color(TripStyle.line)
    TripRow({ icon: 'work', label: '公司', value: this.work ? this.nameOf(this.work) : '选择地点',
      hint: this.work ? placeHint(this.work) : '', action: () => this.pickWork() })
    Divider().color(TripStyle.line)
    ForEach(this.parkingPlaces, (p: Place) => {
      Row({ space: 8 }) {
        Text(this.nameOf(p)).layoutWeight(1).fontSize(16).lineHeight(23).fontColor(TripStyle.ink)
        TripLink({ label: '移除', spoken: '移除常停点 ' + this.nameOf(p), danger: true, action: () => { this.removingParking = p.placeId; } })
      }.width('100%')
    }, (p: Place) => p.placeId)
    TripRow({ icon: 'plus', label: '添加常停地点', action: () => this.pickParking() })
  }

  @Builder
  optionalPlaces() {
    Column() {
      TripFold({ icon: 'home', label: '家、公司和常停地点', open: this.showPlaces, action: () => { this.showPlaces = !this.showPlaces; } })
      if (this.showPlaces) { this.placeFields() }
    }.padding({ left: 16, right: 16 }).width('100%').backgroundColor(TripStyle.surface).borderRadius(16)
  }

  build() {
    Column({ space: 12 }) {
      TripHeader({ title: this.title(), back: () => this.back() })
      Scroll() {
        Column({ space: 10 }) {
          if (!this.loaded) {
            if (!this.errorText) { Text(this.busy ? '正在保存…' : '正在读取车辆…').fontColor(TripStyle.muted) }
            else { TripButton({ label: '重新读取', action: () => this.refresh() }) }
          } else if (this.removing || this.removingParking) {
            TripNotice({ message: this.removalPrompt(), kind: 'warning' })
            TripButton({ label: '确认移除', kind: 'destructive',
              action: () => this.removing ? this.removeVehicle(this.removing) : this.removeParking(this.removingParking) })
            TripButton({ label: '取消', kind: 'plain', action: () => this.cancelRemoval() })
          } else if (!this.vehicles.length) {
            this.chooseKind()
          } else {
            Text('选好地点即保存。每辆车默认从这里出发，最后停回这里。')
              .width('100%').fontSize(15).lineHeight(22).fontColor(TripStyle.ink)
            ForEach(this.vehicles, (v: VehicleEdit, i: number) => {
              this.vehicleEditor(v, i)
            }, (v: VehicleEdit, i: number) => i.toString() + JSON.stringify(v))
            if (this.thenPlan) {
              Column() {
                TripFold({ icon: 'plus', open: this.optionsOpen, label: this.vehicles.length < 2 ? '添加另一辆车或常用地点' : '设置常用地点',
                  action: () => { this.optionsOpen = !this.optionsOpen; this.showPlaces = this.optionsOpen; } })
                if (this.optionsOpen) {
                  if (this.vehicles.length < 2) {
                    Divider().color(TripStyle.line)
                    TripRow({ label: this.hasKind('car') ? '添加电瓶车' : '添加汽车',
                      action: () => this.addVehicle(this.hasKind('car') ? 'ebike' : 'car') })
                  }
                  this.placeFields()
                }
              }.padding({ left: 16, right: 16 }).width('100%').backgroundColor(TripStyle.surface).borderRadius(16)
            } else {
              if (this.vehicles.length < 2) {
                TripLink({ icon: 'plus', label: this.hasKind('car') ? '添加电瓶车' : '添加汽车',
                  action: () => this.addVehicle(this.hasKind('car') ? 'ebike' : 'car') })
              }
              this.optionalPlaces()
            }
          }
        }.width('100%').padding({ bottom: 16 }).enabled(!this.busy)
      }.layoutWeight(1).width('100%').align(Alignment.Top)
      if (this.errorText) { TripNotice({ message: this.errorText, kind: 'error' }) }
      if (this.loaded && this.thenPlan && !this.removing && !this.removingParking && this.vehicles.length > 0) {
        TripButton({ label: this.shortcutId ? '确认行程' : '选择办事地点',
          available: !this.busy, action: () => this.continuePlanning() })
      }
    }.width('100%').height('100%').padding({ left: 16, right: 16, top: 6, bottom: 12 }).backgroundColor(TripStyle.bg)
  }
}
