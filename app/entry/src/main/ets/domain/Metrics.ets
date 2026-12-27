/**
 * 指标聚合、比较与建议（M5）。
 *
 * 指标口径：
 * - travelDurationSec 只加地图行进 leg；任一必要 leg 时长未知则未知；
 * - walkingM 只计 walk 的步行距离与 transit 的 walkingM，不重复计父/子 leg；
 * - ebikeDistanceM 只计 ebike leg 的 distanceM；
 * - transitTransfers 使用供应商归一值，累加 transit leg；无 transit 时为 0；
 * - modeChanges 折叠同一车辆连续移动，忽略中间 walk/transit；
 * - postErrandRetrievals 只计办事后需要 walk/transit 接驳到车旁的 pickup；
 *   办事前停下的车在办事点同处再次取车也必须有 pickup 事件，但不计折返；
 * - totalDurationSec = travel + 取车/停车事件缓冲；0 事件时缓冲为 0；缺缓冲未知；
 * - unknown 不等于 0；未知字段不参与 Pareto 淘汰，也不当作改善。
 *
 * 比较不合成总分；基础方案始终保留；替代最多两个且取舍模式不同。
 */

import {
  Action,
  AppError,
  HubSuggestion,
  Known,
  MetricDiff,
  MetricField,
  Metrics,
  Plan,
  PlanReason,
  PlanSet,
  RouteLeg,
  TripContext,
  knownNumber,
  unknownNumber
} from './Models';

export interface MetricDescriptor {
  field: MetricField;
  unit: 's' | 'm' | 'count';
}

/**
 * 顺序即差异展示优先级：先看步行/换车/取车，再看公交、电瓶车与总时间。
 * 数组同时用于 allMetricsKnown 与 dominates，保证各字段都被覆盖。
 */
export const METRIC_DESCRIPTORS: MetricDescriptor[] = [
  { field: 'walkingM', unit: 'm' },
  { field: 'modeChanges', unit: 'count' },
  { field: 'postErrandRetrievals', unit: 'count' },
  { field: 'transitTransfers', unit: 'count' },
  { field: 'ebikeDistanceM', unit: 'm' },
  { field: 'travelDurationSec', unit: 's' },
  { field: 'totalDurationSec', unit: 's' }
];

const MAX_SORT_VALUE = 9007199254740991;
const MAX_ALTERNATIVES = 2;

interface EventCounts {
  pickups: number;
  parks: number;
}

export function metricValue(metrics: Metrics, field: MetricField): Known<number> {
  if (field === 'travelDurationSec') {
    return metrics.travelDurationSec;
  }
  if (field === 'totalDurationSec') {
    return metrics.totalDurationSec;
  }
  if (field === 'walkingM') {
    return metrics.walkingM;
  }
  if (field === 'ebikeDistanceM') {
    return metrics.ebikeDistanceM;
  }
  if (field === 'transitTransfers') {
    return metrics.transitTransfers;
  }
  if (field === 'modeChanges') {
    return metrics.modeChanges;
  }
  if (field === 'postErrandRetrievals') {
    return metrics.postErrandRetrievals;
  }
  return unknownNumber('未知指标字段');
}

function knownValue(k: Known<number>): number {
  if (k.state === 'known') {
    return k.value;
  }
  throw new AppError('E_INVALID_STATE', '内部指标应为已知: ' + k.reason, false);
}

function sortValue(k: Known<number>): number {
  if (k.state === 'known') {
    return k.value;
  }
  return MAX_SORT_VALUE;
}

function sumTravel(legs: RouteLeg[]): Known<number> {
  let sum = 0;
  for (const leg of legs) {
    if (leg.includedInParent) {
      continue;
    }
    const d = leg.durationSec;
    if (d === undefined || d.state === 'unknown') {
      return unknownNumber('有路段时长未知');
    }
    sum += d.value;
  }
  return knownNumber(sum);
}

