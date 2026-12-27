import { routePlaceText } from './PlaceNames';
import { JourneyInstruction, JourneyPlan, Point } from '@trip/planner-core';
import { hasPlaceName, instructionPlaceName, journeyMeters, transitHint, transitTitle } from './JourneyText';

export type StagePhase = 'outbound' | 'errand' | 'return';

export interface DestinationRange {
  start: number;
  end: number;
  phase: StagePhase;
}

export interface StageNavigation {
  label: string;
  step: JourneyInstruction;
}

export interface StageLine {
  icon: string;
  title: string;
  tag: string;
  note: string;
}

export interface DestinationStage {
  range: DestinationRange;
  destination: string;
  lines: StageLine[];
  instruction: string;
  confirm: string;
  navigation: StageNavigation[];
  hasVehicle: boolean;
  pickupHint: string;
}

// Do not present a partial sum when any walking section has unknown length.
function walkLabel(walks: JourneyInstruction[]): string {
  if (!walks.length) return '';
  let meters = 0;
  for (const walk of walks) {
    if (walk.distanceM === null || !Number.isFinite(walk.distanceM) || walk.distanceM < 0) return '步行';
    meters += walk.distanceM;
  }
  return meters >= 1 ? '步行约' + journeyMeters(meters) : '步行';
}

/** Each range is contiguous in the saved execution. The errand always stands alone. */
export function destinationRanges(steps: JourneyInstruction[]): DestinationRange[] {
  const ranges: DestinationRange[] = [];
  // A complete ordinary itinerary includes its errand. A replanned return has no errand step.
  let phase: StagePhase = steps.some(step => step.kind === 'errand') ? 'outbound' : 'return';
  let i = 0;
  while (i < steps.length) {
    const start = i;
    if (steps[i].kind === 'errand') {
      ranges.push({ start, end: ++i, phase: 'errand' });
      phase = 'return';
      continue;
    }
    while (i < steps.length && steps[i].kind === 'walk') i++;
    if (i > start) {
      // A walk to a parked vehicle ends at that vehicle, with its pickup.
      if (steps[i]?.kind === 'pickup') i++;
      else if (steps[i]?.kind === 'board') i = endOfRide(steps, i);
    } else if (steps[i].kind === 'board') {
      i = endOfRide(steps, i);
    } else if (steps[i].kind === 'pickup' || steps[i].kind === 'drive' || steps[i].kind === 'ebike') {
      const vehicle = steps[i].vehicleId;
      if (steps[i].kind === 'pickup') i++;
      if (steps[i]?.vehicleId === vehicle && (steps[i]?.kind === 'drive' || steps[i]?.kind === 'ebike')) {
        i++;
        if (steps[i]?.kind === 'park' && steps[i].vehicleId === vehicle) i++;
      }
    } else {
      i++;
    }
    ranges.push({ start, end: i, phase });
  }
  return ranges;
}

function endOfRide(steps: JourneyInstruction[], board: number): number {
  const action = steps[board].parentActionIndex;
  let end = board + 1;
  if (steps[end]?.kind === 'ride' && steps[end].parentActionIndex === action) {
    end++;
    if (steps[end]?.kind === 'alight' && steps[end].parentActionIndex === action) end++;
  }
  return end;
}

export function destinationProgressLabel(steps: JourneyInstruction[], nextIndex: number): string {
  const ranges = destinationRanges(steps);
  const current = ranges.find(r => r.start <= nextIndex && nextIndex < r.end);
  if (!current) return '行程已完成';
  if (current.phase === 'errand') return '办事中';
  const side = ranges.filter(r => r.phase === current.phase);
  return (current.phase === 'return' ? '返程' : '去程') + ' · 第 ' +
    (side.indexOf(current) + 1).toString() + ' / ' + side.length.toString() + ' 段';
}

function vehicleName(step: JourneyInstruction): string {
  return step.vehicleKind === 'ebike' ? '电瓶车' : step.vehicleKind === 'car' ? '汽车' : '车';
}

