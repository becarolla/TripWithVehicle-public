/**
 * 外部地图交接（M6）。新规划只用华为，驾车/步行统一走官方 petalMaps：
 *
 * - 驾车、步行：调 petalMaps.openMapRoutePlan（system），带当前动作的起终点
 *   （GCJ-02）与明确的 DRIVING/WALKING 枚举；成功后直接返回，失败即文本交接。
 *   没有腾讯 URI 后备（新规划已不使用腾讯）。这只是交接，不改变 Plan.providerId
 *   / Leg 来源，也不重新算路。
 * - 公交：统一文本交接并打开地图，兼容 API 20（petalMaps 的 TRANSIT 自 6.0.1(21)）。
 * - 电瓶车：仅带新估算标记的 leg（官方自行车路线 + 本应用 ×0.6）用
 *   petalMaps.openMapRoutePlan + VehicleType.CYCLING 打开自行车路线；旧腾讯 ebike
 *   leg 仍按原来的电动车文本交接。花瓣页面仍是自行车界面，不称原生电动车导航。
 *
 * 交接失败时不假装成功：返回 manualText 与说明，界面据此提示复制文字。
 * 交接本身不推进步骤。
 */

import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { petalMaps } from '@kit.MapKit';
import { checkOnlineSession, privacyEpoch, requireOnline } from '../application/PrivacyGate';
import { inForeground } from '../storage/RetentionClock';
import { Action, Place, Plan, ProviderId, TripContext, legEstimateFor } from '../domain/Models';
import { actionForStep, NavigationHandoff, StepProgress } from '../application/Contracts';

export class ExternalNavigation {
  private static resolvePlace(trip: TripContext, placeId: string): Place | undefined {
    if (trip.origin.placeId === placeId) {
      return trip.origin;
    }
    if (trip.errand.placeId === placeId) {
      return trip.errand;
    }
    if (trip.personGoal.placeId === placeId) {
      return trip.personGoal;
    }
    const places = trip.places;
    if (places !== undefined) {
      for (const p of places) {
        if (p.placeId === placeId) {
          return p;
        }
      }
    }
    return undefined;
  }

  private static anchorAction(plan: Plan, step: StepProgress): Action | undefined {
    return actionForStep(plan, step);
  }

