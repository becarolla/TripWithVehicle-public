/**
 * 动作序列状态模拟（M4 的纯规则部分）。
 *
 * 规则：
 * - 每次 drive/ebike 前，人和被用车必须在同一地点；只移动被用车；
 * - walk/transit 只移动人，不移动任何车；
 * - pickup / park 是明确事件，必须发生在人车同址；
 * - errand 必须确实在本次办事点；
 * - 每个动作后保留人车快照；
 * - 终态要求人 E、Trip.vehicles 中每辆车 goal（包括本次未使用的车）。
 *
 * 本文件不查地图、不读存储；动作里的 legId 只用于展示/进度，不参与模拟。
 */

import { Action, ActionType, TripContext } from './Models';
import { PlaceIndex, collectTripPlaces } from './Candidates';

export interface ActionStateSnapshot {
  actionIndex: number;
  personPlaceId: string;
  vehiclesAt: Record<string, string>;
}

export interface SimulationResult {
  feasible: boolean;
  failureReason: string;
  snapshots: ActionStateSnapshot[];
  personFinalPlaceId: string;
  vehicleFinalPlaceIds: Record<string, string>;
}

function copyVehicleMap(map: Map<string, string>): Record<string, string> {
  const out: Record<string, string> = {};
  for (const id of map.keys()) {
    const at = map.get(id);
    if (at !== undefined) {
      out[id] = at;
    }
  }
  return out;
}

function text(value: string | undefined): string {
  return value === undefined ? '' : value;
}

function actionKeyPart(a: Action): string {
  return a.type + ':' + text(a.fromPlaceId) + '>' + text(a.toPlaceId) +
    ':' + text(a.vehicleId) + ':' + text(a.placeId);
}

/**
 * 完整动作序列去重键。legId 不进入键：同一组地点/方式/车辆的动作视为同一条
 * 序列，不因模板名或不同 legId 被当成两个方案。
 */
export function actionSequenceKey(actions: Action[]): string {
  const parts: string[] = [];
  for (const a of actions) {
    parts.push(actionKeyPart(a));
  }
  return parts.join('|');
}

function fail(
  index: number,
  type: ActionType,
  reason: string,
  snapshots: ActionStateSnapshot[],
  personPlaceId: string,
  vehicles: Map<string, string>
): SimulationResult {
  return {
    feasible: false,
    failureReason: '动作[' + index.toString() + '] ' + type + ': ' + reason,
    snapshots: snapshots,
    personFinalPlaceId: personPlaceId,
    vehicleFinalPlaceIds: copyVehicleMap(vehicles)
  };
}