function knownPlace(point: Point, names: Map<string, string>, purpose: string): string {
  return names.has(point.id) || hasPlaceName(point) ? instructionPlaceName(point, names) : purpose;
}

interface StageRoute {
  remaining: JourneyInstruction[];
  target: Point;
  walks: JourneyInstruction[];
  pickup?: JourneyInstruction;
  movement?: JourneyInstruction;
  ride?: JourneyInstruction;
  navigation: StageNavigation[];
}

// Rebuild the same endpoints from saved progress for both the screen and the map handoff.
export function stageRoute(steps: JourneyInstruction[], range: DestinationRange, plan: JourneyPlan,
  nextIndex: number, recordedPickup: boolean): StageRoute {
  const remaining = steps.slice(Math.max(range.start, nextIndex), range.end);
  const last = remaining[remaining.length - 1];
  const pickup = remaining.find(s => s.kind === 'pickup');
  const movement = remaining.find(s => s.kind === 'ebike' || s.kind === 'drive');
  const ride = remaining.find(s => s.kind === 'ride');
  const walks = remaining.filter(s => s.kind === 'walk');
  let target = last.to;
  const parent = plan.actions[last.parentActionIndex];
  if (last.kind === 'walk' && parent?.kind === 'travel' &&
    steps[range.end]?.parentActionIndex !== last.parentActionIndex) target = parent.quote.to;
  const navigation: StageNavigation[] = [];
  if (walks.length && !(pickup && recordedPickup)) {
    const walk = walks[0];
    const walkNav: JourneyInstruction = { kind: 'walk', from: walk.from,
      to: ride ? walks[walks.length - 1].to : target, distanceM: null, durationSec: null,
      accounting: 'detail-only', parentActionIndex: walk.parentActionIndex };
    // A transfer may have a walk between two labels at the exact same pin.
    // Only compare the final handoff coordinates. Nearby station exits can be distinct.
    if (walkNav.from.lat !== walkNav.to.lat || walkNav.from.lng !== walkNav.to.lng) {
      navigation.push({ label: '步行导航', step: walkNav });
    }
  }
  if (ride?.transit) navigation.push({ label: '查看线路', step: ride });
  if (movement) navigation.push({ label: movement.kind === 'ebike' ? '骑行导航' : '驾车导航', step: movement });
  return { remaining, target, walks, pickup, movement, ride, navigation };
}

