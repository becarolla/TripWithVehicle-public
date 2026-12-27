import { common } from '@kit.AbilityKit';
import { mapCommon, site } from '@kit.MapKit';
import { withOnlineAccess } from '../application/PrivacyGate';
import { straightLineMeters } from '../domain/Candidates';
import { Coord } from '../domain/Models';
import { chineseAddress, chineseName } from '../components/PlaceNames';

// The name is a hint only. Do not return a provider coordinate, a POI identity,
// raw address, parking eligibility or a list of alternatives to the caller.
const RADIUS_M = 150;

function readable(value?: string): string {
  const s = chineseName(value);
  if (!s || s.length > 48 || /[\r\n]|\d+\.\d+\s*[,， ]\s*[-+]?\d+\.\d+/.test(s)) return '';
  return /^(未知|未命名|无名道路?|道路|停车场|入口|出口|当前位置|我的位置|公共厕所|卫生间|自动售货机|充电桩|中国|上海市?|null|undefined)$/i.test(s) ? '' : s;
}

function meters(fix: Coord, distance?: number, location?: mapCommon.LatLng): number {
  if (distance !== undefined && (!Number.isFinite(distance) || distance < 0)) return Infinity;
  if (!location) return distance ?? Infinity;
  const point: Coord = { lat: location.latitude, lng: location.longitude, system: 'GCJ02' };
  if (!Number.isFinite(point.lat) || Math.abs(point.lat) > 90 || !Number.isFinite(point.lng) || Math.abs(point.lng) > 180) return Infinity;
  return Math.max(distance ?? 0, straightLineMeters(fix, point));
}

export function nearestName(fix: Coord, result: site.ReverseGeocodeResult): string {
  if (fix.system !== 'GCJ02' || !fix.accuracyM || !Number.isFinite(fix.accuracyM) || fix.accuracyM < 0) return '';
  let best = Infinity;
  let name = '';
  for (const poi of result.pois ?? []) {
    const label = readable(poi.name);
    const d = meters(fix, poi.distance, poi.location);
    if (label && d < best && d + fix.accuracyM <= RADIUS_M) { best = d; name = label; }
  }
  if (name) return name;
  // A community or office compound may only be present in the area results.
  for (const area of result.aois ?? []) {
    const label = readable(area.name);
    const d = meters(fix, area.distance, area.location);
    if (label && d < best && d + fix.accuracyM <= RADIUS_M) { best = d; name = label; }
  }
  if (name) return name;
  for (const road of result.roads ?? []) {
    const label = readable(road.name);
    const d = meters(fix, road.distance, road.location);
    if (label && d < best && d + fix.accuracyM <= RADIUS_M) { best = d; name = label; }
  }
  if (name) return name;
  for (const crossing of result.intersections ?? []) {
    const label = readable(crossing.name);
    const d = meters(fix, crossing.distance, crossing.location);
    if (label && d < best && d + fix.accuracyM <= RADIUS_M) { best = d; name = label; }
  }
  if (name) return name;
  // Only accept an address tied to a measured nearby feature. A district or
  // unlocated free-form addressDescription cannot establish proximity.
  for (const poi of result.pois ?? []) {
    const label = chineseAddress(poi.address);
    const d = meters(fix, poi.distance, poi.location);
    if (label && d < best && d + fix.accuracyM <= RADIUS_M) { best = d; name = label; }
  }
  const street = result.addressComponent?.streetNumber;
  if (street) {
    const d = meters(fix, street.distance, street.location);
    const label = chineseAddress(street.formatAddress) || chineseAddress((street.streetName ?? '') + (street.streetNumber ?? ''));
    if (label && d < best && d + fix.accuracyM <= RADIUS_M) name = label;
  }
  return name;
}

// Some reverse lookups return only a district. For a saved shortcut, try one
// nearby query under the same timeout. Only a measured, readable label leaves here.
async function shortcutLandmark(context: common.UIAbilityContext, fix: Coord, check: () => void): Promise<string> {
  if (!fix.accuracyM || !Number.isFinite(fix.accuracyM) || fix.accuracyM < 0) return '';
  const result = await withOnlineAccess(() => {
    check();
    return site.nearbySearch(context, {
      location: { latitude: fix.lat, longitude: fix.lng }, radius: RADIUS_M, language: 'zh-CN'
    });
  });
  let best = Infinity;
  let name = '';
  for (const place of result.sites ?? []) {
    const d = meters(fix, place.distance, place.location);
    const label = readable(place.name) || chineseAddress(place.formatAddress);
    if (label && d < best && d + fix.accuracyM <= RADIUS_M) { best = d; name = label; }
  }
  return name;
}

export async function nearbyName(context: common.UIAbilityContext, fix: Coord, check: () => void,
  shortcut: boolean = false): Promise<string> {
  let timer: number | undefined;
  let open = true;
  try {
    const params: site.ReverseGeocodeParams = {
      location: { latitude: fix.lat, longitude: fix.lng }, radius: RADIUS_M, isExtension: true,
      isNearbyAoi: true, language: 'zh-CN'
    };
    const lookup = withOnlineAccess(() => {
      check();
      return site.reverseGeocode(context, params);
    }).then((result: site.ReverseGeocodeResult) => nearestName(fix, result))
      .catch(() => '').then(async (name: string): Promise<string> => {
        if (name || !shortcut || !open) return name;
        return shortcutLandmark(context, fix, () => {
          if (!open) throw new Error('查询已结束');
          check();
        });
      });
    const timeout = new Promise<string>(resolve => { timer = setTimeout(() => resolve(''), 3000); });
    return await Promise.race([lookup, timeout]);
  } catch (_) {
    return '';
  } finally {
    open = false;
    if (timer !== undefined) clearTimeout(timer);
  }
}
