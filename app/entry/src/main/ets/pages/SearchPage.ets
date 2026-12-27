import { pilotMetrics } from '../application/PilotMetrics';
import { pilotDiagnostic } from '../application/PilotDiagnostic';
import { FeedbackPanel } from '../components/FeedbackPanel';
import { elapsedBucket, recordLocationResult } from '../application/FeedbackService';
import { providerPlaceHint, samePlaceText, providerPlaceName, UNNAMED_SITE } from '../components/PlaceNames';
import { recovery } from '../application/RecoveryService';
import { verifyPage } from '../components/PageAccess';
import { KeyboardAvoidMode, router } from '@kit.ArkUI';
import { errorOf } from '../application/Contracts';
import { tripService } from '../application/TripService';
import { Place, PlaceRole, PlaceSuggestion } from '../domain/Models';
import { pickerBroker } from '../components/PlacePicker';
import { placeAddressHint, savedPlaceLabel, placeHint, readablePlaceText } from '../components/Format';
import { TripRouteSummary, TripStyle, TripButton, TripHeader, TripRow, TripNotice, TripLink, TripFold } from '../components/TripUI';
import { AppConfig } from '../config/AppConfig';

interface SavedChoice {
  label: string;
  place: Place;
  fromTrip?: boolean;
}

@Entry
@Component
struct SearchPage {
  @State title: string = '搜索办事地点';
  @State chooseKindOnBack: boolean = false;
  @State home: Place | null = null;
  @State work: Place | null = null;
  @State setupOpen: boolean = false;
  @State hideSetup: boolean = false;
  @State editingShortcut: boolean = false;
  @State setting: 'home' | 'work' | '' = '';
  @State query: string = '';
  @State suggestions: PlaceSuggestion[] = [];
  @State results: Place[] = [];
  @State savedChoices: SavedChoice[] = [];
  @State currentPlaceId: string = '';
  @State vehicleRoute: string = '';
  @State originalVehiclePlace: string = '';
  @State originalVehicleRole: string = '';
  @State originalVehicleHint: string = '';
  @State suggesting: boolean = false;
  @State searching: boolean = false;
  @State locating: boolean = false;
  @State submitted: boolean = false;
  @State errorText: string = '';
  @State issue: string = '';
  private awaitingChoice: boolean = false;
  private sawResults: boolean = false;

  private searchContext(): string {
    if (this.setting) return 'other';
    const role = this.currentRole();
    if (role === 'errand') return 'errand';
    if (role === 'personGoal') return 'goal';
    if (role === 'vehicleAccess' && !pickerBroker.current()?.vehicleRoute) return 'origin';
    if (role === 'vehicleHome' || role === 'vehicleAccess' || role === 'parking') return 'vehicle';
    return 'other';
  }

  private abandonSearch(): void {
    if (this.awaitingChoice) pilotMetrics.record('search_abandoned', this.sawResults ? 'withResults' : 'withoutResults');
    this.awaitingChoice = false;
    this.sawResults = false;
  }

  private timerId: number = -1;
  private suggestSeq: number = 0;
  private searchSeq: number = 0;
  @State selecting: boolean = false;
  private activePage: boolean = false;
  private epoch: number = 0;
  private stop: (() => void) | null = null;
  @State available: boolean = false;
  @State online: boolean = false;
  private locationRequest: number = 0;
  private pickerMode: boolean = false;
  private pickerToken: number = -1;
  private inputController: TextInputController = new TextInputController();
  private previousKeyboardMode?: KeyboardAvoidMode;

  aboutToAppear(): void {
    const request = pickerBroker.current();
    if (request !== null) {
      this.title = request.title;
      this.hideSetup = request.hideSetup === true;
      this.editingShortcut = request.role === 'home' || request.role === 'work';
      this.setting = request.setupShortcut ?? '';
      this.chooseKindOnBack = request.chooseKindOnBack === true;
      this.pickerMode = true;
      this.pickerToken = pickerBroker.token();
    }
  }