export function simulatePlanActions(trip: TripContext, actions: Action[]): SimulationResult {
  // 不改写用户选择或最后确认的位置ID；同址引用在动作衔接、取停车和终态上视为已到达。
  const places = new PlaceIndex(collectTripPlaces(trip));
  let personPlaceId = trip.origin.placeId;
  const vehicles: Map<string, string> = new Map();
  for (const v of trip.vehicles) {
    vehicles.set(v.vehicleId, v.currentPlaceId);
  }
  const snapshots: ActionStateSnapshot[] = [];

  for (let i = 0; i < actions.length; i++) {
    const a = actions[i];
    if (a.type === 'walk' || a.type === 'transit') {
      const from = a.fromPlaceId;
      const to = a.toPlaceId;
      if (from === undefined || to === undefined) {
        return fail(i, a.type, '缺少 from/to', snapshots, personPlaceId, vehicles);
      }
      if (!places.sameLocation(personPlaceId, from)) {
        return fail(i, a.type, '人不在起点 ' + from + '，当前 ' + personPlaceId, snapshots, personPlaceId, vehicles);
      }
      personPlaceId = to;
    } else if (a.type === 'drive' || a.type === 'ebike') {
      const vehicleId = a.vehicleId;
      const from = a.fromPlaceId;
      const to = a.toPlaceId;
      if (vehicleId === undefined || from === undefined || to === undefined) {
        return fail(i, a.type, '缺少 vehicleId/from/to', snapshots, personPlaceId, vehicles);
      }
      const at = vehicles.get(vehicleId);
      if (at === undefined) {
        return fail(i, a.type, '车辆不存在 ' + vehicleId, snapshots, personPlaceId, vehicles);
      }
      if (!places.sameLocation(personPlaceId, from)) {
        return fail(i, a.type, '人不在起点 ' + from + '，当前 ' + personPlaceId, snapshots, personPlaceId, vehicles);
      }
      if (!places.sameLocation(at, from)) {
        return fail(i, a.type, '车辆不在起点 ' + from + '，当前 ' + at, snapshots, personPlaceId, vehicles);
      }
      personPlaceId = to;
      vehicles.set(vehicleId, to);
    } else if (a.type === 'pickup') {
      const vehicleId = a.vehicleId;
      const placeId = a.placeId;
      if (vehicleId === undefined || placeId === undefined) {
        return fail(i, a.type, '缺少 vehicleId/placeId', snapshots, personPlaceId, vehicles);
      }
      const at = vehicles.get(vehicleId);
      if (at === undefined) {
        return fail(i, a.type, '车辆不存在 ' + vehicleId, snapshots, personPlaceId, vehicles);
      }
      if (!places.sameLocation(personPlaceId, placeId)) {
        return fail(i, a.type, '人不在取车点 ' + placeId, snapshots, personPlaceId, vehicles);
      }
      if (!places.sameLocation(at, placeId)) {
        return fail(i, a.type, '车辆不在取车点 ' + placeId, snapshots, personPlaceId, vehicles);
      }
    } else if (a.type === 'park') {
      const vehicleId = a.vehicleId;
      const placeId = a.placeId;
      if (vehicleId === undefined || placeId === undefined) {
        return fail(i, a.type, '缺少 vehicleId/placeId', snapshots, personPlaceId, vehicles);
      }
      const at = vehicles.get(vehicleId);
      if (at === undefined) {
        return fail(i, a.type, '车辆不存在 ' + vehicleId, snapshots, personPlaceId, vehicles);
      }
      if (!places.sameLocation(personPlaceId, placeId)) {
        return fail(i, a.type, '人不在停车点 ' + placeId, snapshots, personPlaceId, vehicles);
      }
      if (!places.sameLocation(at, placeId)) {
        return fail(i, a.type, '车辆不在停车点 ' + placeId, snapshots, personPlaceId, vehicles);
      }
    } else if (a.type === 'errand') {
      const placeId = a.placeId;
      if (placeId === undefined) {
        return fail(i, a.type, '缺少 placeId', snapshots, personPlaceId, vehicles);
      }
      if (placeId !== trip.errand.placeId) {
        return fail(i, a.type, '办事点不是本次 D', snapshots, personPlaceId, vehicles);
      }
      if (!places.sameLocation(personPlaceId, placeId)) {
        return fail(i, a.type, '人不在办事点 ' + placeId, snapshots, personPlaceId, vehicles);
      }
    } else {
      return fail(i, a.type, '未知动作类型', snapshots, personPlaceId, vehicles);
    }

    snapshots.push({
      actionIndex: i,
      personPlaceId: personPlaceId,
      vehiclesAt: copyVehicleMap(vehicles)
    });
  }

  if (!places.sameLocation(personPlaceId, trip.personGoal.placeId)) {
    return {
      feasible: false,
      failureReason: '终态人不在个人终点 ' + trip.personGoal.placeId + '，当前 ' + personPlaceId,
      snapshots: snapshots,
      personFinalPlaceId: personPlaceId,
      vehicleFinalPlaceIds: copyVehicleMap(vehicles)
    };
  }

  for (const v of trip.vehicles) {
    const at = vehicles.get(v.vehicleId);
    if (at === undefined || !places.sameLocation(at, v.goalPlaceId)) {
      return {
        feasible: false,
        failureReason: '终态车辆 ' + v.vehicleId + ' 未到归处 ' + v.goalPlaceId +
          '，当前 ' + (at === undefined ? '缺失' : at),
        snapshots: snapshots,
        personFinalPlaceId: personPlaceId,
        vehicleFinalPlaceIds: copyVehicleMap(vehicles)
      };
    }
  }

  return {
    feasible: true,
    failureReason: '',
    snapshots: snapshots,
    personFinalPlaceId: personPlaceId,
    vehicleFinalPlaceIds: copyVehicleMap(vehicles)
  };
}