function sumWalking(legs: RouteLeg[]): Known<number> {
  let sum = 0;
  let seen = false;
  for (const leg of legs) {
    if (leg.includedInParent) {
      continue;
    }
    if (leg.mode === 'walk') {
      seen = true;
      const w = leg.walkingM;
      if (w !== undefined && w.state === 'known') {
        sum += w.value;
        continue;
      }
      const d = leg.distanceM;
      if (d !== undefined && d.state === 'known') {
        sum += d.value;
        continue;
      }
      return unknownNumber('步行距离未知');
    }
    if (leg.mode === 'transit') {
      seen = true;
      // transit 的 walkingM 已包含其 WALKING 子段；子 leg 因 includedInParent
      // 被跳过，避免重复。
      const w = leg.walkingM;
      if (w !== undefined && w.state === 'known') {
        sum += w.value;
        continue;
      }
      return unknownNumber('公交步行距离未知');
    }
  }
  return knownNumber(seen ? sum : 0);
}

function sumEbike(legs: RouteLeg[]): Known<number> {
  let sum = 0;
  let seen = false;
  for (const leg of legs) {
    if (leg.includedInParent) {
      continue;
    }
    if (leg.mode === 'ebike') {
      seen = true;
      const d = leg.distanceM;
      if (d === undefined || d.state === 'unknown') {
        return unknownNumber('电瓶车距离未知');
      }
      sum += d.value;
    }
  }
  return knownNumber(seen ? sum : 0);
}

function sumTransfers(legs: RouteLeg[]): Known<number> {
  let sum = 0;
  let seen = false;
  for (const leg of legs) {
    if (leg.includedInParent) {
      continue;
    }
    if (leg.mode === 'transit') {
      seen = true;
      const t = leg.transfers;
      if (t === undefined || t.state === 'unknown') {
        return unknownNumber('公交换乘数未知');
      }
      sum += t.value;
    }
  }
  return knownNumber(seen ? sum : 0);
}

function modeChangeCount(actions: Action[]): number {
  const sequence: string[] = [];
  for (const a of actions) {
    if (a.type !== 'drive' && a.type !== 'ebike') {
      continue;
    }
    const v = a.vehicleId;
    if (v === undefined) {
      continue;
    }
    if (sequence.length === 0 || sequence[sequence.length - 1] !== v) {
      sequence.push(v);
    }
  }
  return sequence.length === 0 ? 0 : sequence.length - 1;
}

/**
 * 办事后“折返回取”次数：只统计办事后、且前一个动作是 walk/transit 到达该车
 * 位置的 pickup。办事前停下的车在办事点人车同处时也要有 pickup 事件，但
 * 同处直接取不属于折返回取，计 0。
 */
function postErrandRetrievalCount(actions: Action[]): number {
  let errandIndex = -1;
  for (let i = 0; i < actions.length; i++) {
    if (actions[i].type === 'errand') {
      errandIndex = i;
      break;
    }
  }
  if (errandIndex < 0) {
    return 0;
  }
  let count = 0;
  for (let i = errandIndex + 1; i < actions.length; i++) {
    const a = actions[i];
    if (a.type !== 'pickup' || a.placeId === undefined) {
      continue;
    }
    const prev = actions[i - 1];
    if ((prev.type === 'walk' || prev.type === 'transit') && prev.toPlaceId === a.placeId) {
      count++;
    }
  }
  return count;
}

function countEvents(actions: Action[]): EventCounts {
  let pickups = 0;
  let parks = 0;
  for (const a of actions) {
    if (a.type === 'pickup') {
      pickups++;
    } else if (a.type === 'park') {
      parks++;
    }
  }
  return { pickups: pickups, parks: parks };
}