  private clearPage(): void {
    this.epoch++; this.suggestSeq++; this.searchSeq++;
    if (this.timerId >= 0) clearTimeout(this.timerId);
    this.timerId = -1;
    this.suggestions = []; this.results = []; this.savedChoices = [];
    this.home = null; this.work = null; this.currentPlaceId = '';
    this.vehicleRoute = ''; this.originalVehiclePlace = ''; this.originalVehicleHint = ''; this.originalVehicleRole = '';
    this.available = false; this.online = false;
    this.suggesting = false; this.searching = false; this.selecting = false;
    this.submitted = false; this.errorText = ''; this.issue = '';
  }

  private async refresh(): Promise<void> {
    this.clearPage();
    const tick = this.epoch;
    if (!recovery.isForeground()) return;
    try {
      const allowed = await verifyPage();
      if (tick !== this.epoch) return;
      this.online = allowed;
      this.available = true;
      if (this.pickerMode && pickerBroker.token() !== this.pickerToken) {
        this.available = false;
        this.errorText = '选点请求已变化，请返回原处重新选择。';
        return;
      }
      await this.loadSavedChoices(tick);
    } catch (_) {
      if (tick === this.epoch) this.errorText = '未能核对地点。请重试或返回重新选择。';
    }
  }
  private async loadSavedChoices(tick: number): Promise<void> {
    const result = await tripService.loadProfile();
    const profile = result.ok ? result.data : null;
    const items: SavedChoice[] = [];
    const request = pickerBroker.current();
    const facts = request?.recoveryRevision ? await recovery.prepareRemaining(request.recoveryRevision) : null;
    const available: Place[] = [];
    if (facts) {
      if (facts.origin) available.push(facts.origin);
      if (facts.personGoal) available.push(facts.personGoal);
      if (facts.errand) available.push(facts.errand);
      for (const v of facts.vehicles) {
        if (v.point) available.push(v.point);
        if (v.goal) available.push(v.goal);
      }
    }
    for (const option of request?.tripPlaces ?? []) {
      const place = available.find(p => p.placeId === option.id) ?? await tripService.loadPlaceById(option.id);
      if (!place?.coord || tick !== this.epoch || items.some(c => c.place.placeId === option.id)) continue;
      if (place.expiresAtMs !== undefined && Date.now() >= place.expiresAtMs) continue;
      const name = savedPlaceLabel(place, profile?.homePlaceId, profile?.workPlaceId);
      items.push({ label: option.label + ' · ' + name, place, fromTrip: true });
    }
    const add = async (id: string | undefined, label: string): Promise<void> => {
      if (!id || items.some((c: SavedChoice) => c.place.placeId === id)) return;
      const place = await tripService.loadPlaceById(id);
      if (place?.coord && place.coord.system === 'GCJ02' && (place.expiresAtMs === undefined || Date.now() < place.expiresAtMs) &&
        (place.origin === 'user' || place.providerRef?.provider === 'huaweimapkit')) {
        const name = savedPlaceLabel(place, profile?.homePlaceId, profile?.workPlaceId);
        items.push({ label: name === label ? label : label + ' · ' + name, place });
      }
    };
    if (profile) {
      await add(profile.homePlaceId, '家');
      await add(profile.workPlaceId, '公司');
      for (const id of profile.knownParkingPlaceIds) await add(id, '常停点');
      for (const v of profile.vehicles) {
        const label = (v.kind === 'car' ? '汽车' : '电瓶车') + '默认停放点';
        await add(v.goalPlaceId, label);
      }
    }
    if (this.activePage && tick === this.epoch) {
      this.home = items.find(c => c.place.placeId === profile?.homePlaceId)?.place ?? null;
      this.work = items.find(c => c.place.placeId === profile?.workPlaceId)?.place ?? null;
      this.currentPlaceId = request?.currentPlaceId ?? '';
      // Keep all person roles, even when two of them share the same ID.
      const labels: string[] = [];
      for (const role of request?.vehicleRoute ?? []) {
        const p = items.find(c => c.fromTrip && c.place.placeId === role.id)?.place;
        let name = role.id ? '待核对' : '待选';
        if (p) {
          name = savedPlaceLabel(p);
          const address = placeAddressHint(p);
          if (address && items.some(c => c.place.placeId !== p.placeId && samePlaceText(savedPlaceLabel(c.place), name))) {
            name += ' · ' + address;
          }
        }
        labels.push(role.label + ' ' + name);
      }
      this.vehicleRoute = labels.join('  ·  ');
      // The original pick stays inspectable without becoming a new option or
      // carrying coordinates across pages. Never reuse the previous page's copy.
      if (request?.vehicleRoute && this.currentPlaceId) {
        const selected = items.find(c => c.fromTrip && c.place.placeId === this.currentPlaceId)?.place;
        this.originalVehiclePlace = selected ? savedPlaceLabel(selected, profile?.homePlaceId, profile?.workPlaceId) :
          '地点暂不可用，请重新选择';
        const details: string[] = [];
        if (selected) {
          const defaults = profile?.vehicles.filter(v => v.goalPlaceId === selected.placeId) ?? [];
          if (defaults.length > 1) details.push('两车默认停放点');
          else if (defaults.length) details.push(defaults[0].kind === 'car' ? '汽车默认停放点' : '电瓶车默认停放点');
          if (profile?.knownParkingPlaceIds.includes(selected.placeId)) details.push('常停点');
        }
        this.originalVehicleRole = details.join(' · ');
        this.originalVehicleHint = selected ? placeHint(selected) : '';
      }
      this.savedChoices = items;
    }
  }

