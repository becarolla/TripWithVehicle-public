/**
 * 自审用极小数据夹具（TEST ONLY）。
 *
 * - 不属于产品运行路径，不从 domain/index.ets 导出，不默认注入任何页面；
 * - 只提供地点/车辆/快照数据，不包含假 MapPort、假 RouteLeg 或模拟联网返回值；
 * - 真实路线与时段需由集成任务用实际 Adapter 验证，本文件不做路线核对或节时试验。
 *
 * 三个正常例：
 * A 汽车直达：家 → P_D → 步行 D → 办事 → 步行 P_D → 取车 → 回家；
 * B 学校双车：汽车归家、电瓶车归校，D 与学校不同，CAR_BIKE 由学校电瓶车发现；
 * C 单电瓶车：先停归处学校，办完到个人终点 E，不额外取车（CONNECT 代表）。
 */

import {
  EventBufferConfig,
  ParkingConfirmation,
  Place,
  PlaceRole,
  TripContext,
  Vehicle
} from './Models';

const TEST_ONLY_NOTE = 'TEST FIXTURE ONLY';

function makePlace(
  placeId: string,
  label: string,
  lat: number,
  lng: number,
  roles: PlaceRole[],
  origin: 'user' | 'provider'
): Place {
  return {
    placeId: placeId,
    label: label,
    coord: { lat: lat, lng: lng, system: 'GCJ02' },
    roles: roles,
    origin: origin, source: origin === 'provider' ? 'map' : 'manual', acquiredAtMs: Date.now()
  };
}

function makeVehicle(
  vehicleId: string,
  kind: 'car' | 'ebike',
  currentPlaceId: string,
  goalPlaceId: string
): Vehicle {
  return {
    vehicleId: vehicleId,
    kind: kind,
    currentPlaceId: currentPlaceId,
    goalPlaceId: goalPlaceId,
    usableThisTrip: true
  };
}

function confirmation(vehicleId: string, placeId: string): ParkingConfirmation {
  return { vehicleId: vehicleId, placeId: placeId, confirmedAtSec: 1764000000 };
}

/**
 * A：只有汽车。DIRECT 必须包含“办事后从 D 走回 P_D 取车再回家”，
 * 预期 modeChanges=0、postErrandRetrievals=1。
 */
export function normalCaseCarDirect(): TripContext {
  const home = makePlace('p-home', '家', 31.20, 121.40, ['home'], 'user');
  const errand = makePlace('p-d', 'XX办事楼', 31.23, 121.47, ['errand'], 'provider');
  const parking = makePlace('p-pd', 'XX停车场', 31.231, 121.469, ['parking'], 'provider');
  const car = makeVehicle('v-car', 'car', 'p-home', 'p-home');

  return {
    tripId: 't-normal-car',
    sessionId: 's-normal-car',
    providerId: 'huaweimapkit',
    origin: home,
    errand: errand,
    personGoal: home,
    vehicles: [car],
    primaryVehicleId: 'v-car',
    departureTimeSec: 1764003600,
    parkingConfirmations: [confirmation('v-car', 'p-pd')],
    places: [home, errand, parking],
    knownParkingPlaceIds: []
  };
}

/**
 * B：学校双车。汽车 current/goal=家，电瓶车 current/goal=学校；
 * D 与学校不同。DIRECT 汽车直达；CAR_BIKE 汽车停学校停车场、步行到学校取
 * 电瓶车、骑到 D 停车、办事后电瓶车归校、步行取汽车、汽车归家。
 * 本夹具把电瓶车 D 停车点取为 D 本身（与 API-SPEC 例 1 的 park@p-d 一致），
 * 因此 CAR_BIKE modeChanges=2、postErrandRetrievals=1（只回学校停车场取汽车）。
 */
export function normalCaseSchoolTwoVehicles(): TripContext {
  const home = makePlace('p-home', '家', 31.20, 121.40, ['home'], 'user');
  const errand = makePlace('p-d', 'XX办事楼', 31.23, 121.47, ['errand'], 'provider');
  const parkingNearD = makePlace('p-pd', 'XX停车场', 31.231, 121.469, ['parking'], 'provider');
  const school = makePlace(
    'p-school', '学校', 31.24, 121.45, ['vehicleHome', 'vehicleAccess'], 'user'
  );
  const schoolParking = makePlace(
    'p-sch-park', '学校停车场', 31.2402, 121.4502, ['parking'], 'provider'
  );
  const car = makeVehicle('v-car', 'car', 'p-home', 'p-home');
  const ebike = makeVehicle('v-ebike', 'ebike', 'p-school', 'p-school');

  return {
    tripId: 't-normal-school',
    sessionId: 's-normal-school',
    providerId: 'huaweimapkit',
    origin: home,
    errand: errand,
    personGoal: home,
    vehicles: [car, ebike],
    primaryVehicleId: 'v-car',
    departureTimeSec: 1764003600,
    parkingConfirmations: [
      confirmation('v-car', 'p-pd'),
      confirmation('v-ebike', 'p-d')
    ],
    places: [home, errand, parkingNearD, school, schoolParking],
    knownParkingPlaceIds: ['p-sch-park']
  };
}

/**
 * C：单电瓶车，先停归处学校。本夹具的 P_D 是 D 附近的非机动车停放点，
 * 因此 DIRECT 回程会从 D 接驳到 P_D 并取车，postErrandRetrievals=1；
 * CONNECT 先骑到学校（归处）停放，再公交/步行到 D，办完直接去 E，收尾跳过
 * 已归位电瓶车，postErrandRetrievals=0。
 * 按 §4.2 车辆换用折叠，单电瓶车 modeChanges=0（API-SPEC 例 2 文字中的 1
 * 与 §4.2 冲突，此处以 §4.2 与产品固定算法为准）。
 */
export function normalCaseSingleEbike(): TripContext {
  const home = makePlace('p-home', '家', 31.20, 121.40, ['home'], 'user');
  const errand = makePlace('p-d', 'XX办事楼', 31.23, 121.47, ['errand'], 'provider');
  const ebikeParking = makePlace(
    'p-park-ebike', 'XX非机动车停放点', 31.232, 121.468,
    ['parking', 'vehicleAccess'], 'provider'
  );
  const school = makePlace(
    'p-school', '学校', 31.24, 121.45, ['vehicleHome', 'vehicleAccess'], 'user'
  );
  const personGoal = makePlace('p-e', '个人终点', 31.22, 121.42, ['personGoal'], 'user');
  const ebike = makeVehicle('v-ebike', 'ebike', 'p-home', 'p-school');

  return {
    tripId: 't-normal-single-ebike',
    sessionId: 's-normal-single-ebike',
    providerId: 'huaweimapkit',
    origin: home,
    errand: errand,
    personGoal: personGoal,
    vehicles: [ebike],
    primaryVehicleId: 'v-ebike',
    departureTimeSec: 1764003600,
    parkingConfirmations: [confirmation('v-ebike', 'p-park-ebike')],
    places: [home, errand, ebikeParking, school, personGoal],
    knownParkingPlaceIds: []
  };
}

/**
 * 可选的测试事件缓冲。仅用于让集成自审能看到 totalDurationSec 已知/未知两种
 * 路径；产品默认不注入。sourceNote 带 TEST 标记，避免被当成产品口径。
 */
export function testOnlyEventBuffer(): EventBufferConfig {
  return { pickupSec: 60, parkSec: 30, sourceNote: TEST_ONLY_NOTE };
}
