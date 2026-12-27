/**
 * 华为 MapKit Adapter（A 会话：普通汽车 / 步行 / 公交）。
 *
 * 只调用本机 SDK 声明的真实方法：site.searchByText / site.queryAutoComplete /
 * site.nearbySearch / navi.getDrivingRoutes / navi.getWalkingRoutes /
 * navi.getTransitRoutes / map.convertCoordinate / 系统定位。
 * 电瓶车走应用估算：官方自行车路线 + 单段时长×0.6（用户已批准），不声称官方
 * 电动车型或电动车路权，也不按速度/总时长做二次换算。
 *
 * 坐标归一化（WGS-84 → GCJ-02）由本适配器提供，TripService 固定用它处理系统定位，
 * 与会话供应商无关；只承诺正向转换，反向无华为官方支持。
 *
 * 未开通 MapKit 服务或设备不支持时，把 SDK 的真实错误码与信息抛出，
 * 由界面显示能力不可用，不使用模拟地点或模拟时长。
 */

import { common } from '@kit.AbilityKit';
import { site, navi, mapCommon, map as hwMap } from '@kit.MapKit';
import { BusinessError } from '@kit.BasicServicesKit';
import {
  AppError,
  Capability,
  CapabilityKey,
  Coord,
  CoordConversion,
  CoordSystem,
  EBIKE_ESTIMATE_FACTOR,
  EBIKE_ESTIMATE_POLICY,
  Place,
  PlaceSearchResult,
  PlaceSuggestion,
  ProviderCapabilities,
  RouteLeg,
  knownNumber,
  unknownNumber
} from '../domain/Models';
import { CoordinatePort, MapPort, RouteLegRequest } from '../ports/MapPort';
import { AppConfig } from '../config/AppConfig';
import { withOnlineAccess } from '../application/PrivacyGate';
import { SystemLocation } from './SystemLocation';

const PROVIDER: string = 'huaweimapkit';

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
interface StepSums {
  distance?: number;
  duration?: number;
  traffic?: number;
  complete: boolean;
}

export class HuaweiMapKitAdapter implements MapPort, CoordinatePort {
  private context: common.UIAbilityContext;
  private lastCallNote: string = '尚未调用华为 MapKit';

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  private nowSec(): number {
    return Math.floor(Date.now() / 1000);
  }

  private toLatLng(coord: Coord): mapCommon.LatLng {
    return { latitude: coord.lat, longitude: coord.lng };
  }

  private requireGcj02(coord: Coord): void {
    if (coord.system !== 'GCJ02') {
      throw new AppError('E_DATA_UNAVAILABLE', '华为 MapKit 查询需要 GCJ-02 坐标', false);
    }
  }

  private mapError(error: Object, what: string): AppError {
    if (error instanceof AppError) return error;
    const err = error as BusinessError;
    const code = err.code === undefined ? 0 : err.code;
    const message = err.message === undefined ? '' : err.message;
    if (code === 801) {
      return new AppError(
        'E_CAPABILITY_UNAVAILABLE',
        what + '：当前设备不支持该能力（801）',
        false
      );
    }
    if (code === 201) {
      return new AppError('E_PERMISSION_DENIED', what + '：缺少所需权限', false);
    }
    if (code === 401) {
      return new AppError('E_DATA_UNAVAILABLE', what + '：参数不合法（401）', false);
    }
    if (code === 1002602006) {
      return new AppError('E_DATA_UNAVAILABLE',
        '这一段的起终点被地图匹配到同一个道路点，请选择更准确的出入口后重试', false);
    }
    if (code >= 1002600000 && code < 1002601000) {
      return new AppError(
        'E_CAPABILITY_UNAVAILABLE',
        what + '：MapKit 服务不可用（' + code.toString() + ' ' + message + '）',
        false
      );
    }
    return new AppError(
      'E_PROVIDER_UNAVAILABLE',
      what + '：华为接口失败（' + code.toString() + ' ' + message + '）',
      true
    );
  }

