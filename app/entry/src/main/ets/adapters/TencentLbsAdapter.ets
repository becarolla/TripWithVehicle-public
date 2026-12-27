/**
 * 腾讯位置服务 WebService Adapter（B/C 会话）。
 *
 * 只做真实的 HTTPS 调用与字段映射，不含任何模拟地点、模拟时间或默认返回值。
 * Key 来自构建配置（config/BuildConfig.ets），不在源码、日志或界面中输出。
 * 单位约定：腾讯算路 duration 为分钟，映射到本应用时乘 60 转秒；距离为米。
 */

import { common } from '@kit.AbilityKit';
import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import {
  AppError,
  Capability,
  CapabilityKey,
  Coord,
  CoordConversion,
  CoordSystem,
  Place,
  PlaceSearchResult,
  PlaceSuggestion,
  ProviderCapabilities,
  QuotaService,
  QuotaSnapshot,
  RouteLeg,
  TravelMode,
  knownNumber,
  unknownNumber
} from '../domain/Models';
import { CoordinatePort, MapPort, RouteLegRequest } from '../ports/MapPort';
import { TENCENT_MAP_KEY } from '../config/BuildConfig';
import { AppConfig } from '../config/AppConfig';
import { SystemLocation } from './SystemLocation';

const HOST: string = 'https://apis.map.qq.com';
const PROVIDER: string = 'tencent';
const REQUEST_TIMEOUT_MS: number = 9000;

interface TencentLatLng {
  lat: number;
  lng: number;
}

interface TencentPoi {
  id?: string;
  title?: string;
  address?: string;
  category?: string;
  type?: number;
  location?: TencentLatLng;
  adcode?: string;
  _distance?: number;
}

interface TencentPlaceEnvelope {
  status: number;
  message?: string;
  count?: number;
  data?: TencentPoi[];
}

interface TencentRoute {
  distance?: number;
  duration?: number;
  polyline?: number[];
  steps?: TencentRouteStep[];
}

interface TencentRouteStep {
  mode?: string;
  distance?: number;
  duration?: number;
  polyline?: number[];
  lines?: TencentRouteLine[];
}

interface TencentRouteLine {
  distance?: number;
}

interface TencentDirectionResult {
  routes?: TencentRoute[];
}

interface TencentDirectionEnvelope {
  status: number;
  message?: string;
  result?: TencentDirectionResult;
}

interface TencentTranslateEnvelope {
  status: number;
  message?: string;
  locations?: TencentTranslateResult[];
}

interface TencentTranslateResult {
  lat: number;
  lng: number;
}


interface CapabilityTable {
  placeSearch: Capability;
  nearby: Capability;
  suggestion: Capability;
  geocode: Capability;
  coord: Capability;
  drive: Capability;
  walk: Capability;
  transit: Capability;
  ebike: Capability;
  parkingPoi: Capability;
}
export class TencentLbsAdapter implements MapPort, CoordinatePort {
  private static nextRequestAtMs: number = 0;
  private context: common.UIAbilityContext;
  private lastQuotaSnapshot: QuotaSnapshot | undefined = undefined;
  private lastCallOk: boolean = false;
  private lastCallNote: string = '尚未调用腾讯接口';

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  private hasKey(): boolean {
    return TENCENT_MAP_KEY.trim().length > 0;
  }

  private requireKey(): void {
    if (!this.hasKey()) {
      throw new AppError(
        'E_CAPABILITY_UNAVAILABLE',
        '腾讯位置服务 Key 未注入：B/C 会话需要开发者在构建时配置 Key，普通用户不填写',
        false
      );
    }
  }

  private nowSec(): number {
    return Math.floor(Date.now() / 1000);
  }

  /** 组装 URL；key 只出现在请求里，不写日志。 */
  private buildUrl(path: string, params: string[]): string {
    const parts: string[] = [];
    parts.push('key=' + encodeURIComponent(TENCENT_MAP_KEY));
    for (const p of params) {
      parts.push(p);
    }
    return HOST + path + '?' + parts.join('&');
  }

