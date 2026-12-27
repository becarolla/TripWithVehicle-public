/**
 * ApplicationService（API-SPEC §5 A1–A25 的本应用实现，除可选的 A17 意图解析）。
 *
 * 页面只调用这里；所有方法返回 Promise<Result<T>>。本层负责：
 * - 档案、会话、草稿、冻结快照、方案集、进度的编排与落盘；
 * - 新规划固定 Huawei，旧 Tencent 方案按原来源读取；
 *   新 POI/路网/算路数据单会话单供应商；
 * - 例外（产品规则）：用户系统定位的坐标归一化属于平台基础设施，固定走华为
 *   map.convertCoordinate，不随会话供应商/车型切换，不消耗腾讯 Key；
 * - 调用 CORE 的 TripPlanner / simulatePlanActions / 建议计算等纯领域函数，
 *   不在本层复制第二套规划、候选或指标算法；
 * - 完成步时只推进本趟人车位置，车辆档案仅由设置维护。
 */

import { common } from '@kit.AbilityKit';
import {
  Action,
  AppError,
  asAppError,
  Coord,
  CoordConversion,
  CoordSystem,
  EBIKE_ESTIMATE_POLICY,
  Place,
  PlaceRole,
  PlaceSearchResult,
  PlaceSuggestion,
  Plan,
  PlanningSession,
  PlanSet,
  ProviderCapabilities,
  ProviderId,
  Result,
  RouteLeg,
  TripContext,
  Vehicle,
  VehicleKind
} from '../domain/Models';
import { CoordinatePort, MapPort } from '../ports/MapPort';
import { TripPlanner } from '../domain/Planner';
import { NEAR_D_RADIUS_M, distanceBetweenPlaces } from '../domain/Candidates';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { simulatePlanActions, SimulationResult } from '../domain/State';
import { acceptSuggestion as acceptSuggestionOnSet, dismissSuggestion as dismissSuggestionOnSet } from '../domain/Metrics';
import {
  ActiveTrip,
  NavigationHandoff,
  PrepareTripInput,
  Profile,
  VehicleDefault,
  vehicleForTrip,
  Progress,
  StepProgress,
  TripDraft,
  TripDraftEdits
} from './Contracts';
import { Repository } from '../storage/Repository';
import { PreferencesRepository } from '../storage/PreferencesRepository';
import { HuaweiMapKitAdapter } from '../adapters/HuaweiMapKitAdapter';
import { SystemLocation } from '../adapters/SystemLocation';
import { ExternalNavigation } from '../adapters/ExternalNavigation';
import { dataEpoch, deadline, EXPIRED, inForeground, stamp, watchTemporary } from '../storage/RetentionClock';
import { checkOnlineSession, requireOnline, privacyEpoch } from './PrivacyGate';
import { UNNAMED_FIX } from '../components/PlaceNames';
import { needsShortcutName } from '../components/Format';
import { nearbyName } from '../adapters/NearbyName';
import { appContext } from '../config/AppContext';
import { AppConfig, utf8ByteLength } from '../config/AppConfig';

function ok<T>(data: T): Result<T> {
  return { ok: true, data: data };
}

function fail<T>(error: AppError): Result<T> {
  return { ok: false, error: error };
}

function nowSec(): number {
  return Math.floor(Date.now() / 1000);
}

// Two quick fixes must not share an identity even if the clock and random
// suffix coincide. Keep the existing prefix used by recovery and display.
let localSequence = 0;
function makeId(prefix: string): string {
  return prefix + '-' + Date.now().toString() + '-' + (++localSequence).toString() + '-' +
    Math.floor(Math.random() * 1000000000).toString();
}

function findVehicle(vehicles: Vehicle[], vehicleId: string): Vehicle | undefined {
  for (const v of vehicles) {
    if (v.vehicleId === vehicleId) {
      return v;
    }
  }
  return undefined;
}

export class TripService {
  private retired: boolean = false;
  private repo: Repository | null = null;
  private ports: Map<string, MapPort> = new Map();
  private platformCoordPort: CoordinatePort | null = null;
  private session: PlanningSession | null = null;
  private sessionLoaded: boolean = false;
  private planner: TripPlanner = new TripPlanner();

  retire(): void {
    this.retired = true;
    this.session = null;
    this.ports.clear();
    this.platformCoordPort = null;
  }

  private context(): common.UIAbilityContext {
    if (this.retired) throw new AppError('E_INVALID_STATE', '本机资料已更新，请返回首页重新操作', false);
    return appContext.get();
  }

  private repository(): Repository {
    if (this.retired) throw new AppError('E_INVALID_STATE', '本机资料已更新，请返回首页重新操作', false);
    if (this.repo === null) {
      this.repo = new PreferencesRepository(this.context());
    }
    return this.repo;
  }

  private port(providerId: ProviderId): MapPort {
    const existing = this.ports.get(providerId);
    if (existing !== undefined) {
      return existing;
    }
    if (providerId !== 'huaweimapkit') throw new AppError('E_CAPABILITY_UNAVAILABLE', '历史方案可在本机查看，请新建行程使用华为地图规划', false);
    const port: MapPort = new HuaweiMapKitAdapter(this.context());
    this.ports.set(providerId, port);
    return port;
  }

  /**
   * 平台基础设施：用户系统定位的坐标归一化固定调华为 map.convertCoordinate。
   * 与会话供应商、车型、planningSession 是否存在、腾讯 Key 是否注入都无关；
   * 这是“POI/路网/算路数据单供应商”规则之外明确保留的例外，不参与厂商路网混拼。
   */
  private platformCoord(): CoordinatePort {
    if (this.platformCoordPort === null) {
      this.platformCoordPort = new HuaweiMapKitAdapter(this.context());
    }
    return this.platformCoordPort;
  }

  private static providerForProfile(profile: Profile | null): ProviderId {
    // 新规划统一华为 MapKit：电瓶车业务模式用官方自行车路线 + 应用系数估算。
    // 旧腾讯会话仅按原来源只读/继续执行，不再用于新规划。
    return 'huaweimapkit';
  }

  private async loadSession(): Promise<PlanningSession | null> {
    if (!this.sessionLoaded) {
      this.session = await this.repository().loadSession();
      this.sessionLoaded = true;
    }
    return this.session;
  }

  private async requireSession(): Promise<PlanningSession> {
    const session = await this.loadSession();
    if (session !== null && session.status === 'active' && session.providerId === 'huaweimapkit') {
      return session;
    }
    if (session === null || session.status !== 'active') {
      throw new AppError('E_INVALID_STATE', '还没有进行中的规划会话，请先在首页开始规划', false);
    }
    // 旧的 active 腾讯会话不用于新规划：迁移成华为会话；旧行程重算会被引导重新确认。
    return this.openSession(await this.getProfile());
  }