  onPageShow(): void {
    this.activePage = true;
    this.stop?.();
    this.stop = recovery.subscribe(() => this.refresh());
    this.refresh();
    const ui = this.getUIContext();
    if (this.previousKeyboardMode === undefined) this.previousKeyboardMode = ui.getKeyboardAvoidMode();
    ui.setKeyboardAvoidMode(KeyboardAvoidMode.RESIZE);
  }

  onPageHide(): void {
    this.activePage = false;
    this.locationRequest++; this.locating = false;
    this.stop?.(); this.stop = null;
    this.clearPage();
    if (this.previousKeyboardMode !== undefined) {
      this.getUIContext().setKeyboardAvoidMode(this.previousKeyboardMode);
      this.previousKeyboardMode = undefined;
    }
  }

  aboutToDisappear(): void {
    this.suggestSeq++;
    this.searchSeq++;
    this.activePage = false;
    this.cancelPickerIfAny();
    if (this.timerId >= 0) {
      clearTimeout(this.timerId);
      this.timerId = -1;
    }
  }

  /** 系统返回键：先注销本次 picker，再交给默认返回逻辑。 */
  onBackPress(): boolean {
    this.abandonSearch();
    if (this.setting && !pickerBroker.current()?.setupShortcut) {
      this.setMode('');
      return true;
    }
    this.activePage = false;
    this.cancelPickerIfAny();
    return false;
  }

  /** 只注销属于本页那次 picker；已被新请求接管时不误清。 */
  private cancelPickerIfAny(): void {
    if (this.pickerMode) {
      pickerBroker.cancelToken(this.pickerToken);
      this.pickerMode = false;
    }
  }

  private backOut(): void {
    if (!this.onBackPress()) router.back();
  }

  private setMode(role: 'home' | 'work' | ''): void {
    this.locationRequest++;
    this.locating = false;
    this.setting = role;
    this.query = '';
    this.refresh();
  }

  private shortcut(role: 'home' | 'work'): void {
    if (this.locating || this.selecting) return;
    const place = role === 'home' ? this.home : this.work;
    if (place) this.pickPlace(place, 'saved');
    else if (!this.hideSetup && !this.setting) this.setMode(role);
  }

  private shortcutLabel(role: 'home' | 'work'): string {
    const name = role === 'home' ? '家' : '公司';
    const place = role === 'home' ? this.home : this.work;
    if (!place) return '设置' + name;
    const other = role === 'home' ? this.work : this.home;
    const label = savedPlaceLabel(place);
    const hint = other && other.placeId !== place.placeId && savedPlaceLabel(other) === label ? placeAddressHint(place) : '';
    return name + ' · ' + label + (hint ? ' · ' + hint : '');
  }

  private canOffer(place: Place | null): boolean {
    return place !== null && place.placeId !== this.currentPlaceId;
  }

  private otherChoices(): SavedChoice[] {
    if (this.setting || this.editingShortcut) return this.savedChoices;
    return this.savedChoices.filter(c => this.canOffer(c.place) &&
      (c.fromTrip || (c.place.placeId !== this.home?.placeId && c.place.placeId !== this.work?.placeId)));
  }

  private currentRole(): PlaceRole {
    const request = pickerBroker.current();
    if (request !== null) {
      return request.role;
    }
    return 'errand';
  }

