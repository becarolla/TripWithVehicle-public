import { systemDateTime } from '@kit.BasicServicesKit';
import { JourneyInput, MapRequestEvent, PlannedJourney } from '@trip/planner-core';
import { samePlace } from '@trip/planner-core/src/location';
import { PILOT_BUILD } from '../config/PilotConfig';
import { pilotDiagnostic } from './PilotDiagnostic';
import { pilotMetrics, planMode } from './PilotMetrics';
import { State, Counter, Day, page, first, step, localDate, increase, countAction, reuse, milestone, sendingSupported } from './PilotStore';
import { MetricName } from './PilotCatalog';

export function fleetGroup(input: JourneyInput): string {
  if (!input.vehicles.length) return 'none';
  if (input.vehicles.length === 1) return 'one';
  for (const v of input.vehicles) {
    const pos = input.points.find(p => p.id === v.currentPointId);
    const goal = input.points.find(p => p.id === v.goalPointId);
    if (v.currentPointId === v.goalPointId || (pos && goal && samePlace(pos,goal))) return 'twoOther';
  }
  return 'twoMoveBoth';
}

function nowMs(): number {
  try { return systemDateTime.getUptime(systemDateTime.TimeType.STARTUP); }
  catch (_) { return Date.now(); }
}
function waitBucket(ms: number): string {
  return ms <= 3000 ? 'le3' : ms <= 10000 ? 'gt3le10' : ms <= 30000 ? 'gt10le30' : 'gt30';
}

// Volatile lookup only. A saved result from a different process cannot be matched reliably.
interface Choice { id:string; day:string; gen:number; group:string; adopted:boolean; intent?:number }
const choices: Choice[] = [];
function source(id: string): Choice | undefined {
  return choices.find(c => c.id === id && c.gen === pilotMetrics.generation());
}
export function markVisible(id: string): void {
  pilotMetrics.write(s => {
    if (source(id)?.intent === s.intentSeq && s.intent?.steps.includes('ready')) step(s,'intention','visible');
  });
}
export function recordAdoption(s: State, id: string, early: boolean): void {
  const match = source(id);
  if (!match || match.adopted) return;
  const row = s.days.find(d => d.day === match.day && d.buildCode === PILOT_BUILD && d.uploadable === sendingSupported());
  if (!row) return;
  match.adopted = true;
  if (match.intent === s.intentSeq && s.intent?.steps.includes('ready')) {
    step(s,'intention','adopted');
    step(s,'intention','start');
    s.intent = undefined;
  }
  increase(row,'quality',match.group+'.adopted');
  if (early) increase(row,'quality',match.group+'.earlyStart');
}

export class PilotPlanning {
  private day: string = localDate();
  private started: number = nowMs();
  private gen: number = pilotMetrics.generation();
  private group: string;
  private fleet: string;
  private remaining: boolean;
  private ready: boolean = false;
  private ended: boolean = false;
  private usage: Counter[] = [];
  private code?: number;
  private issue: string = '';
  private calls: number = 0;
  private intent?: number;

  constructor(id: string, kind: string, input: JourneyInput, previous: string = '') {
    this.fleet = fleetGroup(input);
    this.remaining = !!input.resuming || kind === 'remaining';
    this.group = (this.remaining ? 'remaining' : kind) + '.' + this.fleet;
    const phase = input.startPhase === 'return' ? 'after' : 'before';
    pilotMetrics.write(s => {
      const row = page(s,this.day);
      countAction(s,row,'plan_start',this.group);
      increase(row,'quality',this.group+'.start');
      s.pending = { day:this.day, build:PILOT_BUILD, group:this.group, ready:false, uploadable:row.uploadable };
      if (this.remaining) increase(row,'remaining_replanned',phase);
      else {
        if (kind === 'new') reuse(s,this.day,true);
        milestone(s,'activation','plan');
        this.intent = kind === 'new' ? s.intentSeq : source(previous)?.intent;
        if (this.intent === s.intentSeq) step(s,'intention','plan');
      }
      choices.push({id:id, day:this.day, gen:this.gen, group:this.group, adopted:false, intent:this.intent});
      if (choices.length > 8) choices.shift();
    },this.gen);
  }

  private add(name: MetricName, bucket: string): void {
    const item = this.usage.find(c => c.name === name && c.bucket === bucket);
    if (item) item.count++;
    else this.usage.push({name:name,bucket:bucket,count:1});
  }
  observe(event: MapRequestEvent): void {
    if (this.gen !== pilotMetrics.generation()) return;
    this.calls++;
    this.add('map_usage',event.api);
    if (event.retry) this.add('map_retry',event.api);
    if (event.outcome !== 'ok') {
      this.add('map_error',event.api+'.'+event.outcome+(event.retry ? '.retry' : '.first'));
      if (['network','quota','limited','access'].includes(event.outcome)) {
        this.issue = event.outcome;
        this.code = event.code;
      }
    }
    if (this.ended) this.commit(():void=>{});
  }
  private commit(task:(s:State,row:Day)=>void): void {
    const batch = this.usage;
    this.usage = [];
    pilotMetrics.write(s => {
      const row = s.days.find(d => d.day === this.day && d.buildCode === PILOT_BUILD && d.uploadable === sendingSupported());
      if (!row) return;
      for (const item of batch) increase(row,item.name,item.bucket,item.count);
      task(s,row);
    },this.gen);
  }