  private async requestText(url: string, service: QuotaService): Promise<string> {
    // 搜索、转换和算路共用构建期 Key，串开请求起始时间以遵守个人档 QPS。
    const startAt = Math.max(Date.now(), TencentLbsAdapter.nextRequestAtMs);
    TencentLbsAdapter.nextRequestAtMs = startAt + 250;
    const delayMs = startAt - Date.now();
    if (delayMs > 0) {
      await new Promise<void>((resolve) => { setTimeout(resolve, delayMs); });
    }
    const client = http.createHttp();
    try {
      const response = await client.request(url, {
        method: http.RequestMethod.GET,
        connectTimeout: REQUEST_TIMEOUT_MS,
        readTimeout: REQUEST_TIMEOUT_MS,
        expectDataType: http.HttpDataType.STRING,
        header: { 'Accept': 'application/json' }
      });
      if (response.responseCode !== 200) {
        this.lastCallOk = false;
        this.lastCallNote = '腾讯接口 HTTP ' + response.responseCode.toString();
        throw new AppError(
          'E_PROVIDER_UNAVAILABLE',
          '腾讯接口返回 HTTP ' + response.responseCode.toString(),
          true
        );
      }
      this.captureQuotaHeader(response.header, service);
      if (typeof response.result !== 'string') {
        throw new AppError('E_DATA_UNAVAILABLE', '腾讯接口返回了非文本内容', false);
      }
      return response.result as string;
    } catch (error) {
      if (error instanceof AppError) {
        throw error;
      }
      const err = error as BusinessError;
      this.lastCallOk = false;
      this.lastCallNote = '腾讯接口请求失败：' + err.message;
      throw new AppError('E_PROVIDER_UNAVAILABLE', '腾讯接口请求失败：' + err.message, true);
    } finally {
      client.destroy();
    }
  }

  /** 读取 X-LIMIT 响应头，形成带观察时刻的配额快照；无该头时保持未知。 */
  private captureQuotaHeader(header: Object, service: QuotaService): void {
    const record = header as Record<string, string>;
    const raw = record['x-limit'];
    if (raw === undefined || raw.length === 0) {
      return;
    }
    const snapshot: QuotaSnapshot = {
      service: service,
      source: 'x-limit-header',
      observedAtSec: this.nowSec()
    };
    const pairs = raw.split(';');
    for (const pair of pairs) {
      const kv = pair.split('=');
      if (kv.length !== 2) {
        continue;
      }
      const name = kv[0].trim().toLowerCase();
      const value = Number.parseInt(kv[1].trim());
      if (Number.isNaN(value)) {
        continue;
      }
      if (name === 'current_qps') {
        snapshot.currentQps = value;
      } else if (name === 'limit_qps') {
        snapshot.limitQps = value;
      } else if (name === 'current_pv') {
        snapshot.currentPv = value;
      } else if (name === 'limit_pv') {
        snapshot.limitPv = value;
      }
    }
    this.lastQuotaSnapshot = snapshot;
    this.lastCallOk = true;
    this.lastCallNote = '最近一次调用返回 X-LIMIT 配额快照';
  }

  /** 腾讯业务状态码转应用错误码；199 为 Key 未启用 WebService。 */
  private statusError(status: number, message: string | undefined, what: string): AppError {
    const text = message === undefined ? '' : message;
    if (status === 199) {
      return new AppError(
        'E_CAPABILITY_UNAVAILABLE',
        what + '：Key 未启用 WebService 或未分配额度（腾讯状态 199）',
        false
      );
    }
    if (status === 120 || status === 121 || status === 122 || status === 123 || status === 124) {
      return new AppError('E_QUOTA_UNAVAILABLE', what + '：调用额度或并发受限（状态 ' + status.toString() + '）', true);
    }
    if (status === 110 || status === 111 || status === 112 || status === 113) {
      return new AppError('E_CAPABILITY_UNAVAILABLE', what + '：Key 或签名不可用（状态 ' + status.toString() + '）', false);
    }
    if (status === 300 || status === 301 || status === 302 || status === 303) {
      return new AppError('E_DATA_UNAVAILABLE', what + '：请求参数或结果异常（状态 ' + status.toString() + '）', false);
    }
    return new AppError('E_PROVIDER_UNAVAILABLE', what + '：腾讯状态 ' + status.toString() + ' ' + text, true);
  }

  private toCoord(location: TencentLatLng): Coord {
    return { lat: location.lat, lng: location.lng, system: 'GCJ02' };
  }

  private toPlace(poi: TencentPoi): Place | undefined {
    if (poi.id === undefined || poi.location === undefined) {
      return undefined;
    }
    const place: Place = {
      placeId: 'p-tx-' + poi.id,
      label: poi.title === undefined ? poi.address === undefined ? '未命名地点' : poi.address : poi.title,
      coord: this.toCoord(poi.location),
      roles: [],
      origin: 'provider',
      providerRef: {
        provider: PROVIDER,
        providerId: poi.id,
        queriedAtSec: this.nowSec()
      }
    };
    if (poi.address !== undefined) {
      place.address = poi.address;
    }
    return place;
  }