export function describeDestination(steps: JourneyInstruction[], range: DestinationRange, plan: JourneyPlan,
  names: Map<string, string>, roadside: string[], nextIndex: number = range.start, recordedPickup?: string, parkingReminder: string = ''): DestinationStage {
  const route = stageRoute(steps, range, plan, nextIndex, !!recordedPickup);
  const remaining = route.remaining;
  const first = remaining[0];
  const last = remaining[remaining.length - 1];
  const target = route.target;
  const walks = route.walks;
  const pickup = route.pickup;
  const movement = route.movement;
  const ride = route.ride;
  const transit = (ride ?? remaining.find(s => s.transit !== undefined))?.transit;
  // Reaching the user's final address on the outbound leg may simply be a vehicle change.
  // The next pickup, with no intervening travel, is the reason for this stop.
  const next = steps[range.end];
  const change = last.kind === 'park' && next?.kind === 'pickup' && next.vehicleId !== last.vehicleId ? next : undefined;
  let purpose = '本次选定地点';
  if (change) purpose = vehicleName(change) + '停放处';
  else if (range.phase === 'errand' || next?.kind === 'errand') purpose = '办事地点';
  else if (range.end === steps.length && target.id === plan.personFinalPointId) purpose = '本次终点';
  else if (last.kind === 'pickup') purpose = vehicleName(last) + '停放处';
  else if (last.kind === 'park') purpose = vehicleName(last) + (last.vehicleId && plan.vehicleFinalPointIds[last.vehicleId] === target.id ? '归处' : '停放处');
  const name = last.kind === 'pickup' && recordedPickup ? recordedPickup : knownPlace(target, names, purpose);
  const atRoadside = last.vehicleKind === 'ebike' && roadside.includes(target.id);
  // A recorded parking spot may differ from the route's reference. Its last
  // walking distance is not supplied by the provider.
  const foot = walks.length && pickup && recordedPickup ? '步行' : walkLabel(walks);
  const stage: DestinationStage = { range, destination: name, lines: [], instruction: '', confirm: '到达后确认',
    navigation: route.navigation, pickupHint: '', hasVehicle: !!pickup || !!movement || last.kind === 'park' };
  const add = (icon: string, title: string, tag: string = '', note: string = ''): void => {
    stage.lines.push({ icon, title, tag, note });
  };
  if (foot) add('walk', foot);
  if (range.phase === 'errand') {
    add('pin', name, '办事');
    stage.confirm = range.end < steps.length ? '办完了，开始返程' : '办完了，结束行程';
  } else if (transit !== undefined) {
    const line = transitTitle(transit);
    const entrance = transit.entrance && hasPlaceName(transit.entrance) ? transit.entrance.name.trim() : '';
    const exit = transit.exit && hasPlaceName(transit.exit) ? transit.exit.name.trim() : '';
    const boarding = hasPlaceName(transit.boarding) ? routePlaceText(transit.boarding.name) : '';
    const alighting = hasPlaceName(transit.alighting) ? routePlaceText(transit.alighting.name) : '';
    if (ride !== undefined) {
      const board = remaining.some(step => step.kind === 'board');
      if (board || boarding) {
        add('pin', boarding || '请核对上车处', board ? '上车' : '已上车', board && entrance ? entrance + '进站' : '');
      }
      const direction = transitHint(transit);
      const count = board && transit.stopCount !== undefined && Number.isSafeInteger(transit.stopCount) && transit.stopCount > 0 ?
        transit.stopCount.toString() + '站' : '';
      const icon = transit.mode === 'bus' ? 'bus' : transit.mode === 'subway' || transit.mode === 'rail' ? 'train' : 'route';
      add(icon, line || '公共交通', '',
        [direction, count].filter(s => !!s).join(' · '));
    }
    const nextRide = steps.slice(range.end).find(s => s.kind !== 'walk');
    const hints: string[] = [];
    if (nextRide?.kind === 'board' && nextRide.transit) {
      const nextLine = transitTitle(nextRide.transit);
      hints.push(nextLine ? '换乘' + nextLine : '在此换乘');
    } else if (parkingReminder) {
      hints.push(parkingReminder);
    } else if (exit) {
      hints.push('地图标注出口 ' + exit);
    }
    add('pin', alighting || '请核对下车处', '下车', hints.join(' · '));
    stage.confirm = '下车后确认';
  } else if (movement || last.kind === 'park') {
    const vehicle = vehicleName(last);
    if (pickup) {
      const origin = recordedPickup || knownPlace(first.from, names, vehicle + '停放处');
      stage.pickupHint = '到' + origin + '取' + vehicle;
      add('parking', origin, '取' + vehicle);
    }
    if (movement) {
      const bike = movement.kind === 'ebike';
      add(bike ? 'bike' : 'car', bike ? '骑电瓶车' : '开汽车');
    }
    const notes: string[] = [];
    if (last.kind === 'park') {
      if (last.vehicleKind === 'car' && /内部|专用/.test(target.name)) notes.push('先核实本车能否进入');
      if (atRoadside) notes.push('在附近按标识停车');
      stage.confirm = '停好' + vehicle + '后确认';
    }
    if (change) notes.push('换' + vehicleName(change));
    add(last.kind === 'park' ? 'parking' : 'pin', name, last.kind === 'park' ? '停车' : '到达', notes.join(' · '));
  } else if (pickup) {
    stage.pickupHint = '到' + name + '取' + vehicleName(pickup);
    add('parking', name, '取' + vehicleName(pickup));
    stage.confirm = '取到' + vehicleName(pickup) + '后确认';
  } else {
    add('pin', name, '到达');
  }
  // The clipboard and alternative comparison read the same ordered actions as the screen.
  stage.instruction = stage.lines.map(row => [row.title, row.tag, row.note].filter(s => !!s).join(' · ')).join('\n');
  return stage;
}