  private toPlace(s: site.Site): Place | undefined {
    if (s.location === undefined) {
      return undefined;
    }
    let label = '未命名地点';
    if (s.name !== undefined && s.name.length > 0) {
      label = s.name;
    } else if (s.formatAddress !== undefined && s.formatAddress.length > 0) {
      label = s.formatAddress;
    }
    const place: Place = {
      placeId: 'p-hw-' + s.siteId,
      label: label,
      coord: { lat: s.location.latitude, lng: s.location.longitude, system: 'GCJ02' },
      roles: [],
      origin: 'provider',
      providerRef: {
        provider: PROVIDER,
        providerId: s.siteId,
        queriedAtSec: this.nowSec()
      }
    };
    if (s.formatAddress !== undefined) {
      place.address = s.formatAddress;
    }
    return place;
  }

  async getCapabilities(): Promise<ProviderCapabilities> {
    const supported = (key: CapabilityKey): Capability => {
      return {
        support: 'supported',
        availability: 'unknown',
        source: 'officialDoc',
        providerId: PROVIDER
      };
    };
    // 公开能力存在（site.geocode / site.reverseGeocode，4.1.0(11) 起），选点时按需反查附近地名。
    // 具体调用可用性仍取决于设备和服务状态。
    const geocodeCap: Capability = {
      support: 'supported',
      availability: 'unknown',
      source: 'officialDoc',
      providerId: PROVIDER
    };
    const ebikeCap: Capability = {
      support: 'supported',
      availability: 'unknown',
      source: 'appConfig',
      providerId: PROVIDER,
      note: '应用估算支持：官方自行车路线，单段时长×0.6；不是官方电动车路线'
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
      ebike: ebikeCap,

      parkingPoi: supported('parkingPoi')
    };
    const byCapability: Record<CapabilityKey, Capability> = table;
    return {
      providerId: PROVIDER,
      byCapability: byCapability,
      limits: {
        nearbyRadiusMinM: 1,
        nearbyRadiusMaxM: 50000,
        pageSizeMax: 20,
        countMax: 500,
        qps: 0
      },
      publicDailyQuota: {},
      quota: {
        state: 'unknown',
        source: 'none',
        note: '华为 MapKit 无个人免费额度口径，成本按用户假设免费；' + this.lastCallNote
      },
      // 实际交接实现：公交统一用文本交接并打开地图（兼容 API 20 基线），
      // 不走 petalMaps 的 TRANSIT 枚举（6.0.1(21) 起）。
      transitHandoff: 'manualText',
      ebikeHandoff: 'system',
      keyInjected: true,
      checkedAtSec: this.nowSec()
    };
  }

  async searchPlaces(query: string, near?: Coord, limit?: number): Promise<PlaceSearchResult> {
    const trimmed = query.trim();
    if (trimmed.length === 0) {
      throw new AppError('E_DATA_UNAVAILABLE', '搜索词为空', false);
    }
    const params: site.SearchByTextParams = {
      language: 'zh-CN', query: trimmed,
      pageSize: Math.min(limit === undefined ? AppConfig.SEARCH_LIMIT : limit, 20)
    };
    if (near !== undefined) {
      this.requireGcj02(near);
      params.location = this.toLatLng(near);
    }
    try {
      const result = await withOnlineAccess(() => site.searchByText(this.context, params));
      this.lastCallNote = '地点搜索成功';
      const places: Place[] = [];
      const sites = result.sites === undefined ? [] : result.sites;
      for (const s of sites) {
        const place = this.toPlace(s);
        if (place !== undefined) {
          places.push(place);
        }
      }
      return { query: trimmed, totalCount: result.totalCount, places: places };
    } catch (error) {
      this.lastCallNote = '地点搜索失败';
      throw this.mapError(error, '华为地点搜索');
    }
  }

