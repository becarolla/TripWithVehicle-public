import { JourneyInput, Point } from './contracts';
import { nonnegative, validPoint } from './RouteIntegrity';

export function validateJourneyScope(input: JourneyInput): void {
  if (input.startPhase !== undefined && input.startPhase !== 'return') throw new Error('未知的行程阶段');
  if (!input.vehicles.length && input.startPhase !== 'return' && input.resuming !== true) {
    throw new Error('新行程至少需要一辆参与车辆');
  }
  if (input.vehicles.length > 2) throw new Error('当前范围为单人、单办事点、至多两辆车');
}

/** Validate the business snapshot, not user profiles or platform state. */
export function prepareJourneyInput(input: JourneyInput): JourneyInput {
  const snapshot: JourneyInput = JSON.parse(JSON.stringify(input));
  validateJourneyScope(snapshot);
  for (const value of [snapshot.outboundDepartureSec, snapshot.returnDepartureSec,
    snapshot.pickupBufferSec, snapshot.parkBufferSec]) {
    if (value !== undefined && !nonnegative(value)) throw new Error('本次行程的时间设置无效');
  }
  if (snapshot.startPhase === 'return') {
    snapshot.errand = snapshot.origin;
    delete snapshot.returnDepartureSec;
  }
  const points = new Map<string, Point>();
  for (const point of [...snapshot.points, snapshot.origin, snapshot.errand, snapshot.personGoal,
    ...snapshot.knownParking.map(p => p.point)]) {
    if (!validPoint(point)) {
      throw new Error('本次行程需要带名称和GCJ-02坐标的明确地点');
    }
    const previous = points.get(point.id);
    if (previous && (previous.lat !== point.lat || previous.lng !== point.lng)) {
      throw new Error('同一个地点ID对应了不同坐标，请先确认本次地点');
    }
    points.set(point.id, point);
  }
  const ids = new Set<string>();
  for (const vehicle of snapshot.vehicles) {
    if (typeof vehicle.id !== 'string' || !vehicle.id.trim() || ids.has(vehicle.id) ||
      !['car', 'ebike'].includes(vehicle.kind)) throw new Error('每辆车必须有独立身份和车型');
    ids.add(vehicle.id);
    if (!points.has(vehicle.currentPointId) || !points.has(vehicle.goalPointId)) {
      throw new Error('每辆参与车辆都需要实际当前位置和约定归处');
    }
  }
  snapshot.points = [...points.values()];
  return snapshot;
}
