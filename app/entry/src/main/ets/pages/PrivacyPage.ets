import { openFeedback } from '../application/FeedbackService';
import { pilotMetrics } from '../application/PilotMetrics';
import { canUpload } from '../application/PilotUpload';
import { TripStyle, TripHeader, TripButton, TripNotice, TripLink, TripRow } from '../components/TripUI';
import { router } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { appContext } from '../config/AppContext';
import { privacyService, PrivacyChoice } from '../application/PrivacyService';
import { choiceTime, POLICY_DATE, privacyEpoch } from '../application/PrivacyGate';
import { recovery } from '../application/RecoveryService';
import { OPERATOR_NAME, PRIVACY_CONTACT, PRIVACY_POLICY_URL, PRIVACY_RIGHTS_URL, APP_FILING_NUMBER, HUAWEI_HOSTED } from '../config/PrivacyPublication';
import { openAgreement } from '../application/HostedPrivacy';

interface PrivacyParams { section?: string }

const FEEDBACK_RETENTION: string = '反馈由开发者本人处理。为排查和回复问题，必要的个人信息保留至结案，最迟在结案后 30 天内删除。问题描述和图片会保留用于改进产品，其中能识别个人的内容会一并去除。';

@Entry
@Component
struct PrivacyPage {
  @State section: string = 'settings';
  @State choice: PrivacyChoice = 'required';
  @State decisionTime: string = '';
  @State loaded: boolean = false;
  @State busy: boolean = false;
  @State note: string = '';
  @State summary: string = '';
  @State metricsEnabled: boolean = false;
  @State metricsSummary: string = '';
  @State metricsAction: string = '';
  @State hasRecovery: boolean = false;
  @State warning: string = '';
  private initialSection: string = 'settings';
  private scroller: Scroller = new Scroller();
  private unsubscribe: (() => void) | null = null;
  private revision: number = 0;

  aboutToAppear(): void {
    const params = router.getParams() as PrivacyParams | undefined;
    const section = params?.section;
    this.initialSection = section === 'terms' || section === 'privacy' ? section : 'settings';
    this.section = this.initialSection;
  }

  onPageShow(): void {
    this.unsubscribe?.();
    this.unsubscribe = recovery.subscribe(() => this.invalidate());
    this.refresh();
  }

  onPageHide(): void {
    this.unsubscribe?.();
    this.unsubscribe = null;
    this.revision++;
    this.summary = '';
    this.metricsSummary = '';
    this.metricsAction = '';
    this.warning = '';
    this.loaded = false;
  }

  private invalidate(): void {
    this.revision++;
    this.summary = '';
    this.metricsSummary = '';
    this.metricsAction = '';
    this.warning = '';
    if (!this.busy && recovery.isForeground()) this.refresh();
  }

  private async refresh(): Promise<void> {
    const token = ++this.revision;
    this.loaded = false;
    this.summary = '';
    this.metricsSummary = '';
    this.metricsAction = '';
    this.warning = '';
    this.note = '正在核对本机状态…';
    try {
      const choice = await privacyService.state();
      if (token !== this.revision) return;
      this.choice = choice;
      this.decisionTime = choiceTime() ? new Date(choiceTime()).toLocaleString() : '';
      if (this.section === 'metrics') {
        const enabled = await pilotMetrics.enabled();
        const counts = await pilotMetrics.summary();
        if (token !== this.revision) return;
        this.metricsEnabled = enabled;
        this.metricsSummary = counts;
      }
      this.loaded = true;
      this.note = '';
      if (this.section === 'summary') {
        this.note = '正在读取资料摘要…';
        const text = await privacyService.localSummary();
        const facts = await recovery.read();
        const hasRecords = facts.vehicles.length > 0 || facts.state === 'needsReview';
        if (token !== this.revision) return;
        this.hasRecovery = hasRecords;
        this.summary = text;
        this.note = text ? '' : '本机暂无可查资料。';
      }
    } catch (_) {
      if (token !== this.revision) return;
      this.note = '暂时无法核对选择或本机资料。可重试、阅读说明，或单独确认清除。';
    }
    if (this.section === 'erase' || this.section === 'withdraw') {
      let warning = '无法核实还有哪辆车待取。请先独立记好每辆车的位置。';
      try { warning = await privacyService.eraseWarning(this.section === 'withdraw'); } catch (_) {}
      if (token === this.revision) this.warning = warning;
    }
  }