  private onQueryChange(value: string): void {
    if (value === this.query) return;
    this.suggestSeq++;
    this.searchSeq++;
    this.query = value;
    this.issue = '';
    this.results = [];
    this.searching = false;
    this.submitted = false;
    this.suggestions = [];
    this.suggesting = false;
    this.errorText = '';
    if (this.timerId >= 0) {
      clearTimeout(this.timerId);
      this.timerId = -1;
    }
    if (!this.online) return;
    this.timerId = setTimeout(() => {
      this.loadSuggestions();
    }, AppConfig.SUGGEST_THROTTLE_MS);
  }

  private async loadSuggestions(): Promise<void> {
    const text = this.query.trim();
    if (text.length === 0) {
      this.suggestions = [];
      this.suggesting = false;
      return;
    }
    this.suggestSeq++;
    const seq = this.suggestSeq;
    this.suggesting = true;
    this.awaitingChoice = true;
    const result = await tripService.suggestPlaces(text);
    if (seq !== this.suggestSeq) {
      return;
    }
    this.suggesting = false;
    if (!result.ok) {
      this.errorText = errorOf(result).message;
      this.suggestions = [];
      return;
    }
    this.suggestions = result.data;
    if (this.suggestions.length > 0) this.sawResults = true;
  }

  private async submitSearch(): Promise<void> {
    const text = this.query.trim();
    if (text.length === 0) {
      this.errorText = '请输入要搜索的地点';
      return;
    }
    if (!this.online || this.searching || this.selecting || this.locating) return;
    this.inputController.stopEditing();
    if (this.timerId >= 0) {
      clearTimeout(this.timerId);
      this.timerId = -1;
    }
    this.searching = true;
    const seq = ++this.searchSeq;
    this.suggestSeq++;
    this.suggestions = [];
    this.suggesting = false;
    this.submitted = true;
    this.errorText = '';
    this.issue = '';
    this.awaitingChoice = true;
    pilotMetrics.record('search_started', this.searchContext());
    const startedAt = Date.now();
    const result = await tripService.searchPlaces(text);
    if (seq !== this.searchSeq || !this.activePage) return;
    this.searching = false;
    const duration = elapsedBucket(startedAt);
    if (!result.ok) {
      pilotMetrics.record('search_result', 'error.' + duration);
      const code = errorOf(result).code;
      pilotDiagnostic.capture('search', code === 'E_QUOTA_UNAVAILABLE' ? 'quota' :
        code === 'E_PERMISSION_DENIED' ? 'access' : code === 'E_PROVIDER_UNAVAILABLE' ? 'network' : 'other');
      this.issue = 'search';
      this.errorText = errorOf(result).message;
      this.results = [];
      return;
    }
    this.results = result.data.places;
    pilotMetrics.record('search_result', (this.results.length ? 'ok.' : 'empty.') + duration);
    if (this.results.length) this.sawResults = true;
    if (this.results.length === 0) {
      this.errorText = '没有找到匹配的地点，换个说法再试';
    }
  }

  private async pickSuggestion(s: PlaceSuggestion): Promise<void> {
    if (!s.selectable || this.suggestionTitle(s) === UNNAMED_SITE || this.selecting || this.locating) {
      return;
    }
    this.errorText = '';
    this.selecting = true;
    const tick = this.epoch;
    const adopted = await tripService.adoptSuggestion(s);
    if (tick !== this.epoch) return;
    if (!this.activePage) return;
    this.selecting = false;
    if (!adopted.ok) {
      this.errorText = errorOf(adopted).message;
      return;
    }
    await this.pickPlace(adopted.data, 'suggestion');
  }

  private async pickPlace(place: Place, source: string = 'result'): Promise<void> {
    if (this.selecting || this.locating || !this.activePage) return;
    this.selecting = true;
    const role = this.currentRole();
    const tick = this.epoch;
    try { await recovery.guard(); } catch (_) {
      if (tick === this.epoch) { this.selecting = false; this.errorText = '位置需重新核对，请重选。'; }
      return;
    }
    if (tick !== this.epoch) return;
    const adopted = await tripService.adoptPlace(place, role);
    if (tick !== this.epoch) return;
    if (!this.activePage) return;
    this.selecting = false;
    if (!adopted.ok) {
      this.errorText = errorOf(adopted).message;
      return;
    }
    await this.finishPick(adopted.data, source);
  }