function totalDuration(trip: TripContext, actions: Action[], travel: Known<number>): Known<number> {
  if (travel.state === 'unknown') {
    return unknownNumber('行进时间未知');
  }
  const events = countEvents(actions);
  const eventCount = events.pickups + events.parks;
  if (eventCount === 0) {
    return knownNumber(travel.value);
  }
  const buffer = trip.eventBuffer;
  if (buffer === undefined) {
    return unknownNumber('缺事件缓冲');
  }
  let bufferSec = 0;
  if (events.pickups > 0) {
    const pickupSec = buffer.pickupSec;
    if (pickupSec === undefined) {
      return unknownNumber('缺取车事件缓冲');
    }
    bufferSec += events.pickups * pickupSec;
  }
  if (events.parks > 0) {
    const parkSec = buffer.parkSec;
    if (parkSec === undefined) {
      return unknownNumber('缺停车事件缓冲');
    }
    bufferSec += events.parks * parkSec;
  }
  return knownNumber(travel.value + bufferSec);
}

export function aggregateMetrics(trip: TripContext, actions: Action[], legs: RouteLeg[]): Metrics {
  const travel = sumTravel(legs);
  return {
    travelDurationSec: travel,
    totalDurationSec: totalDuration(trip, actions, travel),
    walkingM: sumWalking(legs),
    ebikeDistanceM: sumEbike(legs),
    transitTransfers: sumTransfers(legs),
    modeChanges: knownNumber(modeChangeCount(actions)),
    postErrandRetrievals: knownNumber(postErrandRetrievalCount(actions))
  };
}

export function allMetricsKnown(metrics: Metrics): boolean {
  for (const d of METRIC_DESCRIPTORS) {
    const v = metricValue(metrics, d.field);
    if (v.state === 'unknown') {
      return false;
    }
  }
  return true;
}

/**
 * 同口径 Pareto 支配：所有字段已知且 a 每项不差、至少一项更好。
 * 任一未知即返回 false，绝不把未知当 0 淘汰候选。
 */
export function dominates(a: Metrics, b: Metrics): boolean {
  if (!allMetricsKnown(a) || !allMetricsKnown(b)) {
    return false;
  }
  let strict = false;
  for (const d of METRIC_DESCRIPTORS) {
    const av = knownValue(metricValue(a, d.field));
    const bv = knownValue(metricValue(b, d.field));
    if (av > bv) {
      return false;
    }
    if (av < bv) {
      strict = true;
    }
  }
  return strict;
}

export function diffsBetween(base: Metrics, candidate: Metrics): MetricDiff[] {
  const diffs: MetricDiff[] = [];
  for (const d of METRIC_DESCRIPTORS) {
    const b = metricValue(base, d.field);
    const c = metricValue(candidate, d.field);
    if (b.state === 'known' && c.state === 'known') {
      const delta = c.value - b.value;
      if (delta !== 0) {
        const diff: MetricDiff = {
          field: d.field,
          delta: delta,
          unit: d.unit,
          direction: delta < 0 ? 'better' : 'worse'
        };
        diffs.push(diff);
      }
    }
  }
  return diffs;
}

function formatSeconds(sec: number): string {
  const abs = Math.abs(sec);
  if (abs >= 60) {
    return Math.round(abs / 60).toString() + ' 分钟';
  }
  return Math.round(abs).toString() + ' 秒';
}

export function formatDiff(diff: MetricDiff): string {
  const better = diff.direction === 'better';
  const abs = Math.abs(diff.delta);
  if (diff.field === 'travelDurationSec') {
    return (better ? '快 ' : '慢 ') + formatSeconds(abs);
  }
  if (diff.field === 'totalDurationSec') {
    return '总时间' + (better ? '少 ' : '多 ') + formatSeconds(abs);
  }
  if (diff.field === 'walkingM') {
    return (better ? '少走 ' : '多走 ') + Math.round(abs).toString() + ' 米';
  }
  if (diff.field === 'ebikeDistanceM') {
    return '电瓶车' + (better ? '少骑 ' : '多骑 ') + Math.round(abs).toString() + ' 米';
  }
  if (diff.field === 'transitTransfers') {
    return (better ? '少 ' : '多 ') + Math.round(abs).toString() + ' 次公交换乘';
  }
  if (diff.field === 'modeChanges') {
    return (better ? '少 ' : '多 ') + Math.round(abs).toString() + ' 次换车';
  }
  return '办事后' + (better ? '少取 ' : '多取 ') + Math.round(abs).toString() + ' 次车';
}