  async suggestPlaces(
    query: string,
    near?: Coord,
    limit?: number,
    region?: string,
    regionFix?: 0 | 1
  ): Promise<PlaceSuggestion[]> {
    const trimmed = query.trim();
    if (trimmed.length === 0) {
      return [];
    }
    const params: site.QueryAutoCompleteParams = { query: trimmed, language: 'zh-CN' };
    if (near !== undefined) {
      this.requireGcj02(near);
      params.location = this.toLatLng(near);
    }
    try {
      const result = await withOnlineAccess(() => site.queryAutoComplete(this.context, params));
      const sites = result.sites === undefined ? [] : result.sites;
      const out: PlaceSuggestion[] = [];
      const size = Math.min(limit === undefined ? AppConfig.SUGGEST_LIMIT : limit, sites.length);
      for (let i = 0; i < size; i++) {
        const s = sites[i];
        const suggestion: PlaceSuggestion = {
          suggestionKey: s.siteId,
          title: s.name === undefined ? (s.formatAddress === undefined ? '' : s.formatAddress) : s.name,
          kind: 'poi',
          selectable: s.siteId.length > 0 && s.location !== undefined
        };
        if (s.formatAddress !== undefined) {
          suggestion.address = s.formatAddress;
        }
        if (s.location !== undefined) {
          suggestion.coord = {
            lat: s.location.latitude,
            lng: s.location.longitude,
            system: 'GCJ02'
          };
        }
        out.push(suggestion);
      }
      return out;
    } catch (error) {
      throw this.mapError(error, '华为输入提示');
    }
  }

  async nearby(center: Coord, radiusM: number, keyword: string, limit?: number): Promise<Place[]> {
    this.requireGcj02(center);
    if (radiusM < 1 || radiusM > 50000) {
      throw new AppError('E_INVALID_STATE', '华为周边半径必须在 1–50000 米之间', false);
    }
    const params: site.NearbySearchParams = {
      language: 'zh-CN', query: keyword,
      location: this.toLatLng(center),
      radius: Math.round(radiusM)
    };
    try {
      const result = await withOnlineAccess(() => site.nearbySearch(this.context, params));
      this.lastCallNote = '周边搜索成功';
      const places: Place[] = [];
      const sites = result.sites === undefined ? [] : result.sites;
      const size = Math.min(limit === undefined ? sites.length : limit, sites.length);
      for (let i = 0; i < size; i++) {
        const place = this.toPlace(sites[i]);
        if (place !== undefined) {
          places.push(place);
        }
      }
      return places;
    } catch (error) {
      this.lastCallNote = '周边搜索失败';
      throw this.mapError(error, '华为周边搜索');
    }
  }

  async getLocation(): Promise<Coord> {
    return SystemLocation.getCurrentLocation(this.context);
  }

  private sumSteps(steps: navi.RouteStep[]): StepSums {
    let distance = 0;
    let duration = 0;
    let traffic = 0;
    let distanceKnown = true;
    let durationKnown = true;
    let trafficKnown = true;
    for (const step of steps) {
      if (step.distance === undefined) {
        distanceKnown = false;
      } else {
        distance += step.distance;
      }
      if (step.duration === undefined) {
        durationKnown = false;
      } else {
        duration += step.duration;
      }
      if (step.durationInTraffic === undefined) {
        trafficKnown = false;
      } else {
        traffic += step.durationInTraffic;
      }
    }
    const result: StepSums = {
      complete: distanceKnown && durationKnown
    };
    if (distanceKnown) {
      result.distance = distance;
    }
    if (durationKnown) {
      result.duration = duration;
    }
    if (trafficKnown) {
      result.traffic = traffic;
    }
    return result;
  }