  private async changeMetrics(action: string): Promise<void> {
    if (!this.loaded || this.section !== 'metrics' || this.busy) return;
    if (action !== 'enable' && this.metricsAction !== action) {
      this.metricsAction = action;
      return;
    }
    const token = this.revision;
    this.busy = true;
    this.note = '';
    try {
      if (action === 'clear') await pilotMetrics.clear();
      else await pilotMetrics.setEnabled(action === 'enable');
      if (token !== this.revision) return;
      await this.refresh();
    } catch (_) {
      if (token !== this.revision) return;
      this.loaded = false;
      this.metricsAction = '';
      this.metricsSummary = '';
      this.note = '无法确认使用统计的状态，请重新读取。';
    } finally {
      this.busy = false;
      if (!this.loaded && token !== this.revision && recovery.isForeground()) this.refresh();
    }
  }

  private statsExplanation(): string {
    return '按天汇总功能次数、耗时区间、系统版本和结果类别。本机保留最近 28 天的日报，防止重复计数的标记会随统计一起清空。不含搜索词、地点、路线、车位、备注或设备标识。' +
      (canUpload() ? '开启统计且允许联网规划时，才发送汇总数据。服务器保留 90 天日报。' :
        '此版本只在本机统计，不发送。');
  }

  private show(section: string): void {
    if (this.busy) return;
    this.section = section;
    this.scroller.scrollTo({ xOffset: 0, yOffset: 0 });
    this.refresh();
  }

  private back(): void {
    if (this.busy) return;
    if (this.metricsAction) { this.metricsAction = ''; return; }
    if (this.section === this.initialSection) router.back();
    else this.show(this.initialSection);
  }

  onBackPress(): boolean {
    if (this.busy) return true;
    if (this.section === this.initialSection) return false;
    this.back();
    return true;
  }

  private async confirm(): Promise<void> {
    if (this.busy) return;
    const action = this.section;
    if (action !== 'accept' && action !== 'withdraw' && action !== 'erase') return;
    if (action === 'accept' && !this.loaded) return;
    if ((action === 'erase' || action === 'withdraw') && !this.warning) return;
    this.busy = true;
    this.note = '正在处理，请稍候…';
    let result: string;
    try {
      if (action === 'erase') {
        await privacyService.clearTripData();
        result = '已清除本机出行数据。联网和定位选择单独保留。';
      } else if (action === 'withdraw') {
        await privacyService.decline();
        result = '已选择仅使用本机，仍可查看可用的本机记录。';
      } else {
        await privacyService.accept();
        result = '已开启联网规划。请返回原处继续。';
      }
      this.section = 'settings';
    } catch (error) {
      // Keep the user's retry explicit. Reading the repository here could resume
      // a pending erase and overwrite the failure message before it is seen.
      this.loaded = false;
      this.warning = '无法核实剩余线索。若还有车待取，请先独立记好实际停车处。';
      this.note = action === 'erase' ? '清除未完成，残留范围待核。请重试，重开后再核对。' :
        (error as Error).message || '设置未完成，请重试。';
      this.busy = false;
      return;
    }
    this.busy = false;
    await this.refresh();
    this.note = result + this.note;
  }