function summaryFromDiffs(diffs: MetricDiff[]): string {
  const gains: string[] = [];
  const costs: string[] = [];
  for (const d of diffs) {
    if (d.direction === 'better') {
      gains.push(formatDiff(d));
    } else {
      costs.push(formatDiff(d));
    }
  }
  if (gains.length > 0 && costs.length > 0) {
    return gains.join('、') + '，但' + costs.join('、');
  }
  if (gains.length > 0) {
    return gains.join('、');
  }
  if (costs.length > 0) {
    return costs.join('、');
  }
  return '与基础方案无已知指标差异';
}

export function templatePriority(template: 'DIRECT' | 'CONNECT' | 'CAR_BIKE'): number {
  if (template === 'DIRECT') {
    return 0;
  }
  if (template === 'CONNECT') {
    return 1;
  }
  return 2;
}

export function compareMetricsQuality(a: Metrics, b: Metrics): number {
  const fields: MetricField[] = [
    'travelDurationSec',
    'totalDurationSec',
    'walkingM',
    'ebikeDistanceM',
    'transitTransfers',
    'modeChanges',
    'postErrandRetrievals'
  ];
  for (const field of fields) {
    const av = sortValue(metricValue(a, field));
    const bv = sortValue(metricValue(b, field));
    if (av !== bv) {
      return av < bv ? -1 : 1;
    }
  }
  return 0;
}

export function comparePlanQuality(a: Plan, b: Plan): number {
  const tp = templatePriority(a.template) - templatePriority(b.template);
  if (tp !== 0) {
    return tp;
  }
  const mq = compareMetricsQuality(a.metrics, b.metrics);
  if (mq !== 0) {
    return mq;
  }
  return a.actions.length - b.actions.length;
}

export function selectBasePlan(plans: Plan[]): Plan | undefined {
  if (plans.length === 0) {
    return undefined;
  }
  const copy = plans.slice();
  copy.sort(comparePlanQuality);
  return copy[0];
}

function hasDriveOrEbike(actions: Action[]): boolean {
  for (const a of actions) {
    if (a.type === 'drive' || a.type === 'ebike') {
      return true;
    }
  }
  return false;
}

export function reasonForBase(plan: Plan): PlanReason {
  const moves = hasDriveOrEbike(plan.actions);
  let summary = '基础方案';
  if (plan.template === 'DIRECT') {
    summary = moves ? '直达并返回取车' : '车辆已在停车点，步行办事';
  } else if (plan.template === 'CONNECT') {
    // 车辆已在归处时 CONNECT 可合法退化为纯步行/公交接驳，不能讲成“先送车”。
    summary = moves ? '先停归处再接驳办事' : '车辆已在归处，步行/公交接驳办事';
  } else {
    summary = moves ? '汽车换电瓶车' : '两车已在位，步行/公交接驳办事';
  }
  return { summary: summary, gains: [], costs: [], basis: 'metrics' };
}

export function reasonAgainstBase(base: Plan, candidate: Plan): PlanReason {
  const diffs = diffsBetween(base.metrics, candidate.metrics);
  const gains: string[] = [];
  const costs: string[] = [];
  for (const d of diffs) {
    if (d.direction === 'better') {
      gains.push(formatDiff(d));
    } else {
      costs.push(formatDiff(d));
    }
  }
  const allKnown = allMetricsKnown(base.metrics) && allMetricsKnown(candidate.metrics);
  let summary = '指标未全部已知，未算差异';
  if (diffs.length > 0) {
    if (gains.length > 0 && costs.length > 0) {
      summary = gains.join('、') + '，但' + costs.join('、');
    } else if (gains.length > 0) {
      summary = gains.join('、');
    } else {
      summary = costs.join('、');
    }
  } else if (allKnown) {
    summary = '与基础方案指标相同';
  }
  const basis: 'metrics' | 'none' = (diffs.length > 0 || allKnown) ? 'metrics' : 'none';
  return { summary: summary, gains: gains, costs: costs, basis: basis };
}