  private async finishPick(place: Place, source: string = 'saved'): Promise<void> {
    const tick = this.epoch;
    try { await recovery.guard(); } catch (_) { this.errorText = '位置已不可用，请重新选择。'; return; }
    if (tick !== this.epoch || !this.activePage) return;
    const request = pickerBroker.current();
    if ((this.pickerMode && (request === null || this.pickerToken !== pickerBroker.token())) ||
      (!this.pickerMode && request !== null) || (place.expiresAtMs !== undefined && Date.now() >= place.expiresAtMs)) {
      this.errorText = '这次选择已失效，请返回重新选点。';
      return;
    }
    if (this.setting) {
      this.selecting = true;
      try {
        const result = await tripService.saveShortcut(this.setting, place.placeId);
        if (tick !== this.epoch || !this.activePage || (this.pickerMode && this.pickerToken !== pickerBroker.token())) return;
        if (!result.ok) { this.errorText = errorOf(result).message; return; }
        await recovery.guard();
        if (tick !== this.epoch || !this.activePage || request !== pickerBroker.current()) return;
      } catch (_) {
        if (tick === this.epoch) this.errorText = '暂时无法保存常用地点，请重新选择。';
        return;
      } finally {
        if (tick === this.epoch) this.selecting = false;
      }
    }
    this.awaitingChoice = false;
    this.sawResults = false;
    if (source) pilotMetrics.record('search_selected', source);
    if (request !== null) {
      pickerBroker.resolve(place);
      router.back();
      return;
    }
    AppStorage.setOrCreate('pendingErrandId', place.placeId);
    router.pushUrl({ url: 'pages/ConfirmPage' });
  }

  private async useCurrentLocation(): Promise<void> {
    if (!this.online || this.locating || this.selecting) {
      return;
    }
    this.locating = true;
    this.errorText = '';
    this.inputController.stopEditing();
    this.issue = '';
    const request = ++this.locationRequest;
    try {
      const result = await tripService.currentLocationPlace('定位点', this.setting || this.currentRole(), () =>
        this.activePage && request === this.locationRequest && (this.pickerMode ? this.pickerToken === pickerBroker.token() : pickerBroker.current() === null));
      if (!this.activePage || request !== this.locationRequest) return;
      if (!result.ok) recordLocationResult(false, errorOf(result), false);
      if (!result.ok) {
        this.issue = 'location';
        this.errorText = errorOf(result).message;
        return;
      }
      if (!await verifyPage() || !this.activePage || request !== this.locationRequest) return;
      await this.finishPick(result.data, '');
    } catch (_) {
      if (this.activePage && request === this.locationRequest) {
        this.issue = 'location';
        recordLocationResult(false, undefined, false);
        this.errorText = '定位未完成。可以重试，或在上方输入地点。';
      }
    } finally {
      if (this.activePage && request === this.locationRequest) this.locating = false;
    }
  }

  private sameSaved(choice: SavedChoice): boolean {
    return this.savedChoices.some(c => c.place.placeId !== choice.place.placeId &&
      samePlaceText(c.label, choice.label) && samePlaceText(placeHint(c.place), placeHint(choice.place)));
  }

  private sameResult(place: Place): boolean {
    return this.results.some(p => p.placeId !== place.placeId && samePlaceText(savedPlaceLabel(p), savedPlaceLabel(place)) &&
      samePlaceText(placeHint(p), placeHint(place)));
  }

  private suggestionTitle(s: PlaceSuggestion): string {
    return providerPlaceName(s.title, s.address);
  }

  private suggestionHint(s: PlaceSuggestion): string {
    return providerPlaceHint(s.title, s.address);
  }

  private sameSuggestion(s: PlaceSuggestion): boolean {
    return s.selectable && this.suggestions.some(p => p.selectable && p.suggestionKey !== s.suggestionKey &&
      samePlaceText(this.suggestionTitle(p), this.suggestionTitle(s)) && samePlaceText(this.suggestionHint(p), this.suggestionHint(s)));
  }