  private readyTask(journey: PlannedJourney): (s:State,row:Day)=>void {
    const card = journey.presentations.find(p => p.canStart && p.steps.length > 0);
    const plan = card ? journey.result.representatives.find(p => p.id === card.planId) : undefined;
    if (this.ready || !plan) return ():void=>{};
    this.ready = true;
    const mode = planMode(plan);
    const wait = waitBucket(nowMs()-this.started);
    return (s:State,row:Day):void => {
      increase(row,'plan_first_ready',this.group+'.'+wait);
      increase(row,'ready_mode',mode);
      increase(row,'quality',this.group+'.ready');
      if (first(s,'first_plan_ready')) increase(row,'first_plan_ready',wait);
      if (s.pending) s.pending.ready = true;
      if (!this.remaining) {
        milestone(s,'activation','ready');
        if (this.intent === s.intentSeq) step(s,'intention','ready');
      }
    };
  }
  preview(journey: PlannedJourney): void {
    if (!this.ended && !this.ready) this.commit(this.readyTask(journey));
  }
  complete(journey: PlannedJourney, candidates: number, rejected: number = 0): void {
    if (this.ended) return;
    this.ended = true;
    const ready = this.readyTask(journey);
    const elapsed = Math.max(0,nowMs()-this.started);
    const truncated = journey.result.truncated || journey.candidates.truncated;
    const readyIds = new Set<string>();
    for (const card of journey.presentations) if (card.canStart && card.steps.length > 0) readyIds.add(card.planId);
    const cards = readyIds.size;
    const calls = journey.queries.providerCalls;
    const empty = candidates === 0 ? 'noPlan' : journey.presentations.length === 0 ? 'noOffer' :
      journey.presentations.every(p=>!p.steps.length) ? 'noSteps' : 'parkingOnly';
    const outcome = cards > 1 ? 'finalMany' : cards === 1 ? 'finalOne' : this.ready ? 'earlyOnly' : empty;
    const volume = (candidates > 2 ? 'threePlus' : candidates === 2 ? 'two' : candidates === 1 ? 'one' : 'zero') +
      (cards > 1 ? '.many' : cards === 1 ? '.one' : '.zero');
    if (this.gen === pilotMetrics.generation() && !cards && (empty === 'noPlan' || empty === 'noOffer')) {
      pilotDiagnostic.planning(journey.result.providerIssue ?? empty,this.code,'presentation',this.fleet,
        elapsed,calls ?? -1,candidates,truncated);
    }
    this.commit((s,row) => {
      ready(s,row);
      increase(row,'plan_complete',this.group+'.'+waitBucket(elapsed));
      increase(row,'plan_volume',volume);
      if (rejected) increase(row,'integrity_failed','computed');
      if (truncated && outcome !== 'noSteps') increase(row,'plan_truncated',this.group);
      if (!cards) increase(row,'plan_no_result',this.group+'.'+empty);
      if (calls !== undefined && outcome !== 'noSteps') {
        increase(row,'sdk_measured',this.group);
        increase(row,'sdk_calls',this.group,calls);
      }
      increase(row,'plan_outcome',this.group+'.'+outcome);
      if (cards) increase(row,'quality',this.group+'.final');
      if (cards > 1) increase(row,'quality',this.group+'.multiple');
      s.pending = undefined;
    });
  }
  fail(stage: string, cancelled: boolean): void {
    if (this.ended) return;
    this.ended = true;
    const why = stage === 'storage' ? 'storage' : stage === 'input' ? 'invalid' : this.issue || 'other';
    const outcome = cancelled ? (this.ready ? 'earlyCancelled' : 'cancelled') : (this.ready ? 'earlyError' : 'error');
    if (!cancelled && this.gen === pilotMetrics.generation()) {
      pilotDiagnostic.planning(why,this.code,stage,this.fleet,Math.max(0,nowMs()-this.started),this.calls || -1,-1,false);
    }
    this.commit((s,row) => {
      increase(row,'plan_outcome',this.group+'.'+outcome);
      if (cancelled) increase(row,'plan_cancelled',this.group);
      else {
        increase(row,'plan_failed',stage+'.'+why);
        if (stage === 'storage') increase(row,'storage_failed','plan');
      }
      s.pending = undefined;
    });
  }
}
