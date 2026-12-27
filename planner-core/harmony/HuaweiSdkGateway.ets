/** Native binding only; algorithm and normalization remain in the shared TypeScript core.
 * Not yet wired to the installed application's pages. Requires native build/device gate.
 */
import { common } from '@kit.AbilityKit';
import { navi, site } from '@kit.MapKit';
import {
  HuaweiSdkGateway, HuaweiRoadParams, HuaweiTransitParams, HuaweiNearbyParams,
  HuaweiSite, HuaweiRoadRoute, HuaweiTransitRoute, HuaweiJourneyDataPort
} from '../src/index';

interface RoadResponse { routes: HuaweiRoadRoute[] }
interface TransitResponse { routes?: HuaweiTransitRoute[] }
interface NearbyResponse { sites?: HuaweiSite[] }

export class NativeHuaweiGateway implements HuaweiSdkGateway {
  private context: common.UIAbilityContext;
  constructor(context: common.UIAbilityContext) { this.context = context; }
  async getWalkingRoutes(params: HuaweiRoadParams): Promise<RoadResponse> {
    const request: navi.RouteParams = { origins: params.origins, destination: params.destination };
    return navi.getWalkingRoutes(this.context, request);
  }
  async getCyclingRoutes(params: HuaweiRoadParams): Promise<RoadResponse> {
    const request: navi.RouteParams = { origins: params.origins, destination: params.destination };
    return navi.getCyclingRoutes(this.context, request);
  }
  async getDrivingRoutes(params: HuaweiRoadParams): Promise<RoadResponse> {
    const request: navi.DrivingRouteParams = { origins: params.origins, destination: params.destination };
    if (params.departAt !== undefined) request.departAt = params.departAt;
    return navi.getDrivingRoutes(this.context, request);
  }
  async getTransitRoutes(params: HuaweiTransitParams): Promise<TransitResponse> {
    const request: navi.TransitRouteParams = { origin: params.origin, destination: params.destination,
      preference: params.preference };
    if (params.departureTime !== undefined) request.departureTime = params.departureTime;
    return navi.getTransitRoutes(this.context, request);
  }
  async nearbySearch(params: HuaweiNearbyParams): Promise<NearbyResponse> {
    const request: site.NearbySearchParams = { language: 'zh-CN', query: params.query, location: params.location,
      radius: params.radius, pageSize: params.pageSize, pageIndex: params.pageIndex };
    return site.nearbySearch(this.context, request);
  }
}

export function createHuaweiJourneyPort(context: common.UIAbilityContext, isCancelled?: () => boolean): HuaweiJourneyDataPort {
  return new HuaweiJourneyDataPort(new NativeHuaweiGateway(context), undefined, isCancelled);
}