function isDominatedByAny(candidate: Plan, plans: Plan[]): boolean {
  for (const other of plans) {
    if (other.planId === candidate.planId) {
      continue;
    }
    if (dominates(other.metrics, candidate.metrics)) {
      return true;
    }
  }
  return false;
}

function tradeoffRank(base: Plan, candidate: Plan): number {
  const diffs = diffsBetween(base.metrics, candidate.metrics);
  let hasGain = false;
  let hasCost = false;
  for (const d of diffs) {
    if (d.direction === 'better') {
      hasGain = true;
    } else {
      hasCost = true;
    }
  }
  if (hasGain && hasCost) {
    return 0;
  }
  if (hasGain) {
    return 1;
  }
  if (hasCost) {
    return 2;
  }
  return 3;
}

function diffSignature(diffs: MetricDiff[]): string {
  const parts: string[] = [];
  for (const d of diffs) {
    parts.push(d.field + ':' + d.direction);
  }
  parts.sort();
  return parts.join('|');
}

export interface PlanExplanation {
  planId: string;
  template: string;
  durationSec: string;
  walkingM: string;
  ebikeM: string;
  knownGains: number;
  knownCosts: number;
  dominatedBy: string;
  reason: string;
}

function metricText(value: Known<number>): string {
  return value.state === 'known' ? Math.round(value.value).toString() : 'unknown';
}

/**
 * 只读诊断：逐个候选说明它为什么在/不在建议里。不改变任何选择或排序，
 * 仅用于调试构建的内部排查；输出字段均已脱敏（无坐标/无原始 message）。
 */
export function explainPlans(base: Plan, plans: Plan[], suggestions: HubSuggestion[]): PlanExplanation[] {
  const out: PlanExplanation[] = [];
  for (const plan of plans) {
    let reason = 'candidate';
    let dominatedBy = '';
    if (plan.planId === base.planId) {
      reason = 'base';
    } else if (!plan.feasible) {
      reason = 'infeasible';
    } else if (plan.template === 'DIRECT') {
      reason = 'directTemplate';
    } else if (plan.hubId === undefined) {
      reason = 'noHub';
    } else {
      for (const other of plans) {
        if (other.planId !== plan.planId && dominates(other.metrics, plan.metrics)) {
          dominatedBy = other.planId;
          break;
        }
      }
      if (dominatedBy.length > 0) {
        reason = 'dominated';
      } else {
        const diffs = diffsBetween(base.metrics, plan.metrics);
        let gains = 0;
        for (const d of diffs) {
          if (d.direction === 'better') {
            gains++;
          }
        }
        if (diffs.length === 0) {
          reason = 'noDiff';
        } else if (gains === 0) {
          reason = 'noKnownGain';
        } else {
          let suggested = false;
          for (const s of suggestions) {
            if (s.candidatePlanId === plan.planId) {
              suggested = true;
            }
          }
          reason = suggested ? 'suggested' : 'capOrDuplicate';
        }
      }
    }
    let gains = 0;
    let costs = 0;
    const diffs = diffsBetween(base.metrics, plan.metrics);
    for (const d of diffs) {
      if (d.direction === 'better') {
        gains++;
      } else {
        costs++;
      }
    }
    out.push({
      planId: plan.planId,
      template: plan.template,
      durationSec: metricText(plan.metrics.travelDurationSec),
      walkingM: metricText(plan.metrics.walkingM),
      ebikeM: metricText(plan.metrics.ebikeDistanceM),
      knownGains: gains,
      knownCosts: costs,
      dominatedBy: dominatedBy,
      reason: reason
    });
  }
  return out;
}

/**
 * 最多两个不同取舍代表。只有全字段已知时其它方案才可能被 Pareto 支配；
 * 未知字段方案保留，不被淘汰。基础方案始终由调用方保留。
 * 建议只从至少有一个已知收益的方案中选；纯已知代价方案仍留在 candidatePlans，
 * 不作为“代价代表”弹出。
 */