  private toRouteLeg(req: RouteLegRequest, route: navi.Route): RouteLeg {
    const leg: RouteLeg = {
      legId: 'leg-' + req.mode + '-' + req.fromPlaceId + '-' + req.toPlaceId,
      fromPlaceId: req.fromPlaceId,
      toPlaceId: req.toPlaceId,
      mode: req.mode,
      includedInParent: false,
      waitIncluded: false,
      provenance: {
        provider: PROVIDER,
        sessionId: '',
        source: 'navi.route',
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
    const sum = this.sumSteps(route.steps);
    leg.distanceM = sum.distance === undefined
      ? unknownNumber('华为未返回距离')
      : knownNumber(sum.distance);
    leg.durationSec = sum.duration === undefined
      ? unknownNumber('华为未返回时长')
      : knownNumber(sum.duration);
    if (sum.traffic !== undefined) {
      leg.trafficDurationSec = knownNumber(sum.traffic);
    }
    if (route.overviewPolyline !== undefined) {
      const geometry: Coord[] = [];
      for (const p of route.overviewPolyline) {
        geometry.push({ lat: p.latitude, lng: p.longitude, system: 'GCJ02' });
      }
      leg.geometry = geometry;
    }
    return leg;
  }

  /**
   * 电瓶车估算段：距离与几何原样来自官方自行车路线；单个路段时长 =
   * 官方自行车时长 × 0.6，只在这一段四舍五入一次。原始时长缺失则保持未知。
   * 不声称官方电动车路线或电动车路权。
   */
  private toEbikeLeg(req: RouteLegRequest, route: navi.Route): RouteLeg {
    const leg: RouteLeg = {
      legId: 'leg-ebike-' + req.fromPlaceId + '-' + req.toPlaceId,
      fromPlaceId: req.fromPlaceId,
      toPlaceId: req.toPlaceId,
      mode: 'ebike',
      includedInParent: false,
      waitIncluded: false,
      provenance: {
        provider: PROVIDER,
        sessionId: '',
        source: 'navi.getCyclingRoutes',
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
    const sum = this.sumSteps(route.steps);
    leg.distanceM = sum.distance === undefined
      ? unknownNumber('华为未返回自行车距离')
      : knownNumber(sum.distance);
    if (sum.duration === undefined) {
      leg.durationSec = unknownNumber('华为未返回自行车时长');
      leg.estimate = {
        policyVersion: EBIKE_ESTIMATE_POLICY,
        source: 'navi.getCyclingRoutes',
        factor: EBIKE_ESTIMATE_FACTOR,
        rawDurationSec: unknownNumber('华为未返回自行车时长')
      };
    } else {
      leg.durationSec = knownNumber(Math.round(sum.duration * EBIKE_ESTIMATE_FACTOR));
      leg.estimate = {
        policyVersion: EBIKE_ESTIMATE_POLICY,
        source: 'navi.getCyclingRoutes',
        factor: EBIKE_ESTIMATE_FACTOR,
        rawDurationSec: knownNumber(sum.duration)
      };
    }
    if (route.overviewPolyline !== undefined) {
      const geometry: Coord[] = [];
      for (const p of route.overviewPolyline) {
        geometry.push({ lat: p.latitude, lng: p.longitude, system: 'GCJ02' });
      }
      leg.geometry = geometry;
    }
    return leg;
  }

  private toTransitLeg(req: RouteLegRequest, route: navi.TransitRoute): RouteLeg {    const leg: RouteLeg = {
      legId: 'leg-transit-' + req.fromPlaceId + '-' + req.toPlaceId,
      fromPlaceId: req.fromPlaceId,
      toPlaceId: req.toPlaceId,
      mode: 'transit',
      includedInParent: false,
      waitIncluded: 'unknown',
      provenance: {
        provider: PROVIDER,
        sessionId: '',
        source: 'navi.getTransitRoutes',
        queriedAtSec: this.nowSec(),
        retention: 'session'
      }
    };
    if (req.departAtSec !== undefined) {
      leg.departureTimeSec = req.departAtSec;
    }
    let walkingM = 0;
    let walkingKnown = true;
    let sections = 0;
    for (const section of route.sections) {
      if (section.type === 'pedestrian') {
        if (section.pedestrianSection !== undefined &&
          section.pedestrianSection.travelSummary !== undefined) {
          walkingM += section.pedestrianSection.travelSummary.length;
        } else {
          walkingKnown = false;
        }
      } else if (section.type === 'transit') {
        sections++;
      }
    }
    if (route.busSortInfo !== undefined) {
      const total = route.busSortInfo.totalCost;
      leg.durationSec = total === undefined
        ? unknownNumber('华为未返回公交总时长')
        : knownNumber(total);
      if (!walkingKnown && route.busSortInfo.walkLength !== undefined) {
        walkingM = route.busSortInfo.walkLength;
        walkingKnown = true;
      }
    } else {
      leg.durationSec = unknownNumber('华为未返回公交总时长');
    }
    leg.walkingM = walkingKnown ? knownNumber(walkingM) : unknownNumber('公交方案缺少步行段距离');
    leg.transfers = knownNumber(sections > 0 ? sections - 1 : 0);
    return leg;
  }

  private async requestLeg(req: RouteLegRequest): Promise<RouteLeg> {
    this.requireGcj02(req.from);
    this.requireGcj02(req.to);
    const origin: navi.RouteCoordinate = {
      latitude: req.from.lat,
      longitude: req.from.lng
    };
    const destination: navi.RouteCoordinate = {
      latitude: req.to.lat,
      longitude: req.to.lng
    };
    try {
      if (req.mode === 'ebike') {
        // 应用估算：业务模式仍是 ebike，路网取官方自行车路线（用户已批准的近似）。
        const params: navi.RouteParams = {
          origins: [origin],
          destination: destination
        };
        const result = await withOnlineAccess(() => navi.getCyclingRoutes(this.context, params));
        const cyclingRoute = result.routes.length > 0 ? result.routes[0] : undefined;
        if (cyclingRoute === undefined) {
          throw new AppError('E_DATA_UNAVAILABLE', '华为没有返回可用自行车路线', false);
        }
        this.lastCallNote = '电瓶车按自行车路线估算';
        return this.toEbikeLeg(req, cyclingRoute);
      }
      if (req.mode === 'transit') {
        const params: navi.TransitRouteParams = {
          origin: origin,
          destination: destination
        };
        if (req.departAtSec !== undefined) {
          params.departureTime = req.departAtSec;
        }
        const result = await withOnlineAccess(() => navi.getTransitRoutes(this.context, params));
        const routes = result.routes === undefined ? [] : result.routes;
        if (routes.length === 0) {
          throw new AppError('E_DATA_UNAVAILABLE', '华为没有返回可用公交路线', false);
        }
        return this.toTransitLeg(req, routes[0]);
      }
      let route: navi.Route | undefined = undefined;
      if (req.mode === 'drive') {
        const params: navi.DrivingRouteParams = {
          origins: [origin],
          destination: destination
        };
        if (req.departAtSec !== undefined) {
          // 华为仅接受当前或未来的时间；确认行程后发现停车点会耗时，
          // 即时出发使用官方定义的 0，避免把确认时刻作为过去时间提交。
          params.departAt = req.departAtSec > this.nowSec() ? req.departAtSec : 0;
        }
        const result = await withOnlineAccess(() => navi.getDrivingRoutes(this.context, params));
        route = result.routes.length > 0 ? result.routes[0] : undefined;
      } else {
        const params: navi.RouteParams = {
          origins: [origin],
          destination: destination
        };
        const result = await withOnlineAccess(() => navi.getWalkingRoutes(this.context, params));
        route = result.routes.length > 0 ? result.routes[0] : undefined;
      }
      if (route === undefined) {
        throw new AppError('E_DATA_UNAVAILABLE', '华为没有返回可用路线', false);
      }
      this.lastCallNote = '算路成功';
      return this.toRouteLeg(req, route);
    } catch (error) {
      if (error instanceof AppError) {
        throw error;
      }
      this.lastCallNote = '算路失败';
      throw this.mapError(error, '华为算路');
    }
  }

  async routeLegs(reqs: RouteLegRequest[]): Promise<RouteLeg[]> {
    const out: RouteLeg[] = [];
    for (const req of reqs) {
      out.push(await this.requestLeg(req));
    }
    return out;
  }

  /**
   * 官方文档与 SDK 均只承诺 WGS-84 → GCJ-02；反向（GCJ-02 → WGS-84）没有官方支持，
   * 因此收窄为单向：同坐标系透传，正向调 map.convertCoordinate，其它方向明确不可用。
   * input 原样保留，只给 output 标目标坐标系。
   */
  async normalize(c: Coord, target: CoordSystem): Promise<CoordConversion> {
    if (c.system === target) {
      return { input: c, output: c, method: 'native' };
    }
    if (!(c.system === 'WGS84' && target === 'GCJ02')) {
      throw new AppError(
        'E_CAPABILITY_UNAVAILABLE',
        '华为坐标转换只承诺 WGS-84 → GCJ-02（反向无官方支持）',
        false
      );
    }
    try {
      const converted = await withOnlineAccess(() => hwMap.convertCoordinate(
        mapCommon.CoordinateType.WGS84,
        mapCommon.CoordinateType.GCJ02,
        {
          latitude: c.lat,
          longitude: c.lng
        }
      ));
      return {
        input: c,
        output: { lat: converted.latitude, lng: converted.longitude, system: 'GCJ02' },
        method: 'provider'
      };
    } catch (error) {
      throw this.mapError(error, '华为坐标转换');
    }
  }
}
