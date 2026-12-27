import { INITIAL_CANDIDATE_POLICY, JourneyExecution, JourneyInstruction, PlannedJourney, Point } from '@trip/planner-core';
import { distanceM } from '@trip/planner-core/src/location';
import { destinationRanges, DestinationRange } from '../components/DestinationStages';
import { gateAtStation, normalizeGateLabel, stationBaseName } from './BikeGateNames';
import type { ActiveJourneyV2 } from './JourneyServiceV2';

export interface ParkingFix extends Point { capturedAtMs?: number; accuracyM?: number }
export interface BikeGateChoice { gate: string; position?: ParkingFix }
export interface BikeGatePrompt { station: Point; vehicleId: string; parking: Point; plannedGate: string }
export interface BikeGateStop extends BikeGatePrompt { parkActionIndex: number }
export interface BikeGateRecord extends BikeGateChoice {
  station: Point;
  vehicleId: string;
  parkingId: string;
  parkActionIndex: number;
}
export interface BikeGateReminder {
  stationName: string;
  gate: string;
  sameStation: boolean;
  confirmed: boolean;
  position?: Point;
  mapExit?: string;
}

function sameMetroStation(a: Point, b: Point): boolean {
  const name = stationBaseName(a.name);
  return a.id === b.id || (name.length > 0 && name === stationBaseName(b.name) &&
    distanceM(a, b) <= INITIAL_CANDIDATE_POLICY.stationParkingRadiusM);
}

function pointGate(point: Point | undefined, station: Point): string {
  if (!point) return '';
  return normalizeGateLabel(point.name) || gateAtStation(point.name, station.name);
}

function stopForPark(steps: JourneyInstruction[], i: number, roadside: string[], journey?: PlannedJourney): BikeGateStop | null {
  const park = steps[i];
  if (park.kind !== 'park' || park.vehicleKind !== 'ebike' || !park.vehicleId || !roadside.includes(park.to.id)) return null;
  // Pair this particular parking operation with its next pickup, not with any visit to the station.
  const nextPickup = steps.slice(i + 1).find(s => s.kind === 'pickup' && s.vehicleId === park.vehicleId);
  const errand = steps.find(s => s.kind === 'errand');
  if (!errand || !nextPickup || nextPickup.from.id !== park.to.id ||
    park.parentActionIndex >= errand.parentActionIndex || nextPickup.parentActionIndex <= errand.parentActionIndex) return null;
  const board = steps.slice(i + 1).find(s => s.kind !== 'walk');
  if (board?.kind !== 'board' || board.transit?.mode !== 'subway') return null;
  const line = board.transit;
  const entry = line.entrance;
  const matchesStation = sameMetroStation(park.to, line.boarding) ||
    (entry !== undefined && (entry.id === park.to.id || distanceM(entry, park.to) <= 8));
  const ids = journey?.candidates.parking.find(p => p.point.id === park.to.id)?.stationIds;
  if (!matchesStation && !ids?.includes(line.boarding.id) &&
    !journey?.candidates.stations.some(s => ids?.includes(s.id) && s.mode === 'subway' && sameMetroStation(s.point, line.boarding))) return null;
  const gate = pointGate(park.to, line.boarding) || pointGate(entry, line.boarding);
  return { station: line.boarding, parking: park.to, vehicleId: park.vehicleId, plannedGate: gate, parkActionIndex: park.parentActionIndex };
}

export function plannedBikeGateStops(journey: PlannedJourney, execution: JourneyExecution, roadside: string[]): BikeGateStop[] {
  const stops: BikeGateStop[] = [];
  execution.steps.forEach((s, i) => {
    if (s.kind !== 'park') return;
    const stop = stopForPark(execution.steps, i, roadside, journey);
    if (stop) stops.push(stop);
  });
  return stops;
}

function currentRange(active: ActiveJourneyV2): DestinationRange | undefined {
  const execution = active.execution;
  return destinationRanges(execution.steps).find(r => r.start <= execution.nextStepIndex && execution.nextStepIndex < r.end);
}

function stopAt(active: ActiveJourneyV2, i: number): BikeGateStop | null {
  const step = active.execution.steps[i];
  if (active.bikeGateStops !== undefined) {
    return active.bikeGateStops.find(s => s.parkActionIndex === step.parentActionIndex &&
      s.vehicleId === step.vehicleId && s.parking.id === step.to.id) ?? null;
  }
  return stopForPark(active.execution.steps, i, active.roadsidePointIds ?? []);
}

export function bikeParkingGate(active: ActiveJourneyV2): BikeGateStop | null {
  if (active.status !== 'running') return null;
  const range = currentRange(active);
  if (range?.phase !== 'outbound') return null;
  return stopAt(active, range.end - 1);
}

