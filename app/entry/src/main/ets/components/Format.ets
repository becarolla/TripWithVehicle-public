import { providerPlaceHint, chineseAddress, chineseName, providerPlaceName, UNNAMED_FIX } from './PlaceNames';
/**
 * 界面文本与口径格式化。只做展示转换：未知项显示「未知」，不补 0、不编造分钟数。
 */

import {
  Action,
  Known,
  Metrics,
  Plan,
  Place,
  ProviderCapabilities,
  ProviderId,
  TripContext
} from '../domain/Models';

export function durationText(value: Known<number> | undefined): string {
  if (value === undefined) {
    return '未知';
  }
  if (value.state === 'unknown') {
    return '未知';
  }
  const total = Math.round(value.value);
  const minutes = Math.floor(total / 60);
  const seconds = total % 60;
  if (minutes === 0) {
    return seconds.toString() + ' 秒';
  }
  if (seconds === 0) {
    return minutes.toString() + ' 分钟';
  }
  return minutes.toString() + ' 分 ' + seconds.toString() + ' 秒';
}

export function distanceText(value: Known<number> | undefined): string {
  if (value === undefined || value.state === 'unknown') {
    return '未知';
  }
  const meters = Math.round(value.value);
  if (meters >= 1000) {
    const km = meters / 1000;
    return km.toFixed(1) + ' 公里';
  }
  return meters.toString() + ' 米';
}

export function countText(value: Known<number> | undefined, unit: string): string {
  if (value === undefined || value.state === 'unknown') {
    return '未知';
  }
  return Math.round(value.value).toString() + ' ' + unit;
}

export function templateText(template: 'DIRECT' | 'CONNECT' | 'CAR_BIKE'): string {
  if (template === 'DIRECT') {
    return '直达走法';
  }
  if (template === 'CONNECT') {
    return '停车接驳';
  }
  return '汽车换电瓶车';
}

export function modeText(kind: string): string {
  if (kind === 'walk') {
    return '步行';
  }
  if (kind === 'transit') {
    return '公交';
  }
  if (kind === 'drive') {
    return '驾车';
  }
  if (kind === 'ebike') {
    return '电动车';
  }
  if (kind === 'errand') {
    return '办事';
  }
  if (kind === 'pickup') {
    return '取车';
  }
  if (kind === 'park') {
    return '停车';
  }
  return kind;
}

export function providerText(providerId: ProviderId | string): string {
  if (providerId === 'tencent') {
    return '腾讯位置服务';
  }
  return '华为 MapKit';
}

export function planTitle(plan: Plan): string {
  if (plan.kind === 'base') {
    return '基础走法 · ' + templateText(plan.template);
  }
  return '替代走法 · ' + templateText(plan.template);
}

export function planParkingText(plan: Plan, trip: TripContext): string {
  const ids: string[] = [];
  const labels: string[] = [];
  for (const action of plan.actions) {
    if (action.type === 'park' && action.placeId !== undefined && !ids.includes(action.placeId)) {
      ids.push(action.placeId);
      labels.push(placeLabel(trip, action.placeId));
    }
  }
  return labels.length > 0 ? '停车点：' + labels.join(' → ') : '本次无需挪动车辆';
}

export function metricSummary(metrics: Metrics): string[] {
  const lines: string[] = [];
  lines.push('地图行进估时：' + durationText(metrics.travelDurationSec));
  lines.push('含停车、取车等耗时：' + durationText(metrics.totalDurationSec));
  lines.push('步行：' + distanceText(metrics.walkingM));
  lines.push('电动车：' + distanceText(metrics.ebikeDistanceM));
  lines.push('公交换乘：' + countText(metrics.transitTransfers, '次'));
  lines.push('私车换用：' + countText(metrics.modeChanges, '次'));
  lines.push('办事后折返回取：' + countText(metrics.postErrandRetrievals, '次'));
  return lines;
}

/** 电瓶车估算标注；只对含估算段的方案显示，旧腾讯方案没有该字段。 */
export function planEstimateNote(plan: Plan): string {
  if (plan.estimate === undefined || plan.estimate.segments <= 0) {
    return '';
  }
  return '电瓶车估算：自行车路线，时长×0.6（仅电瓶车段）';
}

export function travelBasisNote(metrics: Metrics): string {  const total = metrics.totalDurationSec;
  if (total !== undefined && total.state === 'known') {
    return '总时间包含设置的停车、取车等预留时间';
  }
  return '出行时间只含地图行进估时，取车与停车时间未计入';
}

export function capabilityStatusText(caps: ProviderCapabilities): string {
  const parts: string[] = [];
  parts.push(providerText(caps.providerId));
  const ebike = caps.byCapability.ebike;
  if (ebike.support === 'unsupported') {
    parts.push('电瓶车不支持');
  } else if (ebike.support === 'unverified') {
    parts.push('电瓶车能力未确认');
  } else {
    parts.push('电瓶车支持');
  }
  if (caps.providerId === 'tencent') {
    parts.push(caps.keyInjected ? 'Key 已注入' : 'Key 未注入');
  }
  parts.push(caps.quota.state === 'unknown' ? '额度未知' : (caps.quota.state === 'ok' ? '额度可用' : '额度受限'));
  return parts.join(' · ');
}

export function availabilityText(caps: ProviderCapabilities): string {
  const search = caps.byCapability.placeSearch;
  if (search.availability === 'notActivated') {
    return '地点搜索未开通';
  }
  if (search.availability === 'unknown') {
    return '地点搜索可用性未知，以实际调用为准';
  }
  return '地点搜索可用';
}

