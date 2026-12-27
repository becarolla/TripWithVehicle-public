import { preferences } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import { deviceInfo } from '@kit.BasicServicesKit';
import { appContext } from '../config/AppContext';
import { PILOT_PERSONAL, PILOT_BUILD, PILOT_UPLOAD_CONFIGURED } from '../config/PilotConfig';
import { MetricName, allowsMetric } from './PilotCatalog';

export interface Counter { name: MetricName; bucket: string; count: number }
export interface Report {
  schema: string; reportId: string; revision: number; day: string; buildCode: number; counts: Counter[];
}
export interface Day extends Report { acknowledged: number; uploadable: boolean }
interface Flow { day: string; build: number; uploadable: boolean; steps: string[] }
interface Running { day: string; fleet: string; steps: number }
export interface Pending { day: string; build: number; group: string; ready: boolean; uploadable: boolean }
export interface State {
  schema: string; enabled: boolean; days: Day[]; milestones: string[];
  firstDay: string; firstPlan: string; lastActive: string;
  firstBuild?: number; planBuild?: number;
  firstRemote?: boolean; planRemote?: boolean;
  personal: boolean; intentSeq: number;
  intent?: Flow; pickup?: Flow; pending?: Pending; failures: number;
  running?: Running;
}
const STORE = 'twv_pilot_v2';
const KEY = 'local.v2';
const MS_DAY = 86400000;
const MAX = 2147483647;

export function localDate(now: number = Date.now()): string {
  const d = new Date(now);
  return new Date(Date.UTC(d.getFullYear(), d.getMonth(), d.getDate())).toISOString().slice(0, 10);
}
function since(day: string, today: string): number {
  return (Date.parse(today + 'T00:00:00Z') - Date.parse(day + 'T00:00:00Z')) / MS_DAY;
}
function retained(day: string, today: string): boolean {
  const delta = since(day,today);
  return delta >= 0 && delta < 28 && new Date(day + 'T00:00:00Z').toISOString().slice(0,10) === day;
}

function initial(enabled: boolean): State {
  return { schema: 'twv.local.v2', enabled: enabled, personal: PILOT_PERSONAL, intentSeq: 0,
    days: [], milestones: [], firstDay: '', firstPlan: '',
    lastActive: '', failures: 0 };
}

export function sendingSupported(): boolean {
  return PILOT_PERSONAL && PILOT_UPLOAD_CONFIGURED && deviceInfo?.sdkApiVersion >= 23;
}

export function page(s: State, day: string, build: number = PILOT_BUILD, allowed: boolean = sendingSupported()): Day {
  let row = s.days.find(d => d.day === day && d.buildCode === build && d.uploadable === allowed);
  if (!row) {
    row = { schema: 'twv.report.v1', day: day, buildCode: build, reportId: util.generateRandomUUID().toLowerCase(),
      revision: 0, acknowledged: 0, uploadable: allowed, counts: [] };
    s.days.push(row);
  }
  return row;
}

export function increase(row: Day, name: MetricName, bucket: string = 'all', amount: number = 1): void {
  if (!allowsMetric(name,bucket) || !Number.isInteger(amount) || amount <= 0 || row.revision >= MAX) return;
  const match = row.counts.find(r => r.name === name && r.bucket === bucket);
  if (match) match.count = Math.min(MAX,match.count+amount);
  else row.counts.push({ name: name, bucket: bucket, count: Math.min(amount,MAX) });
  row.revision++;
}

function validDay(row: Day, today: string): boolean {
  if (!row || typeof row.day !== 'string' || typeof row.reportId !== 'string' ||
    !/^\d{4}-\d\d-\d\d$/.test(row.day) || !retained(row.day,today) || row.schema !== 'twv.report.v1' ||
    !Number.isInteger(row.buildCode) || row.buildCode <= 0 || row.buildCode > MAX ||
    !/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(row.reportId) ||
    !Number.isInteger(row.revision) || row.revision < 0 || row.revision > MAX ||
    !Number.isInteger(row.acknowledged) || row.acknowledged < 0 || row.acknowledged > row.revision ||
    !Array.isArray(row.counts) || row.counts.length > 2048) return false;
  const keys = new Set<string>();
  for (const item of row.counts) {
    if (!item || !allowsMetric(item.name,item.bucket) || !Number.isInteger(item.count) ||
      item.count <= 0 || item.count > MAX) return false;
    const key = item.name + '/' + item.bucket;
    if (keys.has(key)) return false;
    keys.add(key);
  }
  return true;
}

