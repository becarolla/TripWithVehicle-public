import { routePlaceText } from './PlaceNames';
import { JourneyAction, JourneyInstruction, JourneyPlan, ParkingPoint, PlannedJourney, PlanPresentation, Point, RouteSection, Station,
  JourneyResult, TransitLine, isTransitEndpointPair, transitDirection } from '@trip/planner-core';

// The station where the rider gets off is not necessarily the train's destination.
export function transitHint(line: TransitLine): string {
  const sign = transitDirection(line);
  if (sign) {
    if (/^(?:开往|往)/.test(sign) || /方向$/.test(sign) || /^(?:内环|外环|顺时针|逆时针|上行|下行)$/.test(sign)) return sign;
    return sign + '方向';
  }
  const next = typeof line.nextStopName === 'string' ? line.nextStopName.trim() : '';
  if (next) return '上车后第一站 ' + routePlaceText(next);
  return line.mode === 'subway' || line.mode === 'rail' ? '方向未提供，请核对站台' : '';
}

export function transitTitle(line: TransitLine): string {
  const raw = line.lineName.trim();
  // Keep branch and express service names. Direction and endpoint ranges appear separately.
  const suffix = raw.match(/[（(]([^（）()]+)[）)]$/);
  if (!suffix) return raw;
  const label = suffix[1].trim();
  if (isTransitEndpointPair(label) || /[↔⇄⇆→←]|<->|->/.test(label) ||
    /^(?:(?:开往|往).+|.+方向|内环|外环|顺时针|逆时针|上行|下行)$/.test(label)) {
    return raw.slice(0, raw.length - suffix[0].length).trim() || raw;
  }
  return raw;
}

export interface FinalStop {
  id: string;
  place: string;
  who: string;
}

export interface JourneyOverview {
  outboundModes: string;
  returnModes: string;
  arrivals: FinalStop[];
  pickups: string[];
  title: string;
  returnLine: string;
  outbound: string;
  returning: string;
  finalPositions: string;
  scheduleNote: string;
}

function overviewPlace(point: Point, names: Map<string, string>): string {
  if (names.has(point.id) || hasPlaceName(point)) return instructionPlaceName(point, names);
  return point.name === '当前位置' || point.name === '我的位置' ? '定位点' : '所选地点';
}

function stopLabel(point: Point, ebike: boolean, roadside: string[], names: Map<string, string>): string {
  const label = overviewPlace(point, names);
  return ebike && roadside.includes(point.id) ? label + '附近' : label;
}

