import { JourneyPlan } from '@trip/planner-core';
import { MetricName } from './PilotCatalog';
import { PilotUpload, canUpload } from './PilotUpload';
import { PilotStore, State, localDate, page, countAction } from './PilotStore';
import { pilotDiagnostic } from './PilotDiagnostic';

export function planMode(plan: JourneyPlan): string {
  let car = false;
  let bike = false;
  let transit = false;
  for (const action of plan.actions) {
    if (action.kind !== 'travel') continue;
    if (action.mode === 'drive') car = true;
    if (action.mode === 'ebike') bike = true;
    if (action.mode === 'transit') transit = true;
  }
  if (bike && car) return 'mixed';
  if (bike) return transit ? 'bikeTransit' : 'bike';
  if (car) return transit ? 'carTransit' : 'car';
  return 'other';
}

class PilotMetrics {
  private store: PilotStore = new PilotStore();
  private upload: PilotUpload = new PilotUpload(this.store);
  private visible: boolean = false;
  private left: number = 0;
  generation(): number { return this.store.generation(); }
  write(task: (s: State)=>void, gen: number = this.generation()): void {
    this.store.record(task,gen).then(() => {
      if (gen === this.generation()) this.upload.schedule();
    }).catch((): void => {});
  }
  record(name: MetricName, bucket: string = 'all'): void {
    const day = localDate();
    this.write(s => countAction(s,page(s,day),name,bucket));
  }
  foreground(): void {
    this.visible = true;
    if (this.left && Date.now() - this.left >= 1800000) this.record('app_open','warm');
    this.left = 0;
    this.upload.foreground();
  }
  background(): void {
    this.visible = false;
    this.left = Date.now();
    this.upload.stop();
  }
  pause(): void { this.upload.stop(); }
  resume(): void { if (this.visible) this.upload.foreground(); }
  async enabled(): Promise<boolean> { return (await this.store.inspect()).enabled; }
  async setEnabled(value: boolean): Promise<void> {
    this.pause();
    await this.store.reset(value);
    if (value) this.resume();
  }
  async clear(): Promise<void> {
    this.pause();
    pilotDiagnostic.clear();
    await this.store.reset();
    this.resume();
  }
  async summary(): Promise<string> {
    const s = await this.store.inspect();
    if (!s.enabled) return '已停止计数，本机统计已清空。';
    const total = (name:MetricName): number => {
      let n = 0;
      for (const row of s.days) {
        for (const item of row.counts) if (item.name === name) n += item.count;
      }
      return n;
    };
    const pending = s.days.filter(d => d.uploadable && d.acknowledged < d.revision).length;
    return '近 28 天使用 ' + total('active_day') + ' 天，计算 ' + total('plan_start') +
      ' 次，其中 ' + total('plan_first_ready') + ' 次有可出发方案。\n开始 ' + total('trip_started') +
      ' 趟，正常完成 ' + total('trip_finished') + ' 趟，手动完成 ' + total('trip_manual_finish') +
      ' 趟，提前结束 ' + total('trip_ended_early') + ' 趟。\n' +
      (canUpload() ? '待发送日报 ' + pending + ' 份，累计发送失败 ' + s.failures + ' 次。' : '仅保存在本机。');
  }
}

export const pilotMetrics = new PilotMetrics();