  /** 建档选点先于首次保存车辆，不要求已经存在一份车辆档案；旧腾讯会话在此迁移。 */
  private async requirePlaceSession(): Promise<PlanningSession> {
    return this.ensureHuaweiSession();
  }

  /**
   * 所有新规划入口只允许华为会话：已有的 active 腾讯会话在此迁移成华为会话，
   * 旧历史/进行中方案仍按保存数据只读执行，不清档案、不改旧数值。
   */
  private async ensureHuaweiSession(): Promise<PlanningSession> {
    const session = await this.loadSession();
    if (session !== null && session.status === 'active' && session.providerId === 'huaweimapkit') {
      return session;
    }
    return this.openSession(await this.getProfile());
  }

  private async savePlace(place: Place): Promise<Place> {
    await this.repository().savePlaces([place]);
    return place;
  }

  private async requirePlace(placeId: string): Promise<Place> {
    const loaded = await this.repository().loadPlace(placeId);
    if (loaded === null) {
      throw new AppError('E_INVALID_STATE', '地点不存在：' + placeId, false);
    }
    return loaded;
  }

  // ---------------- A1 / A25 能力与会话 ----------------

  async getCapabilities(): Promise<Result<ProviderCapabilities>> {
    try {
      const session = await this.ensureHuaweiSession();
      const capabilities = await this.port(session.providerId).getCapabilities();
      return ok(capabilities);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  async getSession(): Promise<PlanningSession | null> {
    return this.loadSession();
  }

  async startPlanningSession(): Promise<Result<PlanningSession>> {
    try {
      const profile = await this.getProfile();
      if (profile === null || profile.vehicles.length === 0) {
        throw new AppError('E_INVALID_STATE', '请先保存至少一辆车', false);
      }
      return ok(await this.openSession(profile));
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  private async openSession(profile: Profile | null): Promise<PlanningSession> {
      const providerId = TripService.providerForProfile(profile);
      const kinds: VehicleKind[] = [];
      if (profile !== null) {
        for (const v of profile.vehicles) {
          kinds.push(v.kind);
        }
      }
      const existing = await this.loadSession();
      if (existing !== null && existing.status === 'active' && existing.providerId === providerId) {
        return existing;
      }
      if (existing !== null && existing.status === 'active') {
        const invalidated: PlanningSession = {
          sessionId: existing.sessionId,
          providerId: existing.providerId,
          vehicleKinds: existing.vehicleKinds,
          status: 'invalidated',
          startedAtSec: existing.startedAtSec
        };
        await this.repository().saveSession(invalidated);
      }
      const created: PlanningSession = {
        sessionId: makeId('s'),
        providerId: providerId,
        vehicleKinds: kinds,
        status: 'active',
        startedAtSec: nowSec()
      };
      this.session = created;
      this.sessionLoaded = true;
      await this.repository().saveSession(created);
      return created;
  }

  // ---------------- A21 / A8 档案 ----------------

  async getProfile(): Promise<Profile | null> {
    return this.repository().loadProfile();
  }

  async loadProfile(): Promise<Result<Profile | null>> {
    try {
      const profile = await this.repository().loadProfile();
      return ok(profile);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  // One guarded snapshot for the settings summary, without one sweep per saved point.
  async profilePlaces(profile: Profile): Promise<Place[]> {
    const ids = profile.vehicles.map(v => v.goalPlaceId).concat(profile.knownParkingPlaceIds);
    return ids.length ? this.repository().loadPlaces(ids) : [];
  }

  // Saving a shortcut must never replace vehicle edits with a stale screen copy.
  async saveShortcut(role: 'home' | 'work', placeId: string, previousId?: string): Promise<Result<Profile>> {
    try {
      const repo = this.repository();
      const saved = await repo.saveShortcut(role, placeId, previousId);
      return ok(saved);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  async saveProfile(profile: Profile, expected?: string): Promise<Result<Profile>> {
    try {
      if (profile.vehicles.length === 0) {
        throw new AppError('E_INVALID_STATE', '至少保存一辆车', false);
      }
      const prior = await this.repository().loadProfile();
      let carCount = 0;
      let ebikeCount = 0;
      const seen: Map<string, boolean> = new Map();
      for (const v of profile.vehicles) {
        if (v.kind === 'car') {
          carCount++;
        } else {
          ebikeCount++;
        }
        if (seen.has(v.vehicleId)) {
          throw new AppError('E_INVALID_STATE', '车辆 id 重复：' + v.vehicleId, false);
        }
        seen.set(v.vehicleId, true);
        const known = prior?.vehicles.find(old => old.vehicleId === v.vehicleId && old.kind === v.kind);
        const goal = await this.repository().loadPlace(v.goalPlaceId);
        if (goal === null && !(known && !known.goalPlaceId && !v.goalPlaceId)) {
          throw new AppError('E_INVALID_STATE', '默认停放点不可用，请重新选择', false);
        }
      }
      if (carCount > 1 || ebikeCount > 1) {
        throw new AppError('E_INVALID_STATE', '最多一辆汽车和一辆电瓶车', false);
      }
      if (profile.homePlaceId !== undefined) {
        const home = await this.repository().loadPlace(profile.homePlaceId);
        if (home === null) {
          throw new AppError('E_INVALID_STATE', '家的地点不存在，请重新选择', false);
        }
      }
      if (profile.workPlaceId !== undefined) {
        const work = await this.repository().loadPlace(profile.workPlaceId);
        if (work === null) {
          throw new AppError('E_INVALID_STATE', '公司的地点不存在，请重新选择', false);
        }
      }
      const saved: Profile = {
        profileId: profile.profileId.length === 0 ? makeId('profile') : profile.profileId,
        vehicles: profile.vehicles.map((v: VehicleDefault): VehicleDefault => {
          return { vehicleId: v.vehicleId, kind: v.kind, goalPlaceId: v.goalPlaceId };
        }),
        knownParkingPlaceIds: profile.knownParkingPlaceIds,
        updatedAtSec: nowSec()
      };
      if (profile.homePlaceId !== undefined) {
        saved.homePlaceId = profile.homePlaceId;
      }
      if (profile.workPlaceId !== undefined) {
        saved.workPlaceId = profile.workPlaceId;
      }
      await this.repository().saveProfile(saved, expected);
      // 档案保存后统一迁移到华为会话：不再有“含电瓶车必须腾讯”的旧规则。
      await this.ensureHuaweiSession();
      return ok(saved);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  // ---------------- A18 停放确认以外的地点保存 ----------------

  async saveUserPlace(label: string, coord: Coord, role: PlaceRole): Promise<Result<Place>> {
    try {
      const place: Place = {
        placeId: makeId('p-user'), source: 'manual', acquiredAtMs: Date.now(),
        label: label,
        coord: coord,
        roles: [role],
        origin: 'user'
      };
      const saved = await this.savePlace(place);
      return ok(saved);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  async loadPlaceById(placeId: string): Promise<Place | null> {
    try {
      return await this.requirePlace(placeId);
    } catch (error) {
      return null;
    }
  }

  /** 采用一条供应商搜索结果作为地点（用户提交搜索后选中）。 */
  async adoptPlace(place: Place, role: PlaceRole): Promise<Result<Place>> {
    try {
      const roled = this.withRole(place, role);
      if (!deadline(roled, Date.now()) && roled.origin === 'provider') throw new Error(EXPIRED);
      const saved = await this.savePlace(roled);
      return ok(saved);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  async loadTripContext(tripId: string): Promise<Result<TripContext | null>> {
    try {
      const trip = await this.repository().loadTripContext(tripId);
      return ok(trip);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  // ---------------- A2 / A19 / A3 / A4 / A20 地点与坐标 ----------------

  // Capture both generations before even the first session or trip read.
  private mapRequestGuard(stillCurrent: () => boolean = (): boolean => true): () => void {
    const consent = privacyEpoch();
    const generation = dataEpoch();
    const check = (): void => {
      checkOnlineSession(consent);
      if (this.retired || generation !== dataEpoch() || !stillCurrent()) throw new Error(EXPIRED);
    };
    check();
    return check;
  }

  async searchPlaces(query: string, near?: Coord, limit?: number): Promise<Result<PlaceSearchResult>> {
    try {
      const check = this.mapRequestGuard();
      const session = await this.requirePlaceSession();
      check();
      const trimmed = query.trim();
      if (trimmed.length === 0) {
        throw new AppError('E_DATA_UNAVAILABLE', '请输入要搜索的地点', false);
      }
      if (utf8ByteLength(trimmed) > AppConfig.QUERY_MAX_UTF8_BYTES) {
        throw new AppError(
          'E_DATA_UNAVAILABLE',
          '搜索词超过 ' + AppConfig.QUERY_MAX_UTF8_BYTES.toString() + ' 字节，请缩短后再搜索',
          false
        );
      }
      const acquired = Date.now();
      const result = await this.port(session.providerId).searchPlaces(trimmed, near, limit);
      check();
      for (const place of result.places) {
        place.source = 'map';
        stamp(place, acquired);
        watchTemporary(place);
      }
      await this.repository().observePlaces(result.places, check);
      check();
      return ok(result);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  async suggestPlaces(
    query: string,
    near?: Coord,
    limit?: number,
    region?: string,
    regionFix?: 0 | 1
  ): Promise<Result<PlaceSuggestion[]>> {
    try {
      const check = this.mapRequestGuard();
      const session = await this.requirePlaceSession();
      check();
      const trimmed = query.trim();
      if (trimmed.length === 0) {
        return ok([]);
      }
      if (utf8ByteLength(trimmed) > AppConfig.QUERY_MAX_UTF8_BYTES) {
        throw new AppError(
          'E_DATA_UNAVAILABLE',
          '输入超过 ' + AppConfig.QUERY_MAX_UTF8_BYTES.toString() + ' 字节，请缩短',
          false
        );
      }
      const acquired = Date.now();
      const list = await this.port(session.providerId).suggestPlaces(trimmed, near, limit, region, regionFix);
      check();
      for (const suggestion of list) {
        suggestion.source = 'map';
        stamp(suggestion, acquired);
        watchTemporary(suggestion);
      }
      return ok(list);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  async nearby(center: Coord, radiusM: number, keyword: string, limit?: number): Promise<Result<Place[]>> {
    try {
      const check = this.mapRequestGuard();
      const session = await this.requireSession();
      check();
      if (radiusM < 10 || radiusM > 1000) {
        throw new AppError('E_INVALID_STATE', '周边半径必须在 10–1000 米之间', false);
      }
      const acquired = Date.now();
      const places = await this.port(session.providerId).nearby(center, radiusM, keyword, limit);
      check();
      for (const p of places) { p.source = 'map'; stamp(p, acquired); watchTemporary(p); }
      await this.repository().observePlaces(places, check);
      check();
      return ok(places);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  async getLocation(): Promise<Result<Coord>> {
    try {
      const coord = await SystemLocation.getCurrentLocation(this.context());
      return ok(coord);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  async normalize(c: Coord, target: CoordSystem): Promise<Result<CoordConversion>> {
    try {
      const conversion = await this.platformCoord().normalize(c, target);
      return ok(conversion);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  /** 新行程起点与手动定位共用系统授权、坐标转换和地点命名。 */
  async currentLocationPlace(_label: string, role: PlaceRole, stillWanted: () => boolean = () => true,
    automaticOrigin: boolean = false): Promise<Result<Place>> {
    try {
      const acquired = Date.now();
      const epoch = dataEpoch();
      const consent = privacyEpoch();
      const check = (): void => {
        if (!stillWanted() || !inForeground() || epoch !== dataEpoch() || consent !== privacyEpoch()) throw new Error(EXPIRED);
      };
      check();
      const raw = await SystemLocation.getCurrentLocation(this.context(), automaticOrigin, check);
      const validate = (): void => {
        check();
        const now = Date.now();
        const captured = raw.capturedAtMs;
        if (captured === undefined || !Number.isSafeInteger(captured) || captured > now || now - captured > 60000 ||
          acquired > now || !raw.accuracyM || !Number.isFinite(raw.accuracyM) || raw.accuracyM < 0 || raw.accuracyM > 100) {
          throw new AppError('E_INVALID_STATE', '定位已过时或精度不足，请重新定位或搜索地点。', false);
        }
      };
      validate();
      let timer: number | undefined;
      let converted: CoordConversion;
      try {
        const timeout = new Promise<CoordConversion>((_resolve, reject) => {
          timer = setTimeout(() => reject(new Error('坐标转换超时，请重试或手动选点。')), 3000);
        });
        converted = await Promise.race([this.platformCoord().normalize(raw, 'GCJ02'), timeout]);
      } finally {
        if (timer !== undefined) clearTimeout(timer);
      }
      validate();
      const fix = converted.output;
      if (fix.system !== 'GCJ02' || !Number.isFinite(fix.lat) || Math.abs(fix.lat) > 90 ||
        !Number.isFinite(fix.lng) || Math.abs(fix.lng) > 180) throw new Error('定位未成功，请重新定位或搜索地点。');
      fix.capturedAtMs = raw.capturedAtMs;
      fix.accuracyM = raw.accuracyM;
      // Check again inside the authorized SDK callback as well as across both awaits.
      const name = await nearbyName(this.context(), fix, validate, role === 'home' || role === 'work');
      validate();
      const place: Place = {
        placeId: makeId('p-loc'), label: name ? '近' + name : UNNAMED_FIX,
        coord: fix, source: name ? 'mixed' : 'location', roles: [role], origin: 'user'
      };
      if (name) place.nearNameProvider = 'huaweimapkit';
      stamp(place, Math.min(acquired, raw.capturedAtMs ?? acquired));
      await this.repository().savePlaces([place], validate);
      validate();
      return ok(place);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  // Explicit action on a previously stored coordinate. Never use the current
  // device position or renew the original fix's retention period.
  async nameShortcut(role: 'home' | 'work', id: string, wanted: () => boolean): Promise<Result<Place>> {
    try {
      const epoch = dataEpoch();
      const consent = privacyEpoch();
      const repo = this.repository();
      await requireOnline();
      const profile = await repo.loadProfile();
      if (!id || (role === 'home' ? profile?.homePlaceId : profile?.workPlaceId) !== id) throw new Error(EXPIRED);
      const place = await repo.loadPlace(id);
      if (!place?.coord || !needsShortcutName(place)) throw new Error(EXPIRED);
      const fix = place.coord;
      if (!Number.isFinite(fix.lat) || Math.abs(fix.lat) > 90 || !Number.isFinite(fix.lng) || Math.abs(fix.lng) > 180 ||
        !fix.accuracyM || !Number.isFinite(fix.accuracyM) || fix.accuracyM < 0 || fix.accuracyM > 100) {
        throw new AppError('E_INVALID_STATE', '无法核对原定位精度，请搜索地址或重新定位。', false);
      }
      const check = (): void => {
        if (!wanted() || !inForeground() || epoch !== dataEpoch() || consent !== privacyEpoch() ||
          !deadline(place, Date.now())) throw new Error(EXPIRED);
      };
      check();
      const name = await nearbyName(this.context(), fix, check, true);
      check();
      if (!name) throw new AppError('E_PROVIDER_UNAVAILABLE', '未找到可靠的中文地名，原位置未变。可搜索地址改选。', true);
      const updated = await repo.nameShortcut(role, place, '近' + name, check);
      check();
      return ok(updated);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  // ---------------- A24 采用提示 ----------------

  async adoptSuggestion(s: PlaceSuggestion): Promise<Result<Place>> {
    try {
      const session = await this.requirePlaceSession();
      if (!s.selectable || s.coord === undefined || s.suggestionKey.length === 0) {
        throw new AppError('E_INVALID_STATE', '这条提示不能作为地点（缺少 id 或坐标）', false);
      }
      if (!deadline(s, Date.now())) throw new Error(EXPIRED);
      const placeId = 'p-' + session.providerId + '-' + s.suggestionKey;
      const place: Place = {
        placeId: placeId,
        source: 'map', acquiredAtMs: s.acquiredAtMs, expiresAtMs: s.expiresAtMs,
        label: s.title.length === 0 ? (s.address === undefined ? '未命名地点' : s.address) : s.title,
        coord: s.coord,
        roles: [],
        origin: 'provider',
        providerRef: {
          provider: session.providerId,
          providerId: s.suggestionKey,
          sessionId: session.sessionId,
          queriedAtSec: Math.floor(s.acquiredAtMs! / 1000)
        }
      };
      if (s.address !== undefined) {
        place.address = s.address;
      }
      const saved = await this.savePlace(place);
      return ok(saved);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  // ---------------- A6 / A7 / A22 / A23 本次确认 ----------------

  async prepareTrip(input: PrepareTripInput): Promise<Result<TripDraft>> {
    try {
      const session = await this.requireSession();
      const profile = await this.getProfile();
      if (profile === null) {
        throw new AppError('E_INVALID_STATE', '请先保存车辆档案', false);
      }
      const errand = await this.savePlace(this.withRole(input.errand, 'errand'));
      let origin: Place;
      if (input.originKind === 'custom' || input.originKind === 'saved') {
        if (input.originPlace === undefined) {
          throw new AppError('E_INVALID_STATE', '缺少本次起点', false);
        }
        origin = await this.savePlace(this.withRole(input.originPlace, 'vehicleAccess'));
      } else {
        throw new AppError('E_INVALID_STATE', '请先用当前位置或搜索确认本次起点', false);
      }
      let goal: Place;
      let kind = input.goalKind;
      if (kind === 'home' || kind === 'work') {
        // The shortcut is only a default. Once shown, the concrete destination
        // stays with this trip even if the shortcut moves or is removed.
        const shortcut = kind === 'home' ? profile.homePlaceId : profile.workPlaceId;
        const shown = input.goalPlace;
        const id = shown?.placeId ?? shortcut;
        const saved = id ? await this.repository().loadPlace(id) : null;
        if (!saved?.coord || (shown && (shown.label !== saved.label || shown.coord?.lat !== saved.coord.lat ||
          shown.coord?.lng !== saved.coord.lng || shown.coord?.system !== saved.coord.system))) {
          throw new AppError('E_INVALID_STATE', '原终点已不可用，请重新选择本次终点。', false);
        }
        goal = saved;
        if (saved.placeId !== shortcut) kind = 'custom';
      } else {
        if (input.goalPlace === undefined) {
          throw new AppError('E_INVALID_STATE', '缺少办完之后的终点', false);
        }
        goal = await this.savePlace(this.withRole(input.goalPlace, 'personGoal'));
      }
      const loadedDraft = input.existingDraftId === undefined
        ? null : await this.repository().loadDraft(input.existingDraftId);
      // 只复用“未确认 + 同办事点 + 同会话 + 同供应商”的草稿；旧腾讯/旧会话/已确认草稿一律新开。
      const reusableDraft = loadedDraft !== null && loadedDraft.confirmed !== true &&
        loadedDraft.errandPlaceId === errand.placeId &&
        loadedDraft.sessionId === session.sessionId &&
        loadedDraft.providerId === session.providerId ? loadedDraft : null;
      const vehicles = this.mergeDraftVehicles(
        profile,
        input.vehicles === undefined
          ? (reusableDraft === null ? undefined : reusableDraft.vehicles)
          : input.vehicles
      );
      // 出发车每次按“启用车辆 + 当前起点”重算，不继承旧草稿的自动主车。
      const draft: TripDraft = {
        draftId: reusableDraft === null ? makeId('d') : reusableDraft.draftId,
        originPlaceId: origin.placeId,
        errandPlaceId: errand.placeId,
        personGoalPlaceId: goal.placeId,
        personGoalKind: kind,
        vehicles: vehicles,
        confirmed: false,
        sessionId: session.sessionId,
        providerId: session.providerId
      };
      const primaryVehicleId = TripService.defaultPrimary(vehicles, origin.placeId);
      if (primaryVehicleId !== undefined) {
        draft.primaryVehicleId = primaryVehicleId;
      }
      const departure = reusableDraft !== null && reusableDraft.departureTimeSec !== undefined
        ? reusableDraft.departureTimeSec : nowSec();
      draft.departureTimeSec = departure;
      if (reusableDraft !== null && reusableDraft.returnDepartureTimeSec !== undefined) {
        draft.returnDepartureTimeSec = reusableDraft.returnDepartureTimeSec;
      }
      await this.repository().saveDraft(draft);
      return ok(draft);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  /** 本趟从每辆车的默认停放点开始并停回原处，只合并本趟明确选择。 */
  private mergeDraftVehicles(profile: Profile, overrides: Vehicle[] | undefined): Vehicle[] {
    const byId: Map<string, Vehicle> = new Map();
    if (overrides !== undefined) {
      for (const v of overrides) {
        byId.set(v.vehicleId, v);
      }
    }
    const out: Vehicle[] = [];
    for (const pv of profile.vehicles) {
      const copy = vehicleForTrip(pv);
      const ov = byId.get(pv.vehicleId);
      if (ov !== undefined && ov.kind === pv.kind) {
        copy.currentPlaceId = ov.currentPlaceId;
        copy.goalPlaceId = ov.goalPlaceId;
        copy.usableThisTrip = ov.usableThisTrip;
      }
      out.push(copy);
    }
    return out;
  }

  /** 出发车默认：已启用车辆里 current==origin 优先，否则稳定顺序第一辆。 */
  private static defaultPrimary(vehicles: Vehicle[], originPlaceId: string): string | undefined {
    for (const v of vehicles) {
      if (v.usableThisTrip && v.currentPlaceId === originPlaceId) {
        return v.vehicleId;
      }
    }
    for (const v of vehicles) {
      if (v.usableThisTrip) {
        return v.vehicleId;
      }
    }
    return undefined;
  }

  private withRole(place: Place, role: PlaceRole): Place {
    let has = false;
    for (const r of place.roles) {
      if (r === role) {
        has = true;
      }
    }
    const roles = has ? place.roles.slice() : place.roles.concat([role]);
    const copy: Place = {
      placeId: place.placeId,
      label: place.label,
      coord: place.coord,
      roles: roles,
      origin: place.origin, source: place.source, acquiredAtMs: place.acquiredAtMs, expiresAtMs: place.expiresAtMs
    };
    if (place.nearNameProvider) copy.nearNameProvider = place.nearNameProvider;
    if (place.address !== undefined) {
      copy.address = place.address;
    }
    if (place.providerRef !== undefined) {
      copy.providerRef = place.providerRef;
    }
    return copy;
  }

  async saveDraft(draft: TripDraft): Promise<Result<TripDraft>> {
    try {
      await this.repository().saveDraft(draft);
      return ok(draft);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  async loadDraft(draftId?: string): Promise<Result<TripDraft | null>> {
    try {
      const draft = await this.repository().loadDraft(draftId);
      return ok(draft);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  async confirmTrip(draftId: string, edits?: TripDraftEdits): Promise<Result<TripContext>> {
    try {
      const session = await this.requireSession();
      const loaded = await this.repository().loadDraft(draftId);
      if (loaded === null) {
        throw new AppError('E_INVALID_STATE', '没有找到本次草稿，请重新确认', false);
      }
      const draft = this.applyEdits(loaded, edits);
      if (draft.originPlaceId === undefined || draft.errandPlaceId === undefined ||
        draft.personGoalPlaceId === undefined) {
        throw new AppError('E_INVALID_STATE', '草稿缺少起点、办事点或终点', false);
      }
      if (draft.sessionId !== undefined && draft.sessionId !== session.sessionId) {
        throw new AppError('E_INVALID_STATE', '规划会话已更换，请重新确认目的地', false);
      }
      const origin = await this.requirePlace(draft.originPlaceId);
      const errand = await this.requirePlace(draft.errandPlaceId);
      const goal = await this.requirePlace(draft.personGoalPlaceId);

      const activeVehicles: Vehicle[] = [];
      for (const v of draft.vehicles) {
        if (v.usableThisTrip) {
          activeVehicles.push(v);
        }
      }
      if (activeVehicles.length === 0) {
        throw new AppError('E_INVALID_STATE', '本次至少要确认一辆车', false);
      }
      // 只有 edits.primaryVehicleId 算显式输入；自动 primary 一律按最新车辆 + 起点重算，
      // 不让旧草稿里的自动主车冒充显式选择。
      let primaryVehicleId: string | undefined = undefined;
      const explicitPrimary = edits === undefined ? undefined : edits.primaryVehicleId;
      if (explicitPrimary !== undefined) {
        for (const v of activeVehicles) {
          if (v.vehicleId === explicitPrimary) {
            primaryVehicleId = explicitPrimary;
          }
        }
      }
      if (primaryVehicleId === undefined) {
        primaryVehicleId = TripService.defaultPrimary(activeVehicles, draft.originPlaceId);
      }
      for (const v of activeVehicles) {
        await this.requirePlace(v.currentPlaceId);
        await this.requirePlace(v.goalPlaceId);
      }
      // 电瓶车不再要求腾讯会话：新的华为会话用官方自行车路线 + 应用系数估算。

      const places: Place[] = [origin, errand, goal];
      for (const v of activeVehicles) {
        places.push(await this.requirePlace(v.currentPlaceId));
        places.push(await this.requirePlace(v.goalPlaceId));
      }
      const profile = await this.getProfile();
      const knownParking: string[] = profile === null ? [] : profile.knownParkingPlaceIds.slice();
      for (const id of knownParking) {
        const place = await this.repository().loadPlace(id);
        if (place !== null) {
          places.push(place);
        }
      }

      const departure = draft.departureTimeSec === undefined ? nowSec() : draft.departureTimeSec;
      const trip: TripContext = {
        tripId: makeId('trip'),
        sessionId: session.sessionId,
        providerId: session.providerId,
        origin: origin,
        errand: errand,
        personGoal: goal,
        vehicles: activeVehicles,
        departureTimeSec: departure,
        parkingConfirmations: [],
        places: places,
        knownParkingPlaceIds: knownParking
      };
      if (primaryVehicleId !== undefined) {
        trip.primaryVehicleId = primaryVehicleId;
      }
      if (draft.returnDepartureTimeSec !== undefined) {
        trip.returnDepartureTimeSec = draft.returnDepartureTimeSec;
      }
      if (AppConfig.EVENT_BUFFER !== undefined) {
        trip.eventBuffer = AppConfig.EVENT_BUFFER;
      }
      await this.repository().saveTripContext(trip);

      const confirmedDraft = this.copyDraft(draft);
      confirmedDraft.confirmed = true;
      await this.repository().saveDraft(confirmedDraft);
      return ok(trip);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  private copyDraft(draft: TripDraft): TripDraft {
    const copy: TripDraft = {
      draftId: draft.draftId,
      vehicles: draft.vehicles,
      confirmed: draft.confirmed
    };
    if (draft.originPlaceId !== undefined) {
      copy.originPlaceId = draft.originPlaceId;
    }
    if (draft.errandPlaceId !== undefined) {
      copy.errandPlaceId = draft.errandPlaceId;
    }
    if (draft.personGoalPlaceId !== undefined) {
      copy.personGoalPlaceId = draft.personGoalPlaceId;
    }
    if (draft.personGoalKind !== undefined) {
      copy.personGoalKind = draft.personGoalKind;
    }
    if (draft.departureTimeSec !== undefined) {
      copy.departureTimeSec = draft.departureTimeSec;
    }
    if (draft.returnDepartureTimeSec !== undefined) {
      copy.returnDepartureTimeSec = draft.returnDepartureTimeSec;
    }
    if (draft.primaryVehicleId !== undefined) {
      copy.primaryVehicleId = draft.primaryVehicleId;
    }
    if (draft.sessionId !== undefined) {
      copy.sessionId = draft.sessionId;
    }
    if (draft.providerId !== undefined) {
      copy.providerId = draft.providerId;
    }
    return copy;
  }

  private applyEdits(draft: TripDraft, edits?: TripDraftEdits): TripDraft {
    if (edits === undefined) {
      return draft;
    }
    const copy = this.copyDraft(draft);
    if (edits.originPlaceId !== undefined) {
      copy.originPlaceId = edits.originPlaceId;
    }
    if (edits.personGoalPlaceId !== undefined) {
      copy.personGoalPlaceId = edits.personGoalPlaceId;
    }
    if (edits.primaryVehicleId !== undefined) {
      copy.primaryVehicleId = edits.primaryVehicleId;
    }
    if (edits.vehicles !== undefined) {
      copy.vehicles = edits.vehicles;
    }
    if (edits.departureTimeSec !== undefined) {
      copy.departureTimeSec = edits.departureTimeSec;
    }
    if (edits.returnDepartureTimeSec !== undefined) {
      copy.returnDepartureTimeSec = edits.returnDepartureTimeSec;
    }
    return copy;
  }

  // ---------------- A9 / A10 / A11 / A18 方案与建议 ----------------

  async planTrip(tripId: string): Promise<Result<PlanSet>> {
    try {
      const trip = await this.repository().loadTripContext(tripId);
      if (trip === null) {
        throw new AppError('E_INVALID_STATE', '找不到本次行程快照，请重新确认', false);
      }
      const session = await this.requireSession();
      if (session.sessionId !== trip.sessionId) {
        throw new AppError('E_INVALID_STATE', '规划会话已失效，请重新开始规划', false);
      }
      if (trip.providerId !== 'huaweimapkit') {
        throw new AppError(
          'E_CAPABILITY_UNAVAILABLE',
          '旧腾讯方案只能按原来源继续执行；请新建华为规划会话并重新确认目的地',
          false
        );
      }
      const acquired = Date.now();
      const epoch = dataEpoch();
      const planSet = await this.planner.plan(trip, this.port(trip.providerId));
      if (epoch !== dataEpoch()) throw new Error(EXPIRED);
      let end = Infinity;
      for (const place of planSet.places) {
        const original = trip.places.find(p => p.placeId === place.placeId);
        place.source = original?.source ?? 'map';
        stamp(place, Math.min(acquired, original?.acquiredAtMs ?? acquired), original?.expiresAtMs);
        end = Math.min(end, place.expiresAtMs!);
      }
      stamp(planSet, acquired, end);
      const diagnostics = this.planner.lastDiagnostics;
      if (diagnostics !== null) {
        // 调试构建专用：只输出已脱敏的聚合字段（无坐标/无 Key/无 URL/无原始 message）。
        hilog.info(0x0000, 'TRIPDIAG', JSON.stringify(diagnostics));
      }
      const expandedTrip = this.copyTrip(trip);
      expandedTrip.places = planSet.places;
      await this.repository().savePlaces(planSet.places);

      await this.repository().saveTripContext(expandedTrip);
      await this.persistPlanSet(tripId, planSet);
      return ok(planSet);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  /** 页面重进时复用已算好的方案，避免重复查询供应商。 */
  async ensurePlanSet(tripId: string): Promise<Result<PlanSet>> {
    const stored = await this.repository().loadPlanSet(tripId);
    if (stored !== null && stored.inputSignature.length > 0) {
      // 旧腾讯方案按原来源只读复用；华为方案必须在同一估算口径下才复用。
      const legacySource = stored.providerId !== 'huaweimapkit';
      const storedPolicy = stored.estimatePolicyVersion === undefined
        ? '' : stored.estimatePolicyVersion;
      if (legacySource || storedPolicy === EBIKE_ESTIMATE_POLICY) {
        return ok(stored);
      }
    }
    return await this.planTrip(tripId);
  }

  private async persistPlanSet(tripId: string, planSet: PlanSet): Promise<void> {
    await this.repository().savePlanSet(tripId, planSet);
  }

  private async requirePlanSet(tripId: string): Promise<PlanSet> {
    const loaded = await this.repository().loadPlanSet(tripId);
    if (loaded === null) {
      throw new AppError('E_INVALID_STATE', '没有已算好的方案，请先生成方案', false);
    }
    return loaded;
  }

  async acceptSuggestion(tripId: string, suggestionId: string): Promise<Result<PlanSet>> {
    try {
      const planSet = await this.requirePlanSet(tripId);
      const updated = acceptSuggestionOnSet(planSet, suggestionId);
      await this.persistPlanSet(tripId, updated);
      return ok(updated);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  async dismissSuggestion(tripId: string, suggestionId: string): Promise<Result<PlanSet>> {
    try {
      const planSet = await this.requirePlanSet(tripId);
      const updated = dismissSuggestionOnSet(planSet, suggestionId);
      await this.persistPlanSet(tripId, updated);
      return ok(updated);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  async confirmParkingPlace(tripId: string, vehicleId: string, placeId: string): Promise<Result<TripContext>> {
    try {
      const trip = await this.repository().loadTripContext(tripId);
      if (trip === null) {
        throw new AppError('E_INVALID_STATE', '找不到本次行程快照', false);
      }
      const place = await this.requirePlace(placeId);
      // 停放点只接受本次会话已选的 GCJ-02 地点，且必须在该办事点 1 公里内；
      // 不换算、不猜坐标、不扩大半径。
      if (place.coord === null || place.coord.system !== 'GCJ02') {
        throw new AppError('E_DATA_UNAVAILABLE', '停放点必须是本次会话选中的 GCJ-02 地点', false);
      }
      const errand = await this.requirePlace(trip.errand.placeId);
      if (distanceBetweenPlaces(place, errand) > NEAR_D_RADIUS_M) {
        throw new AppError('E_INVALID_STATE', '停放点必须在本次办事点 1 公里内', false);
      }
      if (place.providerRef !== undefined && place.providerRef.provider !== trip.providerId) {
        throw new AppError('E_INVALID_STATE', '停放点必须来自本次会话的供应商或用户本次确认的位置', false);
      }
      const confirmations = trip.parkingConfirmations.slice();
      let replaced = false;
      for (let i = 0; i < confirmations.length; i++) {
        if (confirmations[i].vehicleId === vehicleId) {
          confirmations[i] = { vehicleId: vehicleId, placeId: placeId, confirmedAtSec: nowSec() };
          replaced = true;
        }
      }
      if (!replaced) {
        confirmations.push({ vehicleId: vehicleId, placeId: placeId, confirmedAtSec: nowSec() });
      }
      const updated = this.copyTrip(trip);
      updated.parkingConfirmations = confirmations;
      const places = trip.places === undefined ? [] : trip.places.slice();
      places.push(place);
      updated.places = places;
      await this.repository().saveTripContext(updated);
      return ok(updated);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  private copyTrip(trip: TripContext): TripContext {
    const copy: TripContext = {
      tripId: trip.tripId,
      sessionId: trip.sessionId,
      providerId: trip.providerId,
      origin: trip.origin,
      errand: trip.errand,
      personGoal: trip.personGoal,
      vehicles: trip.vehicles,
      departureTimeSec: trip.departureTimeSec,
      parkingConfirmations: trip.parkingConfirmations,
      places: trip.places,
      knownParkingPlaceIds: trip.knownParkingPlaceIds
    };
    if (trip.primaryVehicleId !== undefined) {
      copy.primaryVehicleId = trip.primaryVehicleId;
    }
    if (trip.returnDepartureTimeSec !== undefined) {
      copy.returnDepartureTimeSec = trip.returnDepartureTimeSec;
    }
    if (trip.eventBuffer !== undefined) {
      copy.eventBuffer = trip.eventBuffer;
    }
    if (trip.places !== undefined) {
      copy.places = trip.places;
    }
    if (trip.knownParkingPlaceIds !== undefined) {
      copy.knownParkingPlaceIds = trip.knownParkingPlaceIds;
    }
    return copy;
  }

  // ---------------- A12 / A13 / A14 / A15 / A16 执行 ----------------

  private buildSteps(actions: Action[]): StepProgress[] {
    const anchors: number[] = [];
    for (let i = 0; i < actions.length; i++) {
      const t = actions[i].type;
      if (t === 'walk' || t === 'transit' || t === 'drive' || t === 'ebike' || t === 'errand') {
        anchors.push(i);
      }
    }
    const steps: StepProgress[] = [];
    for (let k = 0; k < anchors.length; k++) {
      const anchor = anchors[k];
      const fromIndex = k === 0 ? 0 : steps[k - 1].toActionIndex + 1;
      let endIndex = anchor;
      while (endIndex + 1 < actions.length && actions[endIndex + 1].type === 'park') {
        endIndex++;
      }
      const rawType = actions[anchor].type;
      let stepKind: 'walk' | 'transit' | 'drive' | 'ebike' | 'errand' = 'walk';
      if (rawType === 'errand') {
        stepKind = 'errand';
      } else if (rawType === 'walk' || rawType === 'transit' || rawType === 'drive' || rawType === 'ebike') {
        stepKind = rawType;
      }
      const step: StepProgress = {
        stepIndex: k,
        fromActionIndex: fromIndex,
        toActionIndex: endIndex,
        kind: stepKind,
        done: false
      };
      steps.push(step);
    }
    if (steps.length > 0 && actions.length > 0) {
      const last = steps.length - 1;
      steps[last].toActionIndex = actions.length - 1;
    }
    return steps;
  }

  async choosePlan(tripId: string, planId: string): Promise<Result<Progress>> {
    try {
      const trip = await this.repository().loadTripContext(tripId);
      if (trip === null) {
        throw new AppError('E_INVALID_STATE', '找不到本次行程快照', false);
      }
      const planSet = await this.requirePlanSet(tripId);
      let selected: Plan | undefined = undefined;
      let visible = false;
      for (const id of planSet.visiblePlanIds) {
        if (id === planId) {
          visible = true;
        }
      }
      for (const plan of planSet.candidatePlans) {
        if (plan.planId === planId) {
          selected = plan;
        }
      }
      if (selected === undefined || !selected.feasible || !visible) {
        throw new AppError('E_INVALID_STATE', '这条方案当前不可选', false);
      }
      const steps = this.buildSteps(selected.actions);
      if (steps.length === 0) {
        throw new AppError('E_INVALID_STATE', '方案没有可执行步骤', false);
      }
      const vehiclesAt: Record<string, string> = {};
      for (const v of trip.vehicles) {
        vehiclesAt[v.vehicleId] = v.currentPlaceId;
      }
      const timestamp = nowSec();
      const progress: Progress = {
        tripId: tripId,
        planId: planId,
        stepIndex: 0,
        steps: steps,
        personAtPlaceId: trip.origin.placeId,
        vehiclesAt: vehiclesAt,
        state: 'running',
        startedAtSec: timestamp,
        updatedAtSec: timestamp,
        lastEvent: 'started'
      };
      const updatedSet = this.copyPlanSet(planSet);
      updatedSet.selectedPlanId = planId;
      await this.persistPlanSet(tripId, updatedSet);
      await this.repository().saveProgress(progress, timestamp);
      await this.repository().saveActiveTrip(tripId);
      await this.repository().appendEvent({
        tripId: tripId,
        atSec: timestamp,
        kind: 'started',
        stepIndex: 0
      });
      return ok(progress);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  private copyPlanSet(planSet: PlanSet): PlanSet {
    const copy: PlanSet = {
      acquiredAtMs: planSet.acquiredAtMs, expiresAtMs: planSet.expiresAtMs,
      basePlanId: planSet.basePlanId,
      places: planSet.places,
      sessionId: planSet.sessionId,
      providerId: planSet.providerId,
      candidatePlans: planSet.candidatePlans,
      visiblePlanIds: planSet.visiblePlanIds.slice(),
      suggestions: planSet.suggestions,
      inputSignature: planSet.inputSignature,
      truncated: planSet.truncated,
      computedAtSec: planSet.computedAtSec
    };
    if (planSet.estimatePolicyVersion !== undefined) {
      copy.estimatePolicyVersion = planSet.estimatePolicyVersion;
    }
    if (planSet.selectedPlanId !== undefined) {
      copy.selectedPlanId = planSet.selectedPlanId;
    }
    if (planSet.parkingConfirmation !== undefined) {
      copy.parkingConfirmation = planSet.parkingConfirmation;
    }
    return copy;
  }

  async getActiveTrip(): Promise<Result<ActiveTrip | null>> {
    try {
      const active = await this.repository().loadActiveTrip();
      return ok(active);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  private findPlan(plans: PlanSet, planId: string | undefined): Plan {
    if (planId !== undefined) {
      for (const plan of plans.candidatePlans) {
        if (plan.planId === planId) {
          return plan;
        }
      }
    }
    for (const plan of plans.candidatePlans) {
      if (plan.planId === plans.basePlanId) {
        return plan;
      }
    }
    if (plans.candidatePlans.length > 0) {
      return plans.candidatePlans[0];
    }
    throw new AppError('E_INVALID_STATE', '方案集为空', false);
  }

  async completeLeg(tripId: string, stepIndex: number): Promise<Result<Progress>> {
    try {
      const trip = await this.repository().loadTripContext(tripId);
      const planSet = await this.repository().loadPlanSet(tripId);
      const progress = await this.repository().loadProgress(tripId);
      if (trip === null || planSet === null || progress === null) {
        throw new AppError('E_INVALID_STATE', '没有进行中的行程', false);
      }
      if (progress.state !== 'running') {
        throw new AppError('E_INVALID_STATE', '行程已结束，不能再推进', false);
      }
      if (stepIndex !== progress.stepIndex) {
        throw new AppError('E_INVALID_STATE', '只能完成当前步', false);
      }
      if (stepIndex < 0 || stepIndex >= progress.steps.length) {
        throw new AppError('E_INVALID_STATE', '步骤序号越界', false);
      }
      const plan = this.findPlan(planSet, progress.planId);
      const simulation: SimulationResult = simulatePlanActions(trip, plan.actions);
      if (!simulation.feasible || simulation.snapshots.length !== plan.actions.length) {
        throw new AppError('E_INVALID_STATE', '方案位置记录不完整，请重新规划', false);
      }
      const steps = progress.steps.slice();
      const current = steps[stepIndex];
      steps[stepIndex] = {
        stepIndex: current.stepIndex,
        fromActionIndex: current.fromActionIndex,
        toActionIndex: current.toActionIndex,
        kind: current.kind,
        done: true
      };
      let nextIndex = steps.length;
      for (let i = 0; i < steps.length; i++) {
        if (!steps[i].done) {
          nextIndex = i;
          break;
        }
      }
      const snapshotIndex = Math.min(current.toActionIndex, simulation.snapshots.length - 1);
      let personAt = progress.personAtPlaceId;
      let vehiclesAt = progress.vehiclesAt;
      if (snapshotIndex >= 0 && simulation.snapshots.length > 0) {
        const snapshot = simulation.snapshots[snapshotIndex];
        personAt = snapshot.personPlaceId;
        vehiclesAt = snapshot.vehiclesAt;
      }
      const timestamp = nowSec();
      const finished = nextIndex >= steps.length;
      const updated: Progress = {
        tripId: progress.tripId,
        stepIndex: nextIndex,
        steps: steps,
        personAtPlaceId: personAt,
        vehiclesAt: vehiclesAt,
        state: finished ? 'completed' : 'running',
        startedAtSec: progress.startedAtSec,
        updatedAtSec: timestamp,
        lastEvent: 'stepCompleted'
      };
      if (progress.planId !== undefined) {
        updated.planId = progress.planId;
      }
      await this.repository().saveProgress(updated, timestamp);
      await this.repository().appendEvent({
        tripId: tripId,
        atSec: timestamp,
        kind: 'stepCompleted',
        stepIndex: stepIndex
      });
      return ok(updated);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  async abandonTrip(tripId: string, reason?: string): Promise<Result<Progress>> {
    try {
      const progress = await this.repository().loadProgress(tripId);
      if (progress === null) {
        throw new AppError('E_INVALID_STATE', '没有进行中的行程', false);
      }
      if (progress.state !== 'running') {
        throw new AppError('E_INVALID_STATE', '行程已结束', false);
      }
      const timestamp = nowSec();
      const updated: Progress = {
        tripId: progress.tripId,
        stepIndex: progress.stepIndex,
        steps: progress.steps,
        personAtPlaceId: progress.personAtPlaceId,
        vehiclesAt: progress.vehiclesAt,
        state: 'abandoned',
        startedAtSec: progress.startedAtSec,
        updatedAtSec: timestamp,
        lastEvent: 'abandoned'
      };
      if (progress.planId !== undefined) {
        updated.planId = progress.planId;
      }
      await this.repository().saveProgress(updated, timestamp);
      await this.repository().appendEvent({
        tripId: tripId,
        atSec: timestamp,
        kind: 'abandoned',
        stepIndex: progress.stepIndex
      });
      void reason;
      return ok(updated);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  async openNavigation(tripId: string, stepIndex: number,
    stillVisible: () => boolean = (): boolean => true): Promise<Result<NavigationHandoff>> {
    try {
      const check = this.mapRequestGuard(() => inForeground() && stillVisible());
      const trip = await this.repository().loadTripContext(tripId);
      check();
      const planSet = await this.repository().loadPlanSet(tripId);
      check();
      const progress = await this.repository().loadProgress(tripId);
      check();
      if (trip === null || planSet === null || progress === null) {
        throw new AppError('E_INVALID_STATE', '没有进行中的行程', false);
      }
      if (progress.state !== 'running') {
        throw new AppError('E_INVALID_STATE', '行程已结束', false);
      }
      if (stepIndex !== progress.stepIndex || stepIndex >= progress.steps.length) {
        throw new AppError('E_INVALID_STATE', '只能打开当前步', false);
      }
      const step = progress.steps[stepIndex];
      if (step.kind === 'errand') {
        throw new AppError('E_INVALID_STATE', '办事步没有外部地图，请用「已办完」确认', false);
      }
      await requireOnline();
      check();
      const plan = this.findPlan(planSet, progress.planId);
      const timestamp = nowSec();
      const marked: Progress = {
        tripId: progress.tripId,
        stepIndex: progress.stepIndex,
        steps: progress.steps,
        personAtPlaceId: progress.personAtPlaceId,
        vehiclesAt: progress.vehiclesAt,
        state: progress.state,
        startedAtSec: progress.startedAtSec,
        updatedAtSec: timestamp,
        lastEvent: 'stepOpened'
      };
      if (progress.planId !== undefined) {
        marked.planId = progress.planId;
      }
      await this.repository().saveProgress(marked, timestamp);
      check();
      await this.repository().appendEvent({
        tripId: tripId,
        atSec: timestamp,
        kind: 'stepOpened',
        stepIndex: stepIndex
      });
      check();
      const current = await this.repository().loadProgress(tripId);
      const checkHandoff = (): void => {
        check();
        if (!current || current.state !== 'running' || current.stepIndex !== stepIndex ||
          current.planId !== progress.planId || !deadline(planSet, Date.now())) throw new Error(EXPIRED);
      };
      checkHandoff();
      const handoff = await ExternalNavigation.handoff(this.context(), trip, plan, step, checkHandoff);
      return ok(handoff);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }

  /** 行程结束后清掉当前行程指针，不改车辆档案。 */
  async clearActiveTrip(): Promise<Result<boolean>> {
    try {
      await this.repository().clearActiveTrip();
      return ok(true);
    } catch (error) {
      return fail(asAppError(error as Error));
    }
  }
}

export let tripService: TripService = new TripService();

export function resetTripService(): void {
  tripService.retire();
  tripService = new TripService();
}
