import { canPlanParking, CandidateSet, JourneyInput, JourneyPlan, Point, Quantity, Totals, VehicleKind } from './contracts';
import { add, maxKnown, samePlace } from './location';
import { coversRouteEndpoint } from './RouteEndpoints';
import { quantity, register, validQuote } from './RouteIntegrity';

export interface JourneyAudit { passed: boolean; reasons: string[] }
export interface ExecutionVehicleAnchor { id: string; kind: VehicleKind; reference?: Point; goal?: Point }
export interface ExecutionAnchors {
  errand?: Point;
  personGoal?: Point;
  vehicles?: ExecutionVehicleAnchor[];
}

/** Independent business replay before a computed plan can be exposed to the application. */
export function auditJourney(input: JourneyInput, candidates: CandidateSet, plan: JourneyPlan): JourneyAudit {
  try { return replay(plan, { input, candidates }); }
  catch { return { passed: false, reasons: ['行程记录缺少必要资料'] }; }
}

/** Older executions retain neither the whole input nor the candidate set. Do not invent parking evidence. */
export function validExecutionPlan(plan: JourneyPlan, anchors: ExecutionAnchors): boolean {
  try { return plan.status === 'ready' && replay(plan, undefined, anchors).passed; }
  catch { return false; }
}

function replay(plan: JourneyPlan, context?: { input: JourneyInput; candidates: CandidateSet },
  anchors: ExecutionAnchors = {}): JourneyAudit {
  const reasons: string[] = [];
  const input = context?.input;
  const candidates = context?.candidates;
  const start = plan.initialState;
  const goal = input?.personGoal ?? anchors.personGoal;
  const errand = input?.errand ?? anchors.errand;
  const fail = (reason: string): JourneyAudit => ({ passed: false, reasons: [reason] });
  if (typeof plan.id !== 'string' || !plan.id || !Array.isArray(plan.actions) || !Array.isArray(plan.actionStates) ||
    !Array.isArray(plan.parkingClaims) || !Array.isArray(plan.timingNotes) ||
    !['return', 'outbound'].includes(start.phase)) return fail('行程缺少必要资料');
  const points = new Map<string, Point>();
  if (input && candidates) {
    for (const p of [...input.points, ...candidates.points, input.origin, input.errand, input.personGoal,
      ...input.knownParking.map(p => p.point), ...candidates.parking.map(p => p.point)]) {
      if (!register(points, p)) return fail('同一地点的坐标冲突或无效');
    }
  } else {
    if ((goal && !register(points, goal)) || (errand && !register(points, errand))) return fail('终点或办事点无效');
    for (const v of anchors.vehicles ?? []) {
      if ((v.reference && !register(points, v.reference)) || (v.goal && !register(points, v.goal))) return fail('车辆地点无效');
    }
  }
  const knownIds = new Set(points.keys());
  const known = (p: Point): boolean => (!input || knownIds.has(p.id)) && register(points, p);
  for (const action of plan.actions) {
    if (action.kind === 'travel') {
      const q = action.quote;
      if (!['walk', 'transit', 'ebike', 'drive'].includes(action.mode) || !known(q.from) || !known(q.to) ||
        !validQuote(q, points)) return fail('路线的地点、乘降站或数值不一致');
      if (action.estimate !== undefined && (action.mode !== 'ebike' || action.estimate.source !== 'cycling' ||
        action.estimate.factor !== 0.6 || action.estimate.rawDurationSec !== q.durationSec)) return fail('电瓶车估时依据不一致');
    } else if (!['pickup', 'park', 'errand'].includes(action.kind) || !known(action.at)) return fail('行程动作或地点无效');
  }
  const at = (a: string, b: string): boolean => {
    if (!input && a === b && !!a) return true;
    const pa = points.get(a), pb = points.get(b);
    return pa !== undefined && pb !== undefined && samePlace(pa, pb);
  };
  let person = input?.origin.id ?? start.personPointId;
  const kinds = new Map<string, VehicleKind>();
  const positions = new Map<string, string>();
  const goals = new Map<string, string>();
  if (input) {
    for (const v of input.vehicles) {
      kinds.set(v.id, v.kind);
      positions.set(v.id, v.currentPointId);
      goals.set(v.id, v.goalPointId);
    }
  } else {
    for (const [id, place] of Object.entries(start.vehiclePointIds)) positions.set(id, place);
    if (anchors.vehicles && anchors.vehicles.length !== positions.size) return fail('车辆数量与初始状态不符');
    for (const v of anchors.vehicles ?? []) {
      if (!positions.has(v.id) || kinds.has(v.id) || !['car', 'ebike'].includes(v.kind) ||
        (v.reference && positions.get(v.id) !== v.reference.id)) return fail('车辆初始位置不符');
      kinds.set(v.id, v.kind);
      if (v.goal) goals.set(v.id, v.goal.id);
    }
  }
  const matches = (ids: Record<string, string>): boolean => Object.keys(ids).length === positions.size &&
    [...positions].every(([id, position]) => !!id && typeof position === 'string' && !!position && ids[id] === position);
  let carrying: string | undefined;
  const initialPhase = input ? input.startPhase ?? 'outbound' : start.phase;
  let errands = 0;
  let transitInPhase = 0;
  let walkTail: Quantity = 0;
  let earliestSec: Quantity = input?.outboundDepartureSec ?? null;
  let uncertainClock = false;
  const expectedClaims = new Set<string>();
  const totals: Totals = { travelSec: 0, eventSec: 0, walkingM: 0, longestWalkM: 0,
    transitTransfers: 0, vehicleOperations: 0, cyclingM: 0, drivingM: 0 };
  if (typeof person !== 'string' || !person || start.personPointId !== person || start.phase !== initialPhase ||
    !matches(start.vehiclePointIds)) {
    reasons.push('初始人车状态与本次输入不一致');
  }
  for (let i = 0; i < plan.actions.length; i++) {
    const action = plan.actions[i];
    // Active V2 did not retain the original person pin when already within walking tolerance of a pickup or errand.
    const missingFirstPin = !input && i === 0 && !points.has(person);
    if (action.kind === 'pickup') {
      if (carrying !== undefined || (!missingFirstPin && !at(person, action.at.id)) ||
        positions.get(action.vehicleId) !== action.at.id || plan.actions[i + 1]?.kind !== 'travel') {
        reasons.push('取车时人、指定车辆和实际取车点没有相遇');
      }
      carrying = action.vehicleId;
      person = action.at.id;
      totals.vehicleOperations++;
      totals.eventSec = add(totals.eventSec, input?.pickupBufferSec ?? null);
      if (input?.pickupBufferSec === undefined) uncertainClock = true;
      else earliestSec = add(earliestSec, input.pickupBufferSec);
    } else if (action.kind === 'park') {
      if (carrying !== action.vehicleId || person !== action.at.id ||
        positions.get(action.vehicleId) !== action.at.id) reasons.push('停车动作与当前车辆位置不一致');
      if (candidates) {
        const permissions = candidates.parking.filter(p => p.point.id === action.at.id)
          .flatMap(p => p.permissions).filter(p => p.kind === kinds.get(action.vehicleId));
        if (permissions.length === 0) reasons.push('停车点没有该车型的候选依据');
        else if (!permissions.some(canPlanParking)) expectedClaims.add(action.vehicleId + ':' + action.at.id);
      }
      carrying = undefined;
      totals.vehicleOperations++;
      totals.eventSec = add(totals.eventSec, input?.parkBufferSec ?? null);
      if (input?.parkBufferSec === undefined) uncertainClock = true;
      else earliestSec = add(earliestSec, input.parkBufferSec);
    } else if (action.kind === 'errand') {
      if (carrying !== undefined || (!missingFirstPin && !at(person, action.at.id)) || (errand && action.at.id !== errand.id)) {
        reasons.push('办事动作没有在办事点且停好车辆后发生');
      }
      errands++;
      person = action.at.id;
      walkTail = 0;
      transitInPhase = 0;
      if (input?.returnDepartureSec === undefined) uncertainClock = true;
      else {
        if (earliestSec !== null && input.returnDepartureSec < earliestSec) {
          reasons.push('指定返程时刻早于最早能到达办事点的时刻');
        }
        earliestSec = input.returnDepartureSec;
        uncertainClock = false;
      }
    } else if (action.kind === 'travel') {
      const quote = action.quote;
      if (person !== quote.from.id) reasons.push('连续动作之间缺少实际移动路段');
      if (!quote.detailComplete || quote.sections.length === 0 ||
        !coversRouteEndpoint(quote, 'from', quote.from) ||
        !coversRouteEndpoint(quote, 'to', quote.to)) reasons.push('路线没有完整覆盖起终点');
      for (let j = 1; j < quote.sections.length; j++) {
        if (!samePlace(quote.sections[j - 1].to, quote.sections[j].from)) reasons.push('路线内部存在衔接缺口');
      }
      const privateMove = action.mode === 'ebike' || action.mode === 'drive';
      if (privateMove) {
        const vehicleId = action.vehicleId ?? '';
        const kind = action.mode === 'drive' ? 'car' : 'ebike';
        if (!kinds.has(vehicleId) && !input) kinds.set(vehicleId, kind);
        if (!vehicleId || carrying !== vehicleId || positions.get(vehicleId) !== quote.from.id ||
          kinds.get(vehicleId) !== kind || plan.actions[i + 1]?.kind !== 'park') reasons.push('私车移动未使用实际取到的同一辆车');
        if (action.vehicleId !== undefined) positions.set(action.vehicleId, quote.to.id);
        const rawMode = action.mode === 'ebike' ? 'cycling' : 'drive';
        if (quote.mode !== rawMode || quote.sections.some(s => s.mode !== rawMode)) reasons.push('私车路线方式不一致');
      } else if (carrying !== undefined || action.vehicleId !== undefined) {
        reasons.push('步行或公共交通不能隐式带走自有车辆');
      }
      if (action.mode === 'transit' && (quote.mode !== 'transit' || quote.includesAccessEgress !== true ||
        !quote.sections.some(s => s.mode === 'transit') || quote.sections.some(s =>
          s.mode !== 'walk' && s.mode !== 'transit'))) {
        reasons.push('公共交通缺少步行、站点或线路明细');
      }
      if (action.mode === 'walk' && (quote.mode !== 'walk' || quote.sections.some(s => s.mode !== 'walk'))) {
        reasons.push('步行路线包含其他移动方式');
      }
      const duration = quote.durationSec === null ? null : action.mode === 'ebike'
        ? Math.round(quote.durationSec * 0.6) : quote.durationSec;
      // Older saved plans have no marker. Verify the lower bound independently whenever
      // a new calculation claims it used one, including the return after the errand.
      if (input && action.earliestDepartureOnly && (!uncertainClock || earliestSec === null ||
        quote.departureTimeSec !== earliestSec || (action.mode !== 'transit' && action.mode !== 'drive'))) {
        reasons.push('查询采用的最早出发时刻与人车行程不一致');
      }
      if (duration === null) uncertainClock = true;
      else earliestSec = add(earliestSec, duration);
      if (duration !== action.durationSec) reasons.push('行进时长或电瓶车0.6估算发生重复计算');
      totals.travelSec = add(totals.travelSec, duration);
      totals.walkingM = add(totals.walkingM, quote.walkingM);
      for (const section of quote.sections) {
        if (section.mode === 'walk') {
          walkTail = add(walkTail, section.distanceM);
          totals.longestWalkM = maxKnown(totals.longestWalkM, walkTail);
        } else walkTail = 0;
      }
      if (action.mode === 'transit') {
        totals.transitTransfers = add(totals.transitTransfers, add(quote.transfers, transitInPhase > 0 ? 1 : 0));
        transitInPhase++;
      }
      if (action.mode === 'ebike') totals.cyclingM = add(totals.cyclingM, quote.distanceM);
      if (action.mode === 'drive') totals.drivingM = add(totals.drivingM, quote.distanceM);
      person = quote.to.id;
    }
    const state = plan.actionStates[i];
    if (!state || state.actionIndex !== i || state.personPointId !== person ||
      state.phase !== (errands > 0 ? 'return' : initialPhase) || !matches(state.vehiclePointIds)) {
      reasons.push('动作后的状态快照与独立重放不一致');
    }
  }
  if (errands !== (initialPhase === 'return' ? 0 : 1) || carrying !== undefined || (goal && !at(person, goal.id)) ||
    [...goals].some(([id, end]) => !at(positions.get(id) ?? '', end))) reasons.push('办事或人车终态未完成');
  if (plan.personFinalPointId !== person || !matches(plan.vehicleFinalPointIds)) reasons.push('最终状态输出不一致');
  const claims = new Set(plan.parkingClaims.map(c => c.vehicleId + ':' + c.point.id));
  if (plan.parkingClaims.some(c => !known(c.point) || kinds.get(c.vehicleId) !== c.kind) ||
    claims.size !== plan.parkingClaims.length || claims.size !== expectedClaims.size || [...claims].some(c => !expectedClaims.has(c)) ||
    plan.status !== (expectedClaims.size ? 'needsParkingConfirmation' : 'ready')) reasons.push('停车确认条件与实际停车不一致');
  for (const key of Object.keys(totals) as Array<keyof Totals>) {
    const actual = plan.totals[key], expected = totals[key];
    // Executions store the total buffer time but not the original pickup/parking settings.
    if (!quantity(actual) || ((input || key !== 'eventSec') &&
      (actual === null || expected === null ? actual !== expected : Math.abs(actual - expected) > 0.000001))) {
      reasons.push('全程指标不一致：' + key);
    }
  }
  if (plan.actionStates.length !== plan.actions.length) reasons.push('动作状态快照数量不一致');
  return { passed: reasons.length === 0, reasons: [...new Set(reasons)] };
}