  private async copySummary(): Promise<void> {
    if (!this.summary || this.busy) return;
    this.busy = true;
    const token = this.revision;
    const epoch = privacyEpoch();
    try {
      const text = await privacyService.localSummary();
      if (!text || text !== this.summary || token !== this.revision || epoch !== privacyEpoch() ||
        !recovery.isForeground()) {
        await this.refresh();
        this.note = '资料有变化，核对后再复制。';
        return;
      }
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text));
      this.note = '摘要已复制到系统剪贴板。';
    } catch (_) { this.note = '复制未完成，请重新读取资料。'; }
    finally { this.busy = false; }
  }

  private async openRecovery(): Promise<void> {
    try { await router.pushUrl({ url: 'pages/RecoveryPage' }); }
    catch (_) { this.note = '暂时无法打开找车记录，请返回首页重试。'; }
  }

  private async feedback(): Promise<void> {
    if (this.busy) return;
    this.busy = true;
    const token = this.revision;
    try {
      const message = await openFeedback('other');
      if (token === this.revision) this.note = message;
    } finally { this.busy = false; }
  }

  private async viewDocument(section: string): Promise<void> {
    if (!HUAWEI_HOSTED) {
      this.show(section);
      return;
    }
    if (this.busy) return;
    const token = this.revision;
    this.busy = true;
    try {
      const message = await openAgreement(section === 'terms');
      if (this.revision === token) this.note = message;
    } finally { this.busy = false; }
  }

  private async external(url: string): Promise<void> {
    if (!url.startsWith('https://')) {
      this.note = '暂无可用的公开网址。可继续阅读本机说明。';
      return;
    }
    try {
      await appContext.get().startAbility({ action: 'ohos.want.action.viewData', uri: url,
        entities: ['entity.system.browsable'] });
    } catch (_) { this.note = '无法打开网页。请检查网络和浏览器，或继续阅读本机说明。'; }
  }

  @Builder
  paragraph(title: string, body: string) {
    Column({ space: 6 }) {
      Text(title).fontSize(18).lineHeight(25).fontWeight(FontWeight.Bold).fontColor(TripStyle.ink).width('100%')
      Text(body).fontSize(16).lineHeight(23).fontColor(TripStyle.ink).width('100%')
    }.alignItems(HorizontalAlign.Start).width('100%')
  }

  @Builder
  webLink(label: string, url: string) {
    TripButton({ label, kind: 'secondary', action: () => this.external(url) })
  }

  @Builder
  documentHeader() {
    Text('带车出行 · ' + POLICY_DATE + '更新').fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%')
    if (OPERATOR_NAME) { this.paragraph('运营者', OPERATOR_NAME) }
    else { this.paragraph('内部版本', '仅供内部核对。运营主体、受理方式和对外许可仍待确认。') }
  }

  @Builder
  policyText() {
    this.documentHeader()
    this.paragraph('本机记录', '车辆档案只保存车型、车辆标识和默认停放点。每趟可单独改车位和最后停放地点，行程结束不会改写默认停放点。家、公司、常停地点、草稿、进度和仍有效的方案保存在本机，用来比较走法和找回原车。应用没有行程账号同步。')
    this.paragraph('何时联网', '同意后，搜索词、限定范围和各段地点坐标、出行方式、适用时刻会发给华为地图服务（Map Kit），用于查地点、附近站点、停车点和路线。应用在手机上结合你的车辆、归处和查询结果。未给搜索范围时，华为可依据 IP 地址估计粗略位置。服务还使用应用、网络和系统信息。')
    this.webLink('浏览器查看华为地图隐私说明', 'https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/map-personal-privacy/')
    this.paragraph('定位可单独拒绝', '住址、停车位置和行踪可能涉及敏感信息。首次定位前另行询问，选择保存在本机，撤回联网同意后清除。允许后，新建行程时会尝试定位起点。拒绝或定位失败时使用第一辆车的默认停放点。可手动选点。跳过应用内询问后，可点“用当前位置”重新选择。每次定位都检查系统权限，获准后在前台取一次精确位置，交给华为地图转换坐标。选点还会把坐标交给华为查询附近地名或道路，帮助你核对位置。地名仅供参考，没查到时仍可使用定位或手选。拒绝不影响手动搜索。可在手机设置中关闭定位权限。')
    this.paragraph('查停车站口', '主动定位查站口时，会在你确认保存前把坐标和必要的站名交给华为查询附近站口。之后跳过也可能已发出查询。你可以手填站口、另写备注或跳过。')
    this.paragraph('为家或公司补地名', '仅在你点补地名时，将该处已保存的坐标发给华为地图查询附近地名，不获取你现在的位置。查不到可手选。补地名不会移动原位置或延长保存时间。')
    this.paragraph('地图资料何时失效', '地图返回的附近地名、地址、标识、坐标、候选、路线及依赖这些信息的记录，按需短存，从原取得时起最长 30 天。更短要求、已知更新、撤回或用途结束可使它们提前失效。设备定位与来源不明的资料从严处理。改名、转存和升级不会重新计时。失效后可能要重选地点。')
    this.paragraph('重开和升级', '应用运行时检查并清理。关机或长期未运行时，磁盘上可能还有过期资料，再运行时先核对和清理，失败时暂停使用受影响资料。升级后等待重新选择时，仍有保存依据的旧记录先隔离，期限照常计算。再次同意后只能继续使用仍有效的资料。只用本机会清理失去依据的资料。请先独立记好尚未取回的车。')
    this.paragraph('取车线索', '行程中可以在本机记录停车位置、站口和备注。确认取回或替换时清除相应旧线索。改算余程时，开始新方案后会清除未选车辆的停车线索。正常完成或提前结束都会清除本次停车位置和备注。升级时会清理旧版已结束行程的停车线索和以前另存的停车记录。')
    this.paragraph('档案和进度', '结束一趟不会一并删除车辆档案、家和公司。有效的档案地点仍可供选用。请核对实际车位。可核实的行程进度和车辆状态用于继续或调整这一趟。')
    this.paragraph('定位结果', '选用定位时，应用核对采集时间和精度。记录位置时可一并保存这两项。超过 60 秒、误差范围超过 100 米或无法核对的定位，请重试或手选。仍请根据现场情况确认实际车位。')
    this.paragraph('使用统计', this.statsExplanation() + '可在“隐私与数据”中关闭并清空统计。')
    this.paragraph('试用反馈', '点反馈会打开飞书问卷，应用不会自动附带诊断或本机资料。只需填写反馈描述，图片、手机号和邮箱均可不填。请先遮住截图里的住址、车牌、账号和通知。' + FEEDBACK_RETENTION)
    this.paragraph('外部操作', '主动打开花瓣地图时，相应地点、坐标或本段路线会交给花瓣，适用其隐私说明。点复制会写入系统剪贴板，系统或其他应用可能读到。清除本机出行数据无法追回已交给外部的内容。')
    this.paragraph('更正、撤回和删除', '可在车辆设置更正资料，在停车记录核对或删除找车线索。在“隐私与数据”查看或复制摘要、撤回联网同意，或确认清除全部出行数据。撤回后停止新的联网规划、定位和地图交接，清理失去依据的资料。已发请求可能已被处理。仍可主动打开反馈问卷和网页。联网选择、说明版本和选择时间单独保存。卸载或换机后可能无法找回本机记录。')
    this.paragraph('权利和帮助', '如需查阅、复制、更正、删除、限制处理、解释或复核，请说明涉及哪类记录。手机内资料可在本机办理。已交给客服的内容请通过原渠道处理。提出异议时可请求复核或依法申诉。请避免发送完整行程。')
    if (PRIVACY_CONTACT) { this.paragraph('咨询与受理', PRIVACY_CONTACT) }
    else { Text('内部版本暂未开放公开受理。').width('100%') }
    if (PRIVACY_POLICY_URL) { this.webLink('浏览器查看隐私政策', PRIVACY_POLICY_URL) }
    if (PRIVACY_RIGHTS_URL) { this.webLink('浏览器查看权利办理方式', PRIVACY_RIGHTS_URL) }
  }

  @Builder
  termsText() {
    this.documentHeader()
    this.paragraph('个人出行', '请仅处理你有权使用的地点和车辆资料。出发前核对各车归处、停车条件与实际班次。电瓶车用时按华为地图自行车路段用时的 0.6 倍估算，通行条件以现场为准。行驶中请勿操作手机。')
    this.paragraph('重开行程', '有效步骤可在本机继续。资料失效或实际情况变化时，先核对原车和已完成事项，再安排余程。请自行记好重要取车线索。')
    this.paragraph('地图服务许可', '在线地点与路线由华为地图服务提供。请遵守华为及供应商 TomTom 的适用许可，保留来源和权利标识。禁止擅自提取、复制、修改、建库、转售、再许可或公开分发地图内容。')
    this.webLink('浏览器查看华为地图服务协议', 'https://developer.huawei.com/consumer/cn/doc/app/hdc-agreement-mapkit-0000002735968990/')
    this.webLink('浏览器查看 TomTom 条款', 'https://www.tomtom.com/en-gb/legal/third-party-product-terms/')
  }

  @Builder
  settings() {
    Row({ space: 8 }) {
      Text(this.loaded ? this.choice === 'accepted' ? '联网已开启' : this.choice === 'declined' ? '仅用本机' : '联网待选择' :
        '联网设置').fontSize(18).fontWeight(FontWeight.Bold).fontColor(TripStyle.ink).layoutWeight(1)
      if (!this.loaded || this.choice === 'accepted') {
        TripLink({ label: '撤回联网同意', available: !this.busy, action: () => this.show('withdraw') })
      } else if (this.choice === 'declined') {
        TripLink({ label: '开启联网规划', action: () => this.show('accept') })
      }
    }.width('100%')
    if (this.loaded && this.decisionTime) {
      Text('上次选择  ' + this.decisionTime).fontSize(14).lineHeight(21).fontColor(TripStyle.muted)
    } else if (this.loaded && this.choice === 'declined') {
      Text('仅本次暂停联网，重开后请核对。').fontSize(14).fontColor(TripStyle.muted)
    }
    if (this.loaded && this.choice === 'required') {
      Text('先选是否联网，再查看资料。定位另行询问，也可手动选点。')
        .fontSize(16).lineHeight(23).fontColor(TripStyle.ink)
    }
    Column() {
      TripRow({ label: '填写试用反馈', icon: 'note', hint: '打开飞书问卷，不附带行程或本机统计', action: () => this.feedback() })
      Divider().color(TripStyle.line)
      TripRow({ label: '使用统计', icon: 'clock', action: () => this.show('metrics') })
      Divider().color(TripStyle.line)
      TripRow({ label: HUAWEI_HOSTED ? '隐私政策' : '隐私说明', icon: 'privacy', action: () => this.viewDocument('privacy') })
      Divider().color(TripStyle.line)
      TripRow({ label: '用户协议', icon: 'note', action: () => this.viewDocument('terms') })
      if (HUAWEI_HOSTED) {
        Divider().color(TripStyle.line)
        TripRow({ label: '个人信息权利与联系', icon: 'privacy', action: () => this.show('rights') })
      }
    }.width('100%')
    TripLink({ label: '清除本机出行数据', icon: 'delete', danger: true, action: () => this.show('erase') })
    if (APP_FILING_NUMBER) {
      Text('APP 备案号  ' + APP_FILING_NUMBER).fontSize(14).width('100%')
      this.webLink('浏览器查询备案', 'https://beian.miit.gov.cn')
    }
  }

  @Builder
  metrics() {
    if (this.loaded) {
      this.paragraph(this.metricsEnabled ? '使用统计已开启' : '使用统计已关闭', this.statsExplanation())
      if (canUpload() && this.metricsEnabled && this.choice !== 'accepted') {
        TripNotice({ message: '当前未允许联网规划，统计暂停发送。' })
      }
      if (this.metricsAction) {
        TripNotice({ message: (this.metricsAction === 'disable' ? '关闭后停止计数，同时' : '保持开关不变，') +
          (canUpload() ? '清空本机统计和待发送数据。已发送的日报不会撤回。' : '清空本机统计。') +
          '行程和车位会保留。清空后无法恢复统计。', kind: 'warning' })
        TripButton({ label: this.metricsAction === 'disable' ? '确认关闭并清空' : '确认清空统计',
          available: !this.busy, kind: 'destructive', action: () => this.changeMetrics(this.metricsAction) })
        TripButton({ label: '取消', available: !this.busy, kind: 'plain', action: () => { this.metricsAction = ''; } })
      } else {
        if (this.metricsEnabled) {
          Text('关闭或清空统计，都会保留行程和车位。').width('100%').fontSize(15).fontColor(TripStyle.ink)
        }
        TripButton({ label: this.metricsEnabled ? '关闭并清空统计' : '开启使用统计',
          available: !this.busy, kind: 'secondary', action: () => this.changeMetrics(this.metricsEnabled ? 'disable' : 'enable') })
        TripLink({ label: '仅清空本机统计', icon: 'delete', danger: true, action: () => this.changeMetrics('clear') })
      }
      this.paragraph('本机统计', this.metricsSummary || '暂无统计。')
    }
  }

  build() {
    Column({ space: TripStyle.gap }) {
      TripHeader({ title: this.section === 'privacy' ? '隐私说明' : this.section === 'terms' ? '用户协议' :
        this.section === 'metrics' ? '使用统计' : this.section === 'summary' ? '本机资料' : this.section === 'erase' ? '清除本机出行数据？' :
        this.section === 'withdraw' ? '仅使用本机资料？' : this.section === 'accept' ? '开启联网规划？' :
        this.section === 'rights' ? '个人信息权利与联系' : '隐私与数据',
        back: () => this.back() })
      Scroll(this.scroller) {
        Column({ space: TripStyle.gap }) {
          if (HUAWEI_HOSTED && (this.section === 'privacy' || this.section === 'terms' || this.section === 'rights')) {
            this.paragraph('手机上的记录', '返回“隐私与数据”可查看和复制资料摘要、撤回联网同意或清除出行数据。车辆与常用地点可在设置中修改。清除前请记好还要取的车。')
            this.paragraph('已提交的反馈', FEEDBACK_RETENTION)
            this.paragraph('撤回或申请处理', '要撤回同意、查阅、更正或删除已提交的内容，请通过下方受理渠道说明提交的大致时间和问题类别。无需提供完整路线或证件。')
            if (OPERATOR_NAME) { this.paragraph('运营者', OPERATOR_NAME) }
            if (PRIVACY_CONTACT) { this.paragraph('咨询与受理', PRIVACY_CONTACT) }
            TripButton({ label: '查看隐私政策', kind: 'secondary', action: () => this.viewDocument('privacy') })
            TripButton({ label: '查看用户协议', kind: 'secondary', action: () => this.viewDocument('terms') })
          } else if (this.section === 'privacy') { this.policyText() }
          else if (this.section === 'terms') { this.termsText() }
          else if (this.section === 'metrics') { this.metrics() }
          else if (this.section === 'summary') {
            Text(this.summary || this.note).fontSize(16).lineHeight(24).fontColor(TripStyle.ink).width('100%')
          } else if (this.section === 'erase' || this.section === 'withdraw') {
            if (this.section === 'erase') {
              this.paragraph('清除后无法撤销', '删除车辆、地点、草稿、方案和行程，包括本次车位和备注。' +
                (canUpload() ? '一并清空本机统计和待发送数据，已发送的日报不会撤回。' : '一并清空本机统计。') +
                '保留联网、定位和统计选择。外部地图、已提交的问卷和已复制内容需另行处理。')
            } else {
              this.paragraph('使用本机模式', '清除定位选择，停止新的联网规划、定位和地图交接。清理失去依据的地图资料，含相关车位和附近地名。已有路线可能无法继续。仍可查看可保留的进度和本人备注。之后可重新开启联网。')
            }
          } else if (this.section === 'accept') {
            this.paragraph(HUAWEI_HOSTED ? '是否使用联网地图？' : '请先阅读用户协议和隐私说明', '华为地图会收到搜索词、位置、出行方式和时间。定位另行询问，允许后，新行程会定位起点，也可用精确位置查附近地名或站口。可手动选点，随时撤回联网同意。')
          } else { this.settings() }
        }.alignItems(HorizontalAlign.Start).width('100%').padding(12).borderRadius(TripStyle.radius).backgroundColor(TripStyle.surface)
      }.width('100%').layoutWeight(1).align(Alignment.Top)
      if (this.section === 'erase' || this.section === 'withdraw') {
        TripNotice({ message: this.warning || '正在核对待取车辆…', kind: 'warning' })
      }
      if (this.section === 'settings' && this.loaded) {
        if (this.choice === 'required') {
          Row({ space: 8 }) {
            TripButton({ label: '联网规划', kind: 'secondary', available: !this.busy,
              action: () => this.show('accept') }).layoutWeight(1)
            TripButton({ label: '仅使用本机', kind: 'secondary', available: !this.busy,
              action: () => this.show('withdraw') }).layoutWeight(1)
          }.width('100%')
        } else {
          TripButton({ label: '查看本机资料', available: !this.busy, action: () => this.show('summary') })
        }
      }
      if (this.section === 'summary' && this.summary) {
        Text('复制后，其他应用可能读取剪贴板。')
          .width('100%').fontSize(14).lineHeight(21).fontColor(TripStyle.muted)
        Row({ space: 8 }) {
          if (this.hasRecovery) {
            TripButton({ label: '停车记录', kind: 'plain', available: !this.busy,
              action: () => this.openRecovery() }).layoutWeight(1)
          }
          TripButton({ label: '复制资料摘要', available: !this.busy,
            action: () => this.copySummary() }).layoutWeight(1)
        }.width('100%')
      }
      if (this.note && (this.section !== 'summary' || this.summary.length > 0)) {
        TripNotice({ message: this.note, kind: !this.loaded && !this.busy ? 'warning' : 'info' })
      }
      if ((!this.loaded || (this.section === 'summary' && !this.summary)) && !this.busy) {
        TripButton({ label: '重新读取', kind: 'secondary', action: () => this.refresh() })
      }
      if (this.section === 'erase' || this.section === 'withdraw' || this.section === 'accept') {
        Row({ space: 8 }) {
          TripButton({ label: '取消', kind: 'secondary', available: !this.busy,
            action: () => this.back() }).layoutWeight(1)
          TripButton({ label: this.section === 'erase' ? '确认清除全部' : this.section === 'withdraw' ? '确认仅用本机' : '同意并开启',
            kind: this.section === 'erase' ? 'destructive' : 'primary',
            available: !this.busy && (this.section === 'accept' ? this.loaded : this.warning.length > 0),
            action: () => this.confirm() }).layoutWeight(1)
        }.width('100%')
      }
    }.width('100%').height('100%').padding({ left: TripStyle.inset, right: TripStyle.inset, top: 6, bottom: 10 }).backgroundColor(TripStyle.bg)
  }
}
