/**
 * 系统定位（WGS-84）：新行程起点和用户主动定位分别取一次前台位置。
 */

import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { geoLocationManager } from '@kit.LocationKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { promptAction } from '@kit.ArkUI';
import { locationChoice, privacyEpoch, setLocationChoice, withOnlineAccess } from '../application/PrivacyGate';
import { inForeground } from '../storage/RetentionClock';
import { AppError, Coord } from '../domain/Models';

const LOCATION_PERMISSIONS: Permissions[] = [
  'ohos.permission.APPROXIMATELY_LOCATION',
  'ohos.permission.LOCATION'
];

// Product checks for a single foreground fix, independent of route endpoint matching.
const MAX_FIX_AGE_MS = 60_000;
const MAX_FIX_ACCURACY_M = 100;

export class SystemLocation {
  private static async requestPermission(context: common.UIAbilityContext, automaticOrigin: boolean,
    check: () => void): Promise<void> {
    const epoch = privacyEpoch();
    const saved = await locationChoice();
    check();
    if (saved === 'declined' && automaticOrigin) {
      throw new AppError('E_PERMISSION_DENIED', '已跳过自动定位。', false);
    }
    if (saved !== 'accepted') {
      const choice = await withOnlineAccess(() => promptAction.showDialog({
        title: '允许使用精确位置？',
        message: '新建行程时自动定位一次，填写你的起点。主动选用当前位置或标记车位时也会单次定位。精确位置可反映行踪，会发给华为地图转换坐标、查附近地名或站口，查站口可能附站名。选择会保存在本机，可手动选点、关闭系统位置权限或撤回联网同意。',
        buttons: [{ text: '不用定位', color: '#075E58' }, { text: '允许定位', color: '#075E58' }]
      }));
      check();
      await setLocationChoice(choice.index === 1, epoch);
      if (choice.index !== 1) {
        throw new AppError('E_PERMISSION_DENIED', '已跳过定位，可以手动选择地点或填写站口', false);
      }
      check();
    }
    const atManager = abilityAccessCtrl.createAtManager();
    const granted = (): boolean => LOCATION_PERMISSIONS.every((p: Permissions) =>
      atManager.getSelfPermissionStatus(p) === abilityAccessCtrl.PermissionStatus.GRANTED);
    if (granted()) return;
    // The OS keeps a one-time grant valid during use. An expired grant returns
    // to asking. On a first request, accurate location alone can report INVALID.
    const approximate = atManager.getSelfPermissionStatus('ohos.permission.APPROXIMATELY_LOCATION');
    if (approximate === abilityAccessCtrl.PermissionStatus.NOT_DETERMINED ||
      (approximate === abilityAccessCtrl.PermissionStatus.GRANTED &&
      atManager.getSelfPermissionStatus('ohos.permission.LOCATION') === abilityAccessCtrl.PermissionStatus.NOT_DETERMINED)) {
      await withOnlineAccess(() => {
        check();
        return atManager.requestPermissionsFromUser(context, LOCATION_PERMISSIONS);
      });
    }
    if (!granted()) {
      throw new AppError('E_PERMISSION_DENIED', '未获得精确位置权限，可在系统设置中开启或手动搜索地点。', false);
    }
  }

  /** 单次定位；返回 WGS-84 坐标，不做坐标系改写。 */
  static async getCurrentLocation(context: common.UIAbilityContext, automaticOrigin: boolean = false,
    validate?: () => void): Promise<Coord> {
    const epoch = privacyEpoch();
    const check = (): void => {
      if (privacyEpoch() !== epoch || !inForeground()) throw new Error('定位已取消。');
      validate?.();
    };
    await withOnlineAccess(() => SystemLocation.requestPermission(context, automaticOrigin, check));
    check();
    let location: geoLocationManager.Location;
    try {
      location = await withOnlineAccess(() => {
        check();
        return geoLocationManager.getCurrentLocation({
          priority: geoLocationManager.LocationRequestPriority.FIRST_FIX,
          scenario: geoLocationManager.LocationRequestScenario.UNSET,
          maxAccuracy: MAX_FIX_ACCURACY_M,
          timeoutMs: 5000
        });
      });
    } catch (error) {
      const err = error as BusinessError;
      throw SystemLocation.mapError(err);
    }
    check();
    const age = Date.now() - location.timeStamp;
    if (!Number.isSafeInteger(location.timeStamp) || age < 0 || age > MAX_FIX_AGE_MS) {
      throw new AppError('E_PROVIDER_UNAVAILABLE', '定位时间过早或无法核对，请重新定位或手动选点。', true);
    }
    if (!Number.isFinite(location.accuracy) || location.accuracy <= 0 || location.accuracy > MAX_FIX_ACCURACY_M ||
      !Number.isFinite(location.latitude) || Math.abs(location.latitude) > 90 ||
      !Number.isFinite(location.longitude) || Math.abs(location.longitude) > 180) {
      throw new AppError('E_PROVIDER_UNAVAILABLE', '这次位置不够可靠，请重新定位或手动选点。', true);
    }
    return { lat: location.latitude, lng: location.longitude, system: 'WGS84',
      capturedAtMs: location.timeStamp, accuracyM: location.accuracy };
  }

  private static mapError(err: BusinessError): AppError {
    if (err.code === 201) {
      return new AppError('E_PERMISSION_DENIED', '未获得位置权限，可手动搜索地点继续', false);
    }
    if (err.code === 3301100) {
      return new AppError('E_PROVIDER_UNAVAILABLE', '系统位置开关未打开，请打开定位或手动搜索地点', true);
    }
    if (err.code === 3301000) {
      return new AppError('E_PROVIDER_UNAVAILABLE', '系统定位服务暂不可用，可手动搜索地点继续', true);
    }
    return new AppError('E_PROVIDER_UNAVAILABLE', '本次定位未完成，请核对授权后重试或手动选点。', true);
  }
}