// Rebuild through the allowlist. No object read from Preferences is serialized directly to the network.
export function snapshot(day: Day): Report | undefined {
  if (day.uploadable !== true || !validDay(day,localDate()) || day.counts.length === 0 ||
    day.revision <= day.acknowledged) return undefined;
  const counts: Counter[] = [];
  for (const c of day.counts) counts.push({ name:c.name, bucket:c.bucket, count:c.count });
  return { schema:'twv.report.v1', reportId:day.reportId, revision:day.revision,
    day:day.day, buildCode:day.buildCode, counts:counts };
}

export function first(s: State, key: string): boolean {
  if (s.milestones.includes(key)) return false;
  s.milestones.push(key);
  return true;
}
export function milestone(s: State, name: MetricName, bucket: string): void {
  if (s.firstDay && retained(s.firstDay,localDate()) && first(s,name+'/'+bucket)) {
    increase(page(s,s.firstDay,s.firstBuild,s.firstRemote === true),name,bucket);
  }
}
export function step(s: State, funnel: 'intention'|'pickup_flow', label: string): void {
  const track = funnel === 'intention' ? s.intent : s.pickup;
  if (!track || track.steps.includes(label) || !retained(track.day,localDate())) return;
  track.steps.push(label);
  increase(page(s,track.day,track.build,track.uploadable === true),funnel,label);
}
export function flow(day: string): Flow {
  return { day:day, build:PILOT_BUILD, uploadable:sendingSupported(), steps:[] };
}

function prune(s: State,today: string): void {
  s.days = s.days.filter(d=>validDay(d,today));
  if (s.intent && !retained(s.intent.day,today)) s.intent = undefined;
  if (s.pickup && !retained(s.pickup.day,today)) s.pickup = undefined;
  if (s.running && (!retained(s.running.day,today) || !Number.isInteger(s.running.steps) ||
    s.running.steps < 0 || s.running.steps > 21 || !['one','twoMoveBoth','twoOther','none'].includes(s.running.fleet))) {
    s.running = undefined;
  }
  if (s.pending && !retained(s.pending.day,today)) s.pending = undefined;
  if (s.firstDay && !retained(s.firstDay,today)) s.firstDay = '';
  if (s.firstPlan && !retained(s.firstPlan,today)) s.firstPlan = '';
  if (s.lastActive && !retained(s.lastActive,today)) s.lastActive = '';
}
function read(raw: preferences.ValueType): State {
  if (!raw) return initial(PILOT_PERSONAL);
  try {
    if (typeof raw === 'string') {
      const s = JSON.parse(raw) as State;
      if (s.schema === 'twv.local.v2' && typeof s.enabled === 'boolean' && Array.isArray(s.days) &&
        Array.isArray(s.milestones)) {
        if (s.personal !== PILOT_PERSONAL) {
          // The personal build's default must never become consent in another build.
          return initial(false);
        }
        return s;
      }
    }
  } catch (_) {}
  return initial(false);
}
export function reuse(s: State, today: string, newPlan: boolean): void {
  if (!s.firstPlan) {
    if (newPlan && first(s,'firstPlan')) {
      s.firstPlan = today;
      s.planBuild = PILOT_BUILD;
      s.planRemote = sendingSupported();
    }
    return;
  }
  const distance = since(s.firstPlan,today);
  for (const limit of [7,14]) {
    if (distance > limit && first(s,'observed'+limit)) {
      increase(page(s,s.firstPlan,s.planBuild,s.planRemote === true),'return_usage','observed'+limit);
    }
    if (newPlan && distance >= 1 && distance <= limit && first(s,'return'+limit)) {
      increase(page(s,s.firstPlan,s.planBuild,s.planRemote === true),'return_usage','d'+limit);
    }
  }
}