/** 人车终态：人到个人终点，每辆车停在方案给出的最终位置。 */
export function finalStateText(plan: Plan, trip: TripContext): string {
  const parts: string[] = [];
  parts.push('人到 ' + savedPlaceLabel(trip.personGoal));
  for (const vehicle of trip.vehicles) {
    const placeId = plan.vehicleFinalPlaceIds[vehicle.vehicleId];
    const label = placeId === undefined ? '位置未知' : placeLabel(trip, placeId);
    parts.push((vehicle.kind === 'car' ? '汽车' : '电瓶车') + '停在 ' + label);
  }
  return parts.join(' · ');
}

export function placeText(place: Place | null): string {
  if (place === null) {
    return '未选择';
  }
  return savedPlaceLabel(place);
}

export function readablePlaceText(text?: string): string {
  const label = text?.trim() ?? '';
  return /^[(（]?\s*[-+]?\d{1,3}\.\d+\s*[,， ]\s*[-+]?\d{1,3}\.\d+\s*[)）]?$/.test(label) ? '' : label;
}

function isFix(place: Place): boolean {
  if (place.source === 'manual') return false;
  return place.source === 'location' || !!place.nearNameProvider || place.placeId.startsWith('p-loc-') ||
    (place.origin === 'user' && (place.label === '当前位置' || place.label === '我的位置'));
}

export function savedPlaceLabel(place: Place, homeId?: string, workId?: string): string {
  const name = readablePlaceText(place.label);
  if (isFix(place)) {
    if (name.startsWith('近') && chineseName(name.slice(1))) return name;
    if (!name.startsWith('近') && chineseName(name)) return '近' + name;
    const address = chineseAddress(place.address);
    if (address) return '近' + address;
    return UNNAMED_FIX;
  }
  if (place.source !== 'manual' && (place.origin === 'provider' || place.source === 'map')) {
    if (name.startsWith('近') && !chineseName(name)) return chineseAddress(place.address) || UNNAMED_FIX;
    return providerPlaceName(name, place.address);
  }
  if (name && name !== '未命名地点') return name;
  if (place.placeId === homeId && place.placeId === workId) return '家和公司';
  if (place.placeId === homeId) return '家';
  if (place.placeId === workId) return '公司';
  return '所选地点';
}

export function needsShortcutName(place: Place | null): boolean {
  return !!place && isFix(place) && place.origin === 'user' && place.coord?.system === 'GCJ02' &&
    savedPlaceLabel(place) === UNNAMED_FIX;
}

export function fixHint(time?: number, accuracy?: number): string {
  const parts: string[] = [];
  if (time && Number.isFinite(time)) {
    const d = new Date(time);
    const clock = d.getHours().toString().padStart(2, '0') + ':' + d.getMinutes().toString().padStart(2, '0');
    parts.push((d.getMonth() + 1).toString() + '/' + d.getDate().toString() + ' ' + clock);
  }
  if (accuracy !== undefined && Number.isFinite(accuracy) && accuracy > 0) {
    parts.push('精度约' + Math.ceil(accuracy).toString() + '米');
  }
  return parts.join(' · ');
}

// A button may need an entrance or street, but not a GPS timestamp in its title.
export function placeAddressHint(place: Place): string {
  const provider = isFix(place) || (place.source !== 'manual' && (place.origin === 'provider' || place.source === 'map'));
  if (provider && !isFix(place)) return providerPlaceHint(place.label, place.address);
  const address = provider ? chineseName(place.address) : readablePlaceText(place.address);
  const name = savedPlaceLabel(place);
  return address && address !== name && '近' + address !== name ? address : '';
}

export function placeHint(place: Place): string {
  const parts: string[] = [];
  const address = placeAddressHint(place);
  if (address) parts.push(address);
  if (isFix(place)) {
    const info = fixHint(place.coord?.capturedAtMs, place.coord?.accuracyM);
    if (info) parts.push(info);
  }
  return parts.join(' · ');
}

export function placeDescription(place: Place, homeId?: string, workId?: string): string {
  const hint = placeHint(place);
  return savedPlaceLabel(place, homeId, workId) + (hint ? ' · ' + hint : '');
}

export function actionText(action: Action, trip: TripContext): string {
  const type = modeText(action.type);
  if (action.type === 'errand') {
    return '在' + (action.placeId === trip.errand.placeId ? savedPlaceLabel(trip.errand) : '办事点') + '办事';
  }
  if (action.type === 'pickup' || action.type === 'park') {
    const place = placeLabel(trip, action.placeId);
    return type + '：' + place;
  }
  const from = placeLabel(trip, action.fromPlaceId);
  const to = placeLabel(trip, action.toPlaceId);
  return type + ' ' + from + ' → ' + to;
}

export function placeLabel(trip: TripContext, placeId: string | undefined): string {
  if (placeId === undefined) {
    return '未知地点';
  }
  if (trip.origin.placeId === placeId) {
    return savedPlaceLabel(trip.origin);
  }
  if (trip.errand.placeId === placeId) {
    return savedPlaceLabel(trip.errand);
  }
  if (trip.personGoal.placeId === placeId) {
    return savedPlaceLabel(trip.personGoal);
  }
  if (trip.places !== undefined) {
    for (const p of trip.places) {
      if (p.placeId === placeId) {
        return savedPlaceLabel(p);
      }
    }
  }
  return '未知地点';
}
