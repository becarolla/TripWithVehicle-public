/**
 * 应用层契约（API-SPEC §3 中不属于领域模型的部分）。
 *
 * 领域目录 CORE 只提供 Coord/Place/Vehicle/TripContext/Plan/PlanSet 等纯规划类型；
 * 档案、草稿、进度、交接这些应用与持久化合约在这里定义，避免改动 domain/。
 */

import { Action, AppError, Place, Plan, PlanSet, ProviderId, ResultError, TripContext, Vehicle, VehicleKind } from '../domain/Models';

export type GoalKind = 'home' | 'work' | 'custom';
export type OriginKind = 'current' | 'saved' | 'custom';

// The existing goalPlaceId is the only parking preference that survives a
// trip. Actual positions, participation and temporary goals belong to Vehicle.
export interface VehicleDefault {
  vehicleId: string;
  kind: VehicleKind;
  goalPlaceId: string;
}

export function vehicleForTrip(v: VehicleDefault): Vehicle {
  return { vehicleId: v.vehicleId, kind: v.kind, currentPlaceId: v.goalPlaceId,
    goalPlaceId: v.goalPlaceId, usableThisTrip: true };
}

export interface Profile {
  profileId: string;
  homePlaceId?: string;
  workPlaceId?: string;
  vehicles: VehicleDefault[];
  knownParkingPlaceIds: string[];
  updatedAtSec: number;
}

export interface PrepareTripInput {
  errand: Place;
  goalKind: GoalKind;
  goalPlace?: Place;
  originKind: OriginKind;
  originPlace?: Place;
  /** 本次已编辑的车辆列表（仅草稿态）；缺省时按档案重建。 */
  vehicles?: Vehicle[];
  /** 同一次未确认草稿的 id，用于原地更新而不是每次新建。 */
  existingDraftId?: string;
}

export interface TripDraftEdits {
  originPlaceId?: string;
  personGoalPlaceId?: string;
  primaryVehicleId?: string;
  vehicles?: Vehicle[];
  departureTimeSec?: number;
  returnDepartureTimeSec?: number;
}

export interface TripDraft {
  draftId: string;
  originPlaceId?: string;
  errandPlaceId?: string;
  personGoalPlaceId?: string;
  personGoalKind?: GoalKind;
  departureTimeSec?: number;
  returnDepartureTimeSec?: number;
  primaryVehicleId?: string;
  vehicles: Vehicle[];
  confirmed: boolean;
  sessionId?: string;
  providerId?: ProviderId;
}

export interface StepProgress {
  stepIndex: number;
  fromActionIndex: number;
  toActionIndex: number;
  kind: 'walk' | 'transit' | 'drive' | 'ebike' | 'errand';
  done: boolean;
}

/** 一个执行步可附带停车事件，导航始终使用其中的移动动作。 */
export function actionForStep(plan: Plan, step: StepProgress): Action | undefined {
  for (let i = step.fromActionIndex; i <= step.toActionIndex; i++) {
    const action = plan.actions[i];
    if (action !== undefined && action.type === step.kind) {
      return action;
    }
  }
  return undefined;
}

export interface Progress {
  tripId: string;
  planId?: string;
  stepIndex: number;
  steps: StepProgress[];
  personAtPlaceId: string;
  vehiclesAt: Record<string, string>;
  state: 'running' | 'completed' | 'abandoned';
  startedAtSec: number;
  updatedAtSec: number;
  lastEvent: 'started' | 'stepOpened' | 'stepCompleted' | 'abandoned';
}

export interface ActiveTrip {
  trip: TripContext;
  plans: PlanSet;
  progress: Progress;
}

export interface NavigationHandoff {
  stepIndex: number;
  mode: 'walk' | 'transit' | 'drive' | 'ebike';
  method: 'uri' | 'system' | 'manualText';
  originLabel: string;
  destinationLabel: string;
  copyText: string;
  canOpenExternalMap: boolean;
  note?: string;
}

export interface TripEvent {
  tripId: string;
  atSec: number;
  kind: 'started' | 'stepOpened' | 'stepCompleted' | 'abandoned';
  stepIndex: number;
}

/** ArkTS 对 Result 的否定分支不做类型收窄，统一从领域层的 ResultError 取错误。 */
export function errorOf(result: Object): AppError {
  return (result as ResultError).error;
}

/** 档案摘要里展示的车辆种类文本。 */
export function vehicleKindLabel(kind: VehicleKind): string {
  return kind === 'car' ? '汽车' : '电瓶车';
}