export function buildSuggestions(base: Plan, plans: Plan[], sessionId: string): HubSuggestion[] {
  const candidates: Plan[] = [];
  for (const p of plans) {
    if (p.planId === base.planId || !p.feasible) {
      continue;
    }
    if (p.template === 'DIRECT' || p.hubId === undefined) {
      continue;
    }
    if (isDominatedByAny(p, plans)) {
      continue;
    }
    const diffs = diffsBetween(base.metrics, p.metrics);
    if (diffs.length === 0) {
      continue;
    }
    let hasGain = false;
    for (const d of diffs) {
      if (d.direction === 'better') {
        hasGain = true;
        break;
      }
    }
    // 只描述已知代价、没有任何已知收益的方案不是可选择的“取舍代表”；
    // 它仍留在 candidatePlans，但不弹建议。未知字段不参与淘汰，也不冒充收益。
    if (!hasGain) {
      continue;
    }
    candidates.push(p);
  }

  candidates.sort((a: Plan, b: Plan) => {
    const ra = tradeoffRank(base, a);
    const rb = tradeoffRank(base, b);
    if (ra !== rb) {
      return ra - rb;
    }
    return comparePlanQuality(a, b);
  });

  const ranked: Plan[] = [];
  const representativeFields: MetricField[] = [
    'walkingM', 'modeChanges', 'transitTransfers', 'travelDurationSec',
    'postErrandRetrievals', 'ebikeDistanceM', 'totalDurationSec'
  ];
  for (const field of representativeFields) {
    const baseline = metricValue(base.metrics, field);
    if (baseline.state !== 'known') {
      continue;
    }
    let best: Plan | undefined = undefined;
    let bestValue = baseline.value;
    for (const candidate of candidates) {
      if (ranked.some((p: Plan) => p.planId === candidate.planId)) {
        continue;
      }
      const value = metricValue(candidate.metrics, field);
      if (value.state === 'known' && value.value < bestValue) {
        best = candidate;
        bestValue = value.value;
      }
    }
    if (best !== undefined) {
      ranked.push(best);
    }
  }
  for (const candidate of candidates) {
    if (!ranked.some((p: Plan) => p.planId === candidate.planId)) {
      ranked.push(candidate);
    }
  }

  const out: HubSuggestion[] = [];
  const usedSignatures: Map<string, boolean> = new Map();
  for (const p of ranked) {
    if (out.length >= MAX_ALTERNATIVES) {
      break;
    }
    const diffs = diffsBetween(base.metrics, p.metrics);
    const signature = diffSignature(diffs);
    if (usedSignatures.has(signature)) {
      continue;
    }
    let template: 'CONNECT' | 'CAR_BIKE' = 'CONNECT';
    if (p.template === 'CAR_BIKE') {
      template = 'CAR_BIKE';
    } else if (p.template !== 'CONNECT') {
      continue;
    }
    const hubId = p.hubId;
    if (hubId === undefined) {
      continue;
    }
    usedSignatures.set(signature, true);
    out.push({
      suggestionId: 'sug-' + sessionId + '-' + (out.length + 1).toString(),
      hubId: hubId,
      template: template,
      candidatePlanId: p.planId,
      diffs: diffs,
      summary: summaryFromDiffs(diffs),
      status: 'new'
    });
  }
  return out;
}

function findSuggestionIndex(planSet: PlanSet, suggestionId: string): number {
  for (let i = 0; i < planSet.suggestions.length; i++) {
    if (planSet.suggestions[i].suggestionId === suggestionId) {
      return i;
    }
  }
  return -1;
}

function findPlanById(plans: Plan[], planId: string): Plan | undefined {
  for (const p of plans) {
    if (p.planId === planId) {
      return p;
    }
  }
  return undefined;
}

function copySuggestion(s: HubSuggestion, status: 'new' | 'accepted' | 'dismissed'): HubSuggestion {
  return {
    suggestionId: s.suggestionId,
    hubId: s.hubId,
    template: s.template,
    candidatePlanId: s.candidatePlanId,
    diffs: s.diffs,
    summary: s.summary,
    status: status
  };
}

