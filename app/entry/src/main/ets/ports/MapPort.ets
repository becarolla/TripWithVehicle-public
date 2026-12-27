/**
 * 地图端口（本应用接口）。
 *
 * 按 API-SPEC §4 保持签名不变。候选发现固定以 radiusM=1000、keyword='停车场'
 * 调用 nearby；实现该端口的 Adapter 必须为这类周边请求显式发送 auto_extend=0
 * （腾讯）或该供应商等价的不扩展参数，不得自行扩到 2 公里/5 公里/全市。
 *
 * 本文件只声明能力，不提供假联网实现、默认返回值或模拟路线。真实实现由
 * HuaweiMapKitAdapter / TencentLbsAdapter 在 ports 目录之外完成。
 */

import {
  Coord,
  CoordConversion,
  CoordSystem,
  Place,
  PlaceSearchResult,
  PlaceSuggestion,
  ProviderCapabilities,
  RouteLeg
} from '../domain/Models';

export interface RouteLegRequest {
  fromPlaceId: string;
  toPlaceId: string;
  from: Coord;
  to: Coord;
  mode: 'walk' | 'transit' | 'drive' | 'ebike';
  vehicleId?: string;
  departAtSec?: number;
}

export interface MapPort {
  getCapabilities(): Promise<ProviderCapabilities>;

  searchPlaces(query: string, near?: Coord, limit?: number): Promise<PlaceSearchResult>;

  suggestPlaces(
    query: string,
    near?: Coord,
    limit?: number,
    region?: string,
    regionFix?: 0 | 1
  ): Promise<PlaceSuggestion[]>;

  /**
   * 周边停车设施召回。领域层固定传 radiusM=1000、keyword='停车场'、limit=5；
   * 实现必须发送 auto_extend=0，且不得把返回的汽车停车设施推断为电瓶车可停。
   */
  nearby(center: Coord, radiusM: number, keyword: string, limit?: number): Promise<Place[]>;

  /** 系统定位，WGS-84；由应用在需要时主动调用。 */
  getLocation(): Promise<Coord>;

  /**
   * 批量算路。返回顺序与请求顺序一致；同一次规划会话内由领域层按有向请求
   * 去重，Adapter 不应跨供应商补段。
   */
  routeLegs(reqs: RouteLegRequest[]): Promise<RouteLeg[]>;
}

export interface CoordinatePort {
  normalize(c: Coord, target: CoordSystem): Promise<CoordConversion>;
}

export interface TencentKeySource {
  getKey(): string;
}