  static async handoff(
    context: common.UIAbilityContext,
    trip: TripContext,
    plan: Plan,
    step: StepProgress,
    checkHandoff?: () => void
  ): Promise<NavigationHandoff> {
    const action = ExternalNavigation.anchorAction(plan, step);
    const mode = step.kind;
    if (mode === 'errand') {
      throw new Error('办事步没有外部地图交接');
    }
    const consent = privacyEpoch();
    await requireOnline();
    // Last asynchronous boundary before any of the Petal Maps handoff methods.
    checkOnlineSession(consent);
    if (!inForeground()) throw new Error('请返回行程页后重新打开地图。');
    checkHandoff?.();
    const fromId = action === undefined ? undefined : action.fromPlaceId;
    const toId = action === undefined ? undefined : action.toPlaceId;
    const origin = fromId === undefined ? undefined : ExternalNavigation.resolvePlace(trip, fromId);
    const destination = toId === undefined ? undefined : ExternalNavigation.resolvePlace(trip, toId);
    const originLabel = origin === undefined ? '起点' : origin.label;
    const destinationLabel = destination === undefined ? '终点' : destination.label;
    const modeLabel = mode === 'drive' ? '驾车' : mode === 'walk' ? '步行' : mode === 'transit' ? '公交' : '电动车';
    const handoff: NavigationHandoff = {
      stepIndex: step.stepIndex,
      mode: mode,
      method: 'manualText',
      originLabel: originLabel,
      destinationLabel: destinationLabel,
      copyText: originLabel + ' → ' + destinationLabel + '，' + modeLabel,
      canOpenExternalMap: false
    };

    if (mode === 'ebike') {
      const estimated = legEstimateFor(plan, action === undefined ? undefined : action.legId) !== undefined;
      if (estimated) {
        // 新估算段：走官方自行车路线。0.6 只在本应用内部计算，外部 App 的时长不被改写。
        handoff.copyText = originLabel + ' → ' + destinationLabel + '，按自行车路线估算，电瓶车时长×0.6';
        handoff.note = '打开自行车路线（按自行车路线估算，电瓶车时长×0.6）';
        if (origin === undefined || destination === undefined || origin.coord === null ||
          destination.coord === null || origin.coord.system !== 'GCJ02' ||
          destination.coord.system !== 'GCJ02') {
          handoff.note = '缺少 GCJ-02 起终点，请复制下面的文字';
          return handoff;
        }
        try {
          await petalMaps.openMapRoutePlan(context, {
            originPosition: { latitude: origin.coord.lat, longitude: origin.coord.lng },
            originName: origin.label,
            destinationPosition: { latitude: destination.coord.lat, longitude: destination.coord.lng },
            destinationName: destination.label,
            vehicleType: petalMaps.VehicleType.CYCLING
          });
          handoff.method = 'system';
          handoff.canOpenExternalMap = true;
          return handoff;
        } catch (error) {
          const err = error as BusinessError;
          const code = err.code === undefined ? 0 : err.code;
          handoff.method = 'manualText';
          handoff.canOpenExternalMap = false;
          handoff.note = '未能打开自行车路线（' + code.toString() + '），请复制文字在外部地图搜索';
          return handoff;
        }
      }
      // 旧腾讯电瓶车 leg（无估算标记）：保持原来的电动车文本交接，不标估算、不乘系数。
      handoff.note = '打开地图后请选择电动车并确认起终点；当前接口没有电动车型参数，不代为选择骑行';
      try {
        await petalMaps.openMapTextSearch(context, { destinationName: destinationLabel });
        handoff.canOpenExternalMap = true;
      } catch (error) {
        handoff.canOpenExternalMap = false;
        handoff.note = '未能打开地图应用，请复制下面的文字并自行选择电动车';
      }
      return handoff;
    }

    if (mode === 'transit') {
      // 公交统一文本交接：petalMaps 的 TRANSIT 枚举自 6.0.1(21) 起，20 基线不使用。
      handoff.note = '请在地图中确认公交路线和出发时间';
      try {
        await petalMaps.openMapTextSearch(context, { destinationName: destinationLabel });
        handoff.canOpenExternalMap = true;
      } catch (error) {
        handoff.note = '未能打开地图应用，请复制起终点后搜索公交路线';
      }
      return handoff;
    }

    // 驾车/步行：统一走官方 petalMaps.openMapRoutePlan（system）。
    // 新规划已不再使用腾讯，故没有 qqmap:// 后备；失败即文本交接。
    if (origin === undefined || destination === undefined || origin.coord === null ||
      destination.coord === null) {
      handoff.note = '缺少可用坐标，请复制文字在外部地图搜索';
      return handoff;
    }
    if (origin.coord.system !== 'GCJ02' || destination.coord.system !== 'GCJ02') {
      handoff.note = '起终点不是 GCJ-02，未打开外部路线规划，请复制文字搜索';
      return handoff;
    }
    try {
      await petalMaps.openMapRoutePlan(context, {
        originPosition: { latitude: origin.coord.lat, longitude: origin.coord.lng },
        originName: origin.label,
        destinationPosition: { latitude: destination.coord.lat, longitude: destination.coord.lng },
        destinationName: destination.label,
        vehicleType: mode === 'drive' ? petalMaps.VehicleType.DRIVING : petalMaps.VehicleType.WALKING
      });
      handoff.method = 'system';
      handoff.canOpenExternalMap = true;
      return handoff;
    } catch (error) {
      const err = error as BusinessError;
      const code = err.code === undefined ? 0 : err.code;
      handoff.method = 'manualText';
      handoff.canOpenExternalMap = false;
      handoff.note = '未能调起花瓣地图（' + code.toString() + '），请复制文字在外部地图搜索';
      return handoff;
    }
  }

  /** 供界面判断：当前会话是否对该方式提供实际可用的交接方式。 */
  static isSupported(providerId: ProviderId, mode: 'walk' | 'transit' | 'drive' | 'ebike'): boolean {
    if (mode === 'ebike') {
      return true;
    }
    if (mode === 'transit') {
      return false;
    }
    return providerId === 'huaweimapkit' || providerId === 'tencent';
  }
}