export function journeyOverview(journey: PlannedJourney, plan: JourneyPlan, roadside: string[],
  names: Map<string, string> = journeyPlaceNames(plan, journey.candidates.stations, journey.candidates.parking)): JourneyOverview {
  const outbound: string[] = [];
  const returning: string[] = [];
  const modes: string[] = [];
  const pickups: string[] = [];
  const backModes: string[] = [];
  let returnLine = '';
  const remaining = journey.input.startPhase === 'return';
  let leg = remaining ? returning : outbound;
  let previousVehicle = '';
  let earliestTransit = false;
  let returnTransit = false;
  const parkedAt = new Map<string, string>();
  for (const action of plan.actions) {
    if (action.kind === 'errand') { leg = returning; previousVehicle = ''; continue; }
    if (action.kind === 'pickup') {
      const vehicle = journey.input.vehicles.find(v => v.id === action.vehicleId);
      if (vehicle && (leg === returning || action.at.id !== journey.input.origin.id || parkedAt.has(vehicle.id))) {
        const bike = vehicle.kind === 'ebike';
        const at = stopLabel(action.at, bike, roadside, names);
        const phase = remaining ? '' : leg === returning ? '返程' : '去程';
        pickups.push(phase + '取' + (bike ? '电瓶车' : '汽车') + ' · ' + at);
      }
    }
    if (action.kind === 'park') parkedAt.set(action.vehicleId, action.at.id);
    if (action.kind !== 'travel') continue;
    const quote = action.quote;
    let mode = '';
    if (action.mode === 'transit') {
      const side = leg === outbound ? modes : backModes;
      let count = 0;
      for (const section of quote.sections) {
        if (section.mode !== 'transit') continue;
        const ride = section.transit;
        const type = ride?.mode === 'subway' ? '地铁' : ride?.mode === 'bus' ? '公交' : ride?.mode === 'rail' ? '铁路' : '公共交通';
        const line = ride ? transitTitle(ride) || type : type;
        const hint = ride ? transitHint(ride) : '';
        const station = ride && hasPlaceName(ride.boarding) ? routePlaceText(ride.boarding.name) : '上车处待核对';
        leg.push(station + (count ? '换乘' : '乘') + line + (hint ? '（' + hint + '）' : ''));
        side.push(type);
        if (leg === returning && !returnLine) returnLine = line;
        count++;
      }
      if (!count) {
        side.push('公共交通');
        leg.push('乘车信息待核对');
      }
      if (leg === returning) returnTransit = true;
      if (action.earliestDepartureOnly) earliestTransit = true;
      continue;
    } else if (action.mode === 'walk') {
      mode = '步行';
      leg.push('步行到' + overviewPlace(quote.to, names));
    } else {
      const ebike = action.mode === 'ebike';
      mode = ebike ? '骑电瓶车' : '开车';
      const vehicle = ebike ? '电瓶车' : '汽车';
      const to = stopLabel(quote.to, ebike, roadside, names);
      if (leg === returning) {
        const from = stopLabel(quote.from, ebike, roadside, names);
        const retrieve = action.vehicleId && parkedAt.get(action.vehicleId) === quote.from.id ? '取回原' : '取';
        const finishesHere = quote.to.id === plan.personFinalPointId && action.vehicleId !== undefined &&
          quote.to.id === plan.vehicleFinalPointIds[action.vehicleId];
        leg.push(from + retrieve + vehicle + (finishesHere ? '' : (ebike ? '，骑到' : '，开到') + to));
      } else {
        const changing = previousVehicle.length > 0 && previousVehicle !== action.vehicleId;
        leg.push((changing ? '换' + vehicle : ebike ? '骑电瓶车' : '开汽车') + '到' + to);
      }
      previousVehicle = action.vehicleId ?? '';
    }
    const side = leg === outbound ? modes : backModes;
    if (mode && side[side.length - 1] !== mode) side.push(mode);
  }
  const points = new Map<string, Point>();
  for (const p of journey.input.points) points.set(p.id, p);
  for (const p of journey.candidates.points) points.set(p.id, p);
  const person = points.get(plan.personFinalPointId) ?? journey.input.personGoal;
  const finalPositions: string[] = ['人到' + overviewPlace(person, names)];
  const arrivals: FinalStop[] = [{ id: person.id, place: overviewPlace(person, names), who: '我' }];
  for (const vehicle of journey.input.vehicles) {
    const moved = plan.actions.some((a: JourneyAction) => a.kind === 'travel' && a.vehicleId === vehicle.id);
    const place = points.get(plan.vehicleFinalPointIds[vehicle.id]);
    const label = vehicle.kind === 'car' ? '汽车' : '电瓶车';
    const who = label + (moved ? '' : '（不动）');
    const stop = place ? arrivals.find(s => s.id === place.id) : undefined;
    if (stop) stop.who += '、' + who;
    else arrivals.push({ id: place?.id ?? vehicle.id, place: place ? overviewPlace(place, names) : '地点待核对', who });
    finalPositions.push(label + (moved ? '停在' : '全程停在') + (place ? overviewPlace(place, names) : '未记录的地点'));
  }
  const outboundModes = modes.join(' → ');
  const returnModes = backModes.join(' → ');
  const title = remaining ? returnModes || '核对最终落点' : outboundModes || (returnModes ? '从办事点返程' : '在原地办事');
  const notes: string[] = [];
  if (earliestTransit) notes.push('班次按最早可出发时刻估计');
  if (returnTransit && journey.input.returnDepartureSec === undefined) notes.push(remaining ? '请核对余程班次' : '办完后请核对返程班次');
  return { title, outboundModes, returnModes, arrivals, pickups, returnLine: returnLine, outbound: remaining ? '' : outbound.join(' → ') || '人已在办事地点',
    returning: returning.join(' → ') || (remaining ? '请核对人和车辆是否已到各自终点' : '在办事点结束，车辆均已归位'), finalPositions: finalPositions.join('，'),
    scheduleNote: notes.join('，') };
}