function copyPlanSet(planSet: PlanSet, visible: string[], suggestions: HubSuggestion[]): PlanSet {
  const next: PlanSet = {
    acquiredAtMs: planSet.acquiredAtMs, expiresAtMs: planSet.expiresAtMs,
    basePlanId: planSet.basePlanId,
    places: planSet.places,
    sessionId: planSet.sessionId,
    providerId: planSet.providerId,
    candidatePlans: planSet.candidatePlans,
    visiblePlanIds: visible,
    suggestions: suggestions,
    inputSignature: planSet.inputSignature,
    truncated: planSet.truncated,
    computedAtSec: planSet.computedAtSec
  };
  if (planSet.selectedPlanId !== undefined) {
    next.selectedPlanId = planSet.selectedPlanId;
  }
  if (planSet.parkingConfirmation !== undefined) {
    next.parkingConfirmation = planSet.parkingConfirmation;
  }
  if (planSet.estimatePolicyVersion !== undefined) {
    next.estimatePolicyVersion = planSet.estimatePolicyVersion;
  }
  return next;
}

function visibleAlternativeCount(planSet: PlanSet): number {
  let count = 0;
  for (const id of planSet.visiblePlanIds) {
    if (id !== planSet.basePlanId) {
      count++;
    }
  }
  return count;
}

/**
 * 加入建议只并入可见比较集，不重新查询、不重算候选方案。
 */
export function acceptSuggestion(planSet: PlanSet, suggestionId: string): PlanSet {
  const idx = findSuggestionIndex(planSet, suggestionId);
  if (idx < 0) {
    throw new AppError('E_INVALID_STATE', '建议不存在: ' + suggestionId, false);
  }
  const suggestion = planSet.suggestions[idx];
  if (suggestion.status === 'accepted') {
    return planSet;
  }
  if (suggestion.status === 'dismissed') {
    throw new AppError('E_INVALID_STATE', '建议已跳过，不能加入', false);
  }
  if (findPlanById(planSet.candidatePlans, suggestion.candidatePlanId) === undefined) {
    throw new AppError('E_INVALID_STATE', '建议的候选方案不存在', false);
  }
  const visible = planSet.visiblePlanIds.slice();
  if (!visible.includes(suggestion.candidatePlanId)) {
    if (visibleAlternativeCount(planSet) >= MAX_ALTERNATIVES) {
      throw new AppError('E_INVALID_STATE', '替代方案已达上限', false);
    }
    visible.push(suggestion.candidatePlanId);
  }
  const suggestions: HubSuggestion[] = [];
  for (let i = 0; i < planSet.suggestions.length; i++) {
    if (i === idx) {
      suggestions.push(copySuggestion(suggestion, 'accepted'));
    } else {
      suggestions.push(planSet.suggestions[i]);
    }
  }
  return copyPlanSet(planSet, visible, suggestions);
}

/**
 * 跳过建议：标记 dismissed；若已加入可见集则一并移除，基础方案不受影响。
 */
export function dismissSuggestion(planSet: PlanSet, suggestionId: string): PlanSet {
  const idx = findSuggestionIndex(planSet, suggestionId);
  if (idx < 0) {
    throw new AppError('E_INVALID_STATE', '建议不存在: ' + suggestionId, false);
  }
  const suggestion = planSet.suggestions[idx];
  if (suggestion.status === 'dismissed') {
    return planSet;
  }
  const visible: string[] = [];
  for (const id of planSet.visiblePlanIds) {
    if (id !== suggestion.candidatePlanId) {
      visible.push(id);
    }
  }
  const suggestions: HubSuggestion[] = [];
  for (let i = 0; i < planSet.suggestions.length; i++) {
    if (i === idx) {
      suggestions.push(copySuggestion(suggestion, 'dismissed'));
    } else {
      suggestions.push(planSet.suggestions[i]);
    }
  }
  return copyPlanSet(planSet, visible, suggestions);
}