export function countAction(s: State,row: Day,name: MetricName,bucket: string): void {
  if (!allowsMetric(name,bucket)) return;
  if (name === 'profile_created' && !first(s,'profile_created')) return;
  if (name === 'app_open' && bucket === 'cold' && !s.milestones.includes('first_open') && first(s,'opening')) {
    increase(row,'first_open','unknown');
  }
  if ((name === 'home_view' || name === 'first_open') && first(s,'first_open')) {
    const existing = bucket.endsWith('.configured') || bucket === 'existing';
    const opening = s.days.find(d => d.counts.some(c => c.name === 'first_open' && c.bucket === 'unknown')) ?? row;
    opening.counts = opening.counts.filter(c => c.name !== 'first_open');
    increase(opening,'first_open',existing?'existing':'fresh');
    if (existing) first(s,'profile_created');
    else {
      s.firstDay = opening.day;
      s.firstBuild = opening.buildCode;
      s.firstRemote = opening.uploadable;
      milestone(s,'activation','open');
      if (s.milestones.includes('online')) milestone(s,'activation','consent');
    }
  }
  if (name === 'first_open') return;
  if (name === 'privacy_decision' && bucket === 'accepted') {
    first(s,'online');
    milestone(s,'activation','consent');
  }
  if (name === 'profile_created') milestone(s,'activation','profile');
  if (name === 'app_open' && bucket === 'cold') {
    const api = deviceInfo?.sdkApiVersion;
    increase(row,'system_api',!api?'unknown':api<20?'le19':api>26?'newer':String(api));
    reuse(s,row.day,false);
  }
  if (s.lastActive !== row.day && ['planning_entry','confirm_view','profile_updated','profile_created',
    'trip_resumed','stage_completed','plan_view','plan_start','trip_started','search_started'].includes(name)) {
    s.lastActive=row.day;
    increase(row,'active_day');
  }
  if (name === 'planning_entry') {
    if (bucket !== 'history' || !s.intent) {
      s.intentSeq++;
      s.intent = flow(row.day);
    }
    step(s,'intention','entry');
  }
  if (name === 'confirm_view' && bucket !== 'remaining') {
    if (!s.intent) {
      s.intentSeq++;
      s.intent=flow(row.day);
    }
    step(s,'intention','place'); step(s,'intention','confirm');
  }
  increase(row,name,bucket);
}

export class PilotStore {
  private queue: Promise<void> = Promise.resolve();
  private cold: boolean = true;
  private serial: number = 0;
  private disabled: boolean = false;
  private retryReset: boolean = false;
  private requested?: boolean;
  generation(): number { return this.serial; }

  private edit(task:(s: State)=>void, force:boolean=false): Promise<void> {
    const run = this.queue.then(async (): Promise<void> => {
      const store = await preferences.getPreferences(appContext.get(),{name:STORE});
      const text = await store.get(KEY,'');
      const state = read(text);
      const today = localDate();
      prune(state,today);
      if (this.cold && state.enabled && state.pending) {
        const p = state.pending;
        increase(page(state,p.day,p.build,p.uploadable === true),'plan_outcome',
          p.group+(p.ready?'.earlyInterrupted':'.interrupted'));
        state.pending = undefined;
      }
      if (!this.disabled || force) task(state);
      const value = JSON.stringify(state);
      if (force || (value !== text && (text !== '' || state.days.length>0))) {
        await store.put(KEY,value);
        await store.flush();
      }
      this.cold=false;
    });
    this.queue=run.catch(():void=>{});
    return run;
  }
  record(task:(s:State)=>void, gen:number=this.serial): Promise<void> {
    if (this.disabled || gen !== this.serial) return Promise.resolve();
    return this.edit(s=>{if (s.enabled && gen===this.serial) task(s);}).catch(():void=>{});
  }
  async inspect(): Promise<State> {
    // Retry an explicit reset after a storage error. Never report a successful clear based on a cache hit.
    if (this.retryReset) await this.reset(this.requested);
    let current = initial(false);
    await this.edit(s=>{current=s;});
    return current;
  }
  reset(enabled?:boolean): Promise<void> {
    this.serial++;
    this.disabled=true;
    this.retryReset=false;
    this.requested=enabled;
    const generation=this.serial;
    return this.edit(s=>{
      const choice=enabled===undefined?s.enabled:enabled;
      if (enabled===true && s.enabled) return;
      const clean=initial(choice);
      s.enabled=clean.enabled; s.days=[]; s.milestones=[]; s.firstDay=''; s.firstPlan=''; s.lastActive='';
      s.pending=undefined; s.intent=undefined; s.pickup=undefined; s.running=undefined; s.failures=0;
      s.firstBuild=undefined; s.planBuild=undefined; s.intentSeq=0;
      s.firstRemote=undefined; s.planRemote=undefined;
    },true).then(() => {
      if (this.serial === generation) this.disabled=false;
    }, (error: Error) => {
      if (this.serial === generation) this.retryReset=true;
      throw error;
    });
  }
}