export function journeyTripTime(seconds: number | null): string {
  if (seconds === null) return '时间待定';
  return tripMinutes(Math.ceil(seconds / 60));
}

function tripMinutes(minutes: number): string {
  if (minutes < 60) return minutes.toString() + '分钟';
  const hours = Math.floor(minutes / 60);
  return hours.toString() + '小时' + (minutes % 60 === 0 ? '' : (minutes % 60).toString() + '分');
}

interface LegMinutes {
  outbound: number;
  returning: number;
}

// Keep the existing rounded-up total. Assign a shared minute to the larger
// remainder, so the two displayed legs and the differences all use the same clock.
function legMinutes(view: PlanPresentation): LegMinutes | null {
  const out = view.roundTrip?.outboundSec;
  const back = view.roundTrip?.returnSec;
  if (out === undefined || back === undefined || out === null || back === null ||
    out < 0 || back < 0 || !Number.isFinite(out + back) || out + back !== view.comparedTimeSec) return null;
  const total = Math.ceil((out + back) / 60);
  let outbound = Math.floor(out / 60);
  const extra = total - outbound - Math.floor(back / 60);
  if (extra === 2 || (extra === 1 && out % 60 >= back % 60)) outbound++;
  return { outbound, returning: total - outbound };
}

function legLabel(minutes: number, seconds: number | null): string {
  return minutes === 0 && seconds !== 0 ? '不足1分钟' : '约' + tripMinutes(minutes);
}

export interface ComparisonTimes {
  outboundTime: string;
  returnTime: string;
  roundTripDifference: string;
}

export function comparisonTimes(view: PlanPresentation, choices: PlanPresentation[]): ComparisonTimes {
  const text: ComparisonTimes = { outboundTime: '', returnTime: '', roundTripDifference: '' };
  const legs = legMinutes(view);
  if (!legs) return text;
  text.outboundTime = '去程' + legLabel(legs.outbound, view.roundTrip.outboundSec);
  text.returnTime = '回程' + legLabel(legs.returning, view.roundTrip.returnSec);
  const diff = view.roundTripDifference;
  if (!diff || !view.canStart) return text;
  const index = choices.findIndex(other => other.planId === diff.comparedPlanId && other.canStart);
  if (index < 0) return text;
  const other = legMinutes(choices[index]);
  if (!other) return text;
  const out = legs.outbound - other.outbound;
  const back = legs.returning - other.returning;
  if (out * back >= 0) return text;
  const change = (minutes: number): string => (minutes < 0 ? '少' : '多') + tripMinutes(Math.abs(minutes));
  const total = out + back;
  text.roundTripDifference = '比第' + (index + 1).toString() + '条方案，去程' + change(out) +
    '，回程' + change(back) + '，往返' + (total !== 0 ? change(total) : diff.totalSec === 0 ? '用时相同' : '用时相近');
  return text;
}