  async getCapabilities(): Promise<ProviderCapabilities> {
    const keyed = this.hasKey();
    const availability: 'available' | 'notActivated' | 'unknown' = keyed ? 'available' : 'notActivated';
    const supported = (key: CapabilityKey): Capability => {
      return {
        support: 'supported',
        availability: availability,
        source: 'appConfig',
        providerId: PROVIDER
      };
    };
    const geocodeCap: Capability = {
      support: 'unsupported',
      availability: 'unknown',
      source: 'appConfig',
      providerId: PROVIDER
    };
    const table: CapabilityTable = {
      placeSearch: supported('placeSearch'),
      nearby: supported('nearby'),
      suggestion: supported('suggestion'),
      geocode: geocodeCap,
      coord: supported('coord'),
      drive: supported('drive'),
      walk: supported('walk'),
      transit: supported('transit'),
      ebike: supported('ebike'),
      parkingPoi: supported('parkingPoi')
    };
    const byCapability: Record<CapabilityKey, Capability> = table;
    const capabilities: ProviderCapabilities = {
      providerId: PROVIDER,
      byCapability: byCapability,
      limits: {
        nearbyRadiusMinM: 10,
        nearbyRadiusMaxM: 1000,
        pageSizeMax: 20,
        countMax: 200,
        qps: 5
      },
      publicDailyQuota: {
        placeSearch: 200,
        placeDetail: 200,
        suggestion: 6000,
        geocode: 6000,
        route: 6000,
        coord: 6000
      },
      quota: {
        state: 'unknown',
        source: this.lastCallOk ? 'callResult' : 'none',
        note: this.lastCallNote
      },
      transitHandoff: 'uri',
      ebikeHandoff: 'manualText',
      keyInjected: keyed,
      checkedAtSec: this.nowSec()
    };
    if (this.lastQuotaSnapshot !== undefined) {
      capabilities.quotaSnapshot = this.lastQuotaSnapshot;
    }
    return capabilities;
  }

  async searchPlaces(query: string, near?: Coord, limit?: number): Promise<PlaceSearchResult> {
    this.requireKey();
    const trimmed = query.trim();
    if (trimmed.length === 0) {
      throw new AppError('E_DATA_UNAVAILABLE', '搜索词为空', false);
    }
    const size = Math.min(limit === undefined ? AppConfig.SEARCH_LIMIT : limit, 20);
    const params: string[] = [];
    params.push('keyword=' + encodeURIComponent(trimmed));
    if (near !== undefined) {
      if (near.system !== 'GCJ02') {
        throw new AppError('E_DATA_UNAVAILABLE', '腾讯查询只接受 GCJ-02 坐标', false);
      }
      params.push('boundary=nearby(' + near.lat.toString() + ',' + near.lng.toString() + ',1000)');
    } else {
      params.push('boundary=region(全国,0)');
    }
    params.push('page_size=' + size.toString());
    params.push('page_index=1');
    const url = this.buildUrl('/ws/place/v1/search', params);
    const text = await this.requestText(url, 'placeSearch');
    const envelope = JSON.parse(text) as TencentPlaceEnvelope;
    if (envelope.status !== 0) {
      throw this.statusError(envelope.status, envelope.message, '地点搜索');
    }
    const places: Place[] = [];
    const data = envelope.data === undefined ? [] : envelope.data;
    for (const poi of data) {
      const place = this.toPlace(poi);
      if (place !== undefined) {
        places.push(place);
      }
    }
    return {
      query: trimmed,
      totalCount: envelope.count === undefined ? places.length : envelope.count,
      places: places
    };
  }