  @Builder
  addressRow(name: string, hint: string, available: boolean, ambiguous: boolean, choose: () => void) {
    TripRow({ icon: 'pin', label: readablePlaceText(name) || '所选地点',
      hint: name === UNNAMED_SITE && !available ? '请换个地址搜索' : ambiguous ? (hint ? hint + '。' : '') + '同名难区分，请搜地址或入口。' : hint,
      available: available && !ambiguous && !this.selecting && !this.locating, action: choose })
  }

  build() {
    Column({ space: 10 }) {
      TripHeader({ title: this.setting ? '设置' + (this.setting === 'home' ? '家' : '公司') : this.title, back: () => this.backOut(),
        extraLabel: this.chooseKindOnBack ? '换车型' : '', extraAction: () => this.backOut() })
      if (this.vehicleRoute) {
        TripRouteSummary({ text: this.vehicleRoute })
      }
      if (this.setting) {
        TripNotice({ message: '保存为' + (this.setting === 'home' ? '家' : '公司') + '，同时用作本次' +
          (this.currentRole() === 'personGoal' ? '终点' : this.currentRole() === 'errand' ? '办事地点' : '所选位置') + '。' })
      }
      if (this.available && this.online) {
        Row({ space: 8 }) {
          TextInput({ text: this.query, placeholder: '输入地名或地址，自动查找', controller: this.inputController })
            .layoutWeight(1).height(52).fontSize(16).fontColor(TripStyle.ink).backgroundColor(TripStyle.surface)
            .border({ width: 1, color: TripStyle.line }).borderRadius(14)
            .enabled(!this.selecting && !this.locating).enterKeyType(EnterKeyType.Search)
            .onChange((value: string) => this.onQueryChange(value)).onSubmit(() => this.submitSearch())
          if (this.query.trim()) {
            TripButton({ label: this.searching ? '搜索中' : '搜索', available: !this.searching && !this.locating && !this.selecting,
              action: () => this.submitSearch() }).width(88)
          }
        }.width('100%')
        Row({ space: 10 }) {
          TripLink({ label: this.locating ? '定位中…' : '用当前位置', icon: 'locate',
            spoken: '定位并填入此处，附近地名仅供参考',
            available: !this.locating && !this.selecting, action: () => this.useCurrentLocation() })
          Text('附近地名仅供参考').layoutWeight(1).textAlign(TextAlign.End)
            .fontSize(14).lineHeight(21).fontColor(TripStyle.muted)
        }.width('100%').padding({ left: 10, right: 12 }).backgroundColor(TripStyle.surface).borderRadius(12)
      } else if (this.available) {
        TripNotice({ message: '可用已存地点。搜索和定位需联网。' })
        TripButton({ label: '查看联网设置', action: () => router.pushUrl({ url: 'pages/PrivacyPage' }) })
      }
      if (this.errorText) {
        TripNotice({ message: this.errorText, kind: 'error' })
        if (!this.available) { TripButton({ label: '重新读取', action: () => this.refresh() }) }
      } else if (this.selecting || this.suggesting) {
        Text(this.selecting ? '正在选择…' : '查找中…').fontSize(14).fontColor(TripStyle.muted).width('100%')
      }
      Scroll() {
        Column({ space: 12 }) {
          if (this.available && this.originalVehiclePlace && !this.setting && !this.query.trim()) {
            Column({ space: 3 }) {
              Text(this.originalVehicleRole ? '原选地点 · ' + this.originalVehicleRole : '原选地点')
                .fontSize(14).lineHeight(20).fontColor(TripStyle.muted).width('100%')
              Text(this.originalVehiclePlace).fontSize(16).lineHeight(23).fontColor(TripStyle.ink).width('100%')
              if (this.originalVehicleHint) {
                Text(this.originalVehicleHint).fontSize(14).lineHeight(20).fontColor(TripStyle.muted).width('100%')
              }
            }.width('100%').padding(12).borderRadius(12).backgroundColor(TripStyle.soft)
              .accessibilityGroup(true).accessibilityText(this.title + '，原选地点，' +
                (this.originalVehicleRole ? this.originalVehicleRole + '，' : '') + this.originalVehiclePlace +
                (this.originalVehicleHint ? '，' + this.originalVehicleHint : ''))
          }
          if (this.errorText && this.issue) {
            FeedbackPanel({ source: 'other', stage: this.issue, preview: pilotDiagnostic.summary(this.issue) })
          }
          if (!this.query.trim() && this.available && !this.setting && !this.editingShortcut && (this.canOffer(this.home) || this.canOffer(this.work))) {
            Column() {
              if (this.canOffer(this.home)) {
                TripRow({ label: this.shortcutLabel('home'), icon: 'home', available: !this.locating && !this.selecting,
                  action: () => this.shortcut('home') })
              }
              if (this.canOffer(this.home) && this.canOffer(this.work)) { Divider().color(TripStyle.line) }
              if (this.canOffer(this.work)) {
                TripRow({ label: this.shortcutLabel('work'), icon: 'work', available: !this.locating && !this.selecting,
                  action: () => this.shortcut('work') })
              }
            }.width('100%').padding({ left: 14, right: 14 }).backgroundColor(TripStyle.surface).borderRadius(12)
          }
          if (!this.query.trim() && this.otherChoices().length > 0) {
            if (this.editingShortcut || this.setting) {
              Text('已有地点').fontSize(16).fontWeight(FontWeight.Medium).fontColor(TripStyle.ink).width('100%')
            }
            Column() {
              ForEach(this.otherChoices(), (choice: SavedChoice, index: number) => {
                if (index > 0) { Divider().color(TripStyle.line) }
                this.addressRow(choice.label, placeHint(choice.place), true, this.sameSaved(choice), () => {
                  if (choice.fromTrip) this.finishPick(choice.place);
                  else this.pickPlace(choice.place, 'saved');
                })
              }, (choice: SavedChoice) => choice.place.placeId + '/' + this.sameSaved(choice).toString())
            }.width('100%').padding({ left: 16, right: 16 }).backgroundColor(TripStyle.surface).borderRadius(16)
          }
          if (!this.query.trim() && this.available && !this.setting && !this.editingShortcut &&
            !this.hideSetup && (!this.home || !this.work)) {
            TripFold({ label: '设置常用地点', icon: 'settings', open: this.setupOpen,
              action: () => { this.setupOpen = !this.setupOpen; } })
            if (this.setupOpen) {
              Column() {
                if (!this.home) {
                  TripRow({ label: '设置家并用于这次', icon: 'home', available: !this.locating && !this.selecting,
                    action: () => this.shortcut('home') })
                }
                if (!this.work) {
                  TripRow({ label: '设置公司并用于这次', icon: 'work', available: !this.locating && !this.selecting,
                    action: () => this.shortcut('work') })
                }
              }.width('100%').padding({ left: 14, right: 14 }).backgroundColor(TripStyle.surface).borderRadius(12)
            }
          }
          if (this.suggestions.length > 0) {
            Column() {
              ForEach(this.suggestions, (s: PlaceSuggestion, index: number) => {
                if (index > 0) { Divider().color(TripStyle.line) }
                this.addressRow(this.suggestionTitle(s), s.kind === 'district' ? '请继续输入区内的具体地点' : this.suggestionHint(s),
                  s.selectable && this.suggestionTitle(s) !== UNNAMED_SITE, this.sameSuggestion(s), () => this.pickSuggestion(s))
              }, (s: PlaceSuggestion) => s.suggestionKey + s.title + s.address + this.sameSuggestion(s).toString())
            }.width('100%').padding({ left: 16, right: 16 }).backgroundColor(TripStyle.surface).borderRadius(16)
          }
          if (this.submitted && this.results.length > 0) {
            Column() {
              ForEach(this.results, (place: Place, index: number) => {
                if (index > 0) { Divider().color(TripStyle.line) }
                this.addressRow(savedPlaceLabel(place), placeHint(place), savedPlaceLabel(place) !== UNNAMED_SITE, this.sameResult(place), () => this.pickPlace(place))
              }, (place: Place) => place.placeId + place.label + placeHint(place) + this.sameResult(place).toString())
            }.width('100%').padding({ left: 16, right: 16 }).backgroundColor(TripStyle.surface).borderRadius(16)
          }
        }.width('100%').padding({ bottom: 12 })
      }.layoutWeight(1).width('100%').align(Alignment.Top)
    }.width('100%').height('100%').padding({ top: 8, left: 16, right: 16, bottom: 12 }).backgroundColor(TripStyle.bg)
  }
}