export function journeySeconds(value: number | null): string {
  return value === null ? '时间未提供' : Math.ceil(value / 60).toString() + '分钟';
}
export function journeyMeters(value: number | null): string {
  return value === null ? '距离未提供' : value < 1000 ? Math.round(value).toString() + '米' : (value / 1000).toFixed(1) + '公里';
}
export function instructionAction(step: JourneyInstruction): string {
  const vehicle = step.vehicleKind === 'ebike' ? '电瓶车' : step.vehicleKind === 'car' ? '汽车' : '车';
  if (step.kind === 'pickup') return '取' + vehicle;
  if (step.kind === 'park') return '停好' + vehicle;
  if (step.kind === 'errand') return '办理事项';
  if (step.kind === 'board') return '上车';
  if (step.kind === 'alight') return '下车';
  if (step.kind === 'ride') return '乘车';
  if (step.kind === 'ebike') return '骑电瓶车';
  if (step.kind === 'drive') return '开车';
  return '步行';
}
export function hasPlaceName(point: Point): boolean {
  const raw = point.name.trim();
  return raw.length > 0 && !/^(我的位置|当前位置|未命名地点|未命名步行接驳点|未提供站名|道路起点|道路终点)$/.test(raw) &&
    !/^[-+]?\d{1,3}\.\d+\s*[,，]\s*[-+]?\d{1,3}\.\d+$/.test(raw);
}

// Local labels are for display only. Match every occurrence, including
// repeated IDs in older plans, against the exact original route point.
export function routeLabelKey(point: Point): string {
  return 'local:' + JSON.stringify([point.id, point.system, String(point.lat), String(point.lng), point.name]);
}

export function profilePlaceName(point: Point, homeId?: string, workId?: string): string {
  if (hasPlaceName(point)) return routePlaceText(point.name);
  if (point.id === homeId) return point.id === workId ? '家和公司' : '家';
  if (point.id === workId) return '公司';
  return point.name === '当前位置' || point.name === '我的位置' ? '定位点' : '';
}

function stationLabel(station: Point): string {
  return station.name.endsWith('站') ? station.name : station.name + '站';
}

/** Labels belong to this plan. Coordinates and route endpoints always remain those of the original Point. */
export function journeyPlaceNames(plan: JourneyPlan, stations: Station[], parking: ParkingPoint[],
  homeId?: string, workId?: string, local?: Map<string, string>): Map<string, string> {
  const names = new Map<string, string>();
  local?.forEach((label, key) => { names.set(key, label); });
  if (homeId) names.set(homeId, homeId === workId ? '家和公司' : '家');
  if (workId && workId !== homeId) names.set(workId, '公司');
  const accessName = (access: Point, station: Point): string => {
    if (!hasPlaceName(access)) return stationLabel(station) + '出入口';
    return access.name.includes(station.name) ? access.name : station.name + ' ' + access.name;
  };
  for (const action of plan.actions) {
    if (action.kind !== 'travel' || action.mode !== 'transit') continue;
    for (const section of action.quote.sections) {
      const ride = section.transit;
      if (ride === undefined) continue;
      if (ride.entrance !== undefined) names.set(ride.entrance.id, accessName(ride.entrance, ride.boarding));
      if (ride.exit !== undefined) names.set(ride.exit.id, accessName(ride.exit, ride.alighting));
    }
  }
  for (const station of stations) {
    for (const entrance of station.entrances) {
      if (!names.has(entrance.id)) names.set(entrance.id, accessName(entrance, station.point));
    }
  }
  for (let i = 0; i + 1 < plan.actions.length; i++) {
    const action = plan.actions[i];
    if (action.kind !== 'park' || !/^(?:内部|地上|地下|公共|露天|道路|临时|专用|机动车|汽车)*(?:停车场|停车库|停车位)(?:[（(](?:内部|内部专用|仅限内部|仅供内部)[）)])?$/.test(action.at.name.trim())) continue;
    const following = plan.actions[i + 1];
    if (following.kind !== 'travel' || following.mode !== 'transit' || following.quote.from.id !== action.at.id) continue;
    const ride = following.quote.sections.find(s => s.transit !== undefined)?.transit;
    if (!ride || !hasPlaceName(ride.boarding)) continue;
    const candidate = parking.find(p => p.point.id === action.at.id);
    const station = stationLabel(ride.boarding);
    const byStation = candidate !== undefined && (candidate.stationIds.includes(ride.boarding.id) ||
      stations.some(s => s.point.id === ride.boarding.id && candidate.stationIds.includes(s.id)));
    names.set(action.at.id, byStation ? station + '旁的' + action.at.name : action.at.name + '（换乘' + station + '）');
  }
  return names;
}