  async suggestPlaces(
    query: string,
    near?: Coord,
    limit?: number,
    region?: string,
    regionFix?: 0 | 1
  ): Promise<PlaceSuggestion[]> {
    this.requireKey();
    const trimmed = query.trim();
    if (trimmed.length === 0) {
      return [];
    }
    const size = Math.min(limit === undefined ? AppConfig.SUGGEST_LIMIT : limit, 20);
    const params: string[] = [];
    params.push('keyword=' + encodeURIComponent(trimmed));
    if (region !== undefined && region.length > 0) {
      params.push('region=' + encodeURIComponent(region));
      params.push('region_fix=' + (regionFix === undefined ? '0' : (regionFix === 1 ? '1' : '0')));
    }
    if (near !== undefined) {
      params.push('location=' + near.lat.toString() + ',' + near.lng.toString());
    }
    params.push('page_size=' + size.toString());
    params.push('page_index=1');
    params.push('policy=0');
    const url = this.buildUrl('/ws/place/v1/suggestion', params);
    const text = await this.requestText(url, 'suggestion');
    const envelope = JSON.parse(text) as TencentPlaceEnvelope;
    if (envelope.status !== 0) {
      throw this.statusError(envelope.status, envelope.message, '输入提示');
    }
    const out: PlaceSuggestion[] = [];
    const data = envelope.data === undefined ? [] : envelope.data;
    for (const poi of data) {
      const isDistrict = poi.type === 4 || poi.id === undefined || poi.id.length === 0;
      const suggestion: PlaceSuggestion = {
        suggestionKey: poi.id === undefined ? '' : poi.id,
        title: poi.title === undefined ? '' : poi.title,
        kind: isDistrict ? 'district' : 'poi',
        selectable: !isDistrict && poi.location !== undefined
      };
      if (poi.address !== undefined) {
        suggestion.address = poi.address;
      }
      if (poi.location !== undefined) {
        suggestion.coord = this.toCoord(poi.location);
      }
      if (poi.adcode !== undefined) {
        suggestion.adcode = poi.adcode;
      }
      out.push(suggestion);
    }
    return out;
  }

  async nearby(center: Coord, radiusM: number, keyword: string, limit?: number): Promise<Place[]> {
    this.requireKey();
    if (center.system !== 'GCJ02') {
      throw new AppError('E_DATA_UNAVAILABLE', '腾讯周边搜索只接受 GCJ-02 坐标', false);
    }
    if (radiusM < 10 || radiusM > 1000) {
      throw new AppError('E_INVALID_STATE', '周边半径必须在 10–1000 米之间', false);
    }
    const size = Math.min(limit === undefined ? 20 : limit, 20);
    const params: string[] = [];
    params.push('keyword=' + encodeURIComponent(keyword));
    params.push('boundary=nearby(' + center.lat.toString() + ',' + center.lng.toString() +
      ',' + Math.round(radiusM).toString() + ')');
    params.push('auto_extend=0');
    params.push('page_size=' + size.toString());
    params.push('page_index=1');
    const url = this.buildUrl('/ws/place/v1/search', params);
    const text = await this.requestText(url, 'placeSearch');
    const envelope = JSON.parse(text) as TencentPlaceEnvelope;
    if (envelope.status !== 0) {
      throw this.statusError(envelope.status, envelope.message, '周边搜索');
    }
    const places: Place[] = [];
    const data = envelope.data === undefined ? [] : envelope.data;
    for (const poi of data) {
      const place = this.toPlace(poi);
      if (place !== undefined && place.coord !== null) {
        places.push(place);
      }
    }
    return places;
  }

  async getLocation(): Promise<Coord> {
    return SystemLocation.getCurrentLocation(this.context);
  }

  /** 腾讯折线：前两个值为绝对经纬度，其后按官方前向差分解码（复制数组，不改原响应）。 */
  private decodePolyline(values: number[]): Coord[] {
    const out: Coord[] = [];
    if (values.length < 2) {
      return out;
    }
    const decoded: number[] = [];
    for (let i = 0; i < values.length; i++) {
      decoded.push(values[i]);
    }
    for (let i = 2; i < decoded.length; i++) {
      decoded[i] = decoded[i - 2] + decoded[i] / 1000000;
    }
    for (let i = 0; i + 1 < decoded.length; i += 2) {
      out.push({ lat: decoded[i], lng: decoded[i + 1], system: 'GCJ02' });
    }
    return out;
  }

  private modePath(mode: TravelMode): string {
    if (mode === 'drive') {
      return '/ws/direction/v1/driving';
    }
    if (mode === 'walk') {
      return '/ws/direction/v1/walking';
    }
    if (mode === 'transit') {
      return '/ws/direction/v1/transit';
    }
    return '/ws/direction/v1/ebicycling';
  }

  private routeService(mode: TravelMode): QuotaService {
    return 'route';
  }