export function recordBikeGate(active: ActiveJourneyV2, choice: BikeGateChoice): void {
  const stop = bikeParkingGate(active);
  if (!stop) throw new Error('当前目的地已变化，请重新核对停车站口');
  const gate = normalizeGateLabel(choice.gate);
  if (choice.gate.trim() && !gate) throw new Error('请填写一个站口，例如 2 号口或 A 口');
  const pos = choice.position;
  if (pos && (pos.system !== 'GCJ02' || !Number.isFinite(pos.lat) || !Number.isFinite(pos.lng) ||
    Math.abs(pos.lat) > 90 || Math.abs(pos.lng) > 180)) throw new Error('停车位置无效，请重新标记');
  if (!gate && !pos) return;
  const record: BikeGateRecord = { station: stop.station, parkingId: stop.parking.id, vehicleId: stop.vehicleId,
    parkActionIndex: stop.parkActionIndex, gate: gate };
  if (pos) record.position = pos;
  const records = (active.bikeGateRecords ?? []).filter(r => r.parkActionIndex !== stop.parkActionIndex);
  records.push(record);
  active.bikeGateRecords = records;
}

// The same segment is rendered in execution, the full route and the clipboard.
// Do not project a pickup reminder from the current segment onto another ride.
export function bikeReturnGate(active: ActiveJourneyV2, segment?: DestinationRange): BikeGateReminder | null {
  if (active.status !== 'running') return null;
  const range = segment ?? currentRange(active);
  if (range?.phase !== 'return') return null;
  const steps = active.execution.steps;
  const alight = steps[range.end - 1];
  if (alight.kind !== 'alight' || !alight.transit) return null;
  // Intermediate rides and transfers must not tell the rider to leave the station.
  let next = range.end;
  while (steps[next]?.kind === 'walk') next++;
  const pickup = steps[next];
  if (next < active.execution.nextStepIndex || !pickup?.vehicleId || active.execution.state.vehiclePointIds[pickup.vehicleId] !== pickup.from.id) return null;
  return reminderForPickup(active, next, alight, false);
}

export function returnParkingText(info: BikeGateReminder | null): string {
  if (!info) return '';
  const station = stationBaseName(info.stationName);
  const where = (station ? station + '站' : '') + info.gate;
  if (info.confirmed && info.gate) {
    const actual = '记录的车位在' + where + '附近';
    if (!info.sameStation) return actual;
    const exit = normalizeGateLabel(info.mapExit ?? '');
    if (exit && exit !== normalizeGateLabel(info.gate)) {
      return actual + '。地图建议出口为' + exit + '，请核对现场通行';
    }
    return actual;
  }
  if (info.position) return '按已标记的车位取车';
  return info.gate ? '预计停在' + where + '附近，未确认' : '';
}

/** Also label the pickup destination in the overview/next stop with the actual parking side. */
export function bikePickupGate(active: ActiveJourneyV2, range: DestinationRange): BikeGateReminder | null {
  if (active.status !== 'running' || range.phase !== 'return') return null;
  const steps = active.execution.steps;
  let i = range.start;
  while (i < range.end && steps[i].kind === 'walk') i++;
  if (i >= range.end) return null;
  let prev = i - 1;
  while (prev >= 0 && steps[prev].kind === 'walk') prev--;
  const alight = prev >= 0 && steps[prev].kind === 'alight' ? steps[prev] : undefined;
  return reminderForPickup(active, i, alight, true);
}

function reminderForPickup(active: ActiveJourneyV2, i: number, alight: JourneyInstruction | undefined, onlyRecorded: boolean): BikeGateReminder | null {
  const steps = active.execution.steps;
  const pickup = steps[i];
  if (pickup?.kind !== 'pickup' || pickup.vehicleKind !== 'ebike') return null;
  let parked = i - 1;
  while (parked >= 0 && !(steps[parked].kind === 'park' && steps[parked].vehicleId === pickup.vehicleId)) parked--;
  if (parked < 0 || steps[parked].to.id !== pickup.from.id) return null;
  const park = steps[parked];
  const record = active.bikeGateRecords?.find(r => r.vehicleId === park.vehicleId && r.parkingId === park.to.id &&
    r.parkActionIndex === park.parentActionIndex);
  if (onlyRecorded && !record) return null;
  const plan = stopAt(active, parked);
  const station = record?.station ?? plan?.station;
  const gate = record ? record.gate : plan?.plannedGate ?? '';
  if (!station || (!gate && !record?.position)) return null;
  return { stationName: stationBaseName(station.name) || station.name, gate: gate, confirmed: !!record?.gate,
    sameStation: alight?.transit?.mode === 'subway' && sameMetroStation(station, alight.transit.alighting),
    position: record?.position, mapExit: alight?.transit ? pointGate(alight.transit.exit, alight.transit.alighting) || undefined : undefined };
}