export function instructionPlaceName(point: Point, names?: Map<string, string>): string {
  const local = names?.get(routeLabelKey(point));
  if (local) return local;
  const label = names?.get(point.id);
  // A user-supplied, specific name takes precedence over the profile role.
  if ((label === '家' || label === '公司' || label === '家和公司') && hasPlaceName(point)) return routePlaceText(point.name);
  return routePlaceText(label ?? (hasPlaceName(point) ? point.name : profilePlaceName(point) || '所选地点'));
}

export function instructionTitle(step: JourneyInstruction, names?: Map<string, string>): string {
  const action = instructionAction(step);
  const from = instructionPlaceName(step.from, names);
  const to = instructionPlaceName(step.to, names);
  if (step.kind === 'pickup' || step.kind === 'park' || step.kind === 'errand' || step.kind === 'board' ||
    step.kind === 'alight') return action + ' · ' + to;
  if (step.kind === 'walk' && from === to) return '步行接驳 · ' + to;
  const mode = step.kind === 'ride' && step.transit !== undefined ? '乘坐' + step.transit.lineName : action;
  return mode + ' · ' + from + ' → ' + to;
}
export function instructionDetail(step: JourneyInstruction, roadside: string[] = [], names?: Map<string, string>): string {
  const texts: string[] = [];
  if (step.transit !== undefined) {
    texts.push(transitTitle(step.transit));
    const hint = transitHint(step.transit);
    if (hint) texts.push(hint);
    if (step.kind === 'board' && step.transit.entrance !== undefined) texts.push('入口：' + instructionPlaceName(step.transit.entrance, names));
    if (step.kind === 'alight' && step.transit.exit !== undefined) texts.push('出口：' + instructionPlaceName(step.transit.exit, names));
  }
  if (step.distanceM !== null) texts.push(journeyMeters(step.distanceM));
  if (step.durationSec !== null) texts.push(journeySeconds(step.durationSec));
  if (step.estimateNote !== undefined) texts.push(step.estimateNote);
  const roadsideEbike = step.vehicleKind === 'ebike' && roadside.includes(step.to.id);
  if (step.kind === 'pickup') texts.push(roadsideEbike ? '到上次实际停放的位置取原车' : '取回此处停放的原车');
  if (step.kind === 'park') texts.push(roadsideEbike
    ? '在附近允许停放的位置停好，记住取车位置' : '停好车辆后再继续下一步');
  return texts.join(' · ');
}
export function stageText(stage: string, elapsedSec: number = 0): string {
  let label = '整理行程方案';
  if (stage === 'discovery') label = '查找接驳车站';
  if (stage === 'search') label = '规划往返与取车路线';
  if (stage === 'audit') label = '检查人车能否各自归位';
  return elapsedSec < 10 ? label + '…' : label + ' · 已等待' + elapsedSec.toString() + '秒';
}

// A failed query is not an unfinished route that someone can follow.
// Explain one useful next step only when no representative can be shown.
export function noPlanMessage(result: JourneyResult, vehicleCount: number): string {
  if (result.recommendationNotice) return result.recommendationNotice;
  const gaps = result.gaps;
  if (result.truncated || gaps.some(g => g.kind === 'budget')) {
    if (vehicleCount > 1) return '没查到完整走法。可以少选一辆车再试。';
    return '未查完所有走法。请核对起点和终点，或稍后重试。';
  }
  if (gaps.some(g => g.kind === 'parking' && g.vehicleKind === 'car')) {
    return '没找到合适的汽车停车点。请核对停车地点或换种走法。';
  }
  if (gaps.some(g => g.kind === 'time')) return '前后路段时间接不上，请调整行程后再试。';
  if (gaps.some(g => g.kind === 'stations' || g.kind === 'transit-details')) {
    return '公交或地铁信息不完整，请稍后重新计算。';
  }
  if (gaps.some(g => g.kind === 'route')) return '部分路段暂时查不到，请稍后重新计算。';
  return '暂未找到能让人和车都到达终点的走法，请核对车位和终点。';
}