  private async requestLeg(req: RouteLegRequest): Promise<RouteLeg> {
    if (req.mode === 'ebike' && req.vehicleId === undefined) {
      throw new AppError('E_INVALID_STATE', '电瓶车算路必须带 vehicleId', false);
    }
    const params: string[] = [];
    params.push('from=' + req.from.lat.toString() + ',' + req.from.lng.toString());
    params.push('to=' + req.to.lat.toString() + ',' + req.to.lng.toString());
    if (req.mode === 'transit') {
      const depart = req.departAtSec === undefined ? this.nowSec() : req.departAtSec;
      params.push('departure_time=' + depart.toString());
    }
    const url = this.buildUrl(this.modePath(req.mode), params);
    const text = await this.requestText(url, this.routeService(req.mode));
    const envelope = JSON.parse(text) as TencentDirectionEnvelope;
    if (envelope.status !== 0) {
      throw this.statusError(envelope.status, envelope.message, '算路');
    }
    const routes = envelope.result === undefined || envelope.result.routes === undefined
      ? [] : envelope.result.routes;
    if (routes.length === 0) {
      throw new AppError('E_DATA_UNAVAILABLE', '供应商没有返回可用路线', false);
    }
    return this.toRouteLeg(req, routes[0]);
  }

  private toRouteLeg(req: RouteLegRequest, route: TencentRoute): RouteLeg {
    const leg: RouteLeg = {
      legId: 'leg-' + req.mode + '-' + req.fromPlaceId + '-' + req.toPlaceId,
      fromPlaceId: req.fromPlaceId,
      toPlaceId: req.toPlaceId,
      mode: req.mode,
      includedInParent: false,
      waitIncluded: req.mode === 'transit' ? 'unknown' : false,
      provenance: {
        provider: PROVIDER,
        sessionId: '',
        source: this.modePath(req.mode),
        queriedAtSec: this.nowSec(),
        retention: 'session'
      }
    };
    if (req.vehicleId !== undefined) {
      leg.vehicleId = req.vehicleId;
    }
    if (req.departAtSec !== undefined) {
      leg.departureTimeSec = req.departAtSec;
    }
    if (route.distance !== undefined) {
      leg.distanceM = knownNumber(route.distance);
    } else {
      leg.distanceM = unknownNumber('供应商未返回距离');
    }
    if (route.duration !== undefined) {
      // 腾讯算路时长单位为分钟，内部统一转秒。
      leg.durationSec = knownNumber(route.duration * 60);
    } else {
      leg.durationSec = unknownNumber('供应商未返回时长');
    }
    if (req.mode === 'transit') {
      const steps = route.steps === undefined ? [] : route.steps;
      let walkingM = 0;
      let walkingKnown = steps.length > 0;
      let transitSections = 0;
      for (const step of steps) {
        if (step.mode === 'WALKING') {
          if (step.distance === undefined) {
            walkingKnown = false;
          } else {
            walkingM += step.distance;
          }
        } else if (step.mode === 'TRANSIT') {
          transitSections++;
        }
      }
      leg.walkingM = walkingKnown ? knownNumber(walkingM) : unknownNumber('公交方案缺少步行段距离');
      leg.transfers = transitSections > 0
        ? knownNumber(transitSections - 1)
        : knownNumber(0);
    }
    if (route.polyline !== undefined) {
      leg.geometry = this.decodePolyline(route.polyline);
    }
    return leg;
  }

  async routeLegs(reqs: RouteLegRequest[]): Promise<RouteLeg[]> {
    this.requireKey();
    const out: RouteLeg[] = [];
    for (const req of reqs) {
      out.push(await this.requestLeg(req));
    }
    return out;
  }

  async normalize(c: Coord, target: CoordSystem): Promise<CoordConversion> {
    if (c.system === target) {
      return { input: c, output: c, method: 'native' };
    }
    this.requireKey();
    if (c.system !== 'WGS84' || target !== 'GCJ02') {
      throw new AppError('E_CAPABILITY_UNAVAILABLE', '腾讯坐标转换只支持 WGS-84 转 GCJ-02', false);
    }
    const locations = c.lat.toString() + ',' + c.lng.toString();
    const url = this.buildUrl('/ws/coord/v1/translate', [
      'locations=' + encodeURIComponent(locations),
      'type=1'
    ]);
    const text = await this.requestText(url, 'coord');
    const envelope = JSON.parse(text) as TencentTranslateEnvelope;
    if (envelope.status !== 0) {
      throw this.statusError(envelope.status, envelope.message, '坐标转换');
    }
    const results = envelope.locations === undefined ? [] : envelope.locations;
    if (results.length === 0) {
      throw new AppError('E_DATA_UNAVAILABLE', '坐标转换没有返回结果', false);
    }
    return {
      input: c,
      output: { lat: results[0].lat, lng: results[0].lng, system: 'GCJ02' },
      method: 'provider'
    };
  }
}
