import { appContext } from '../config/AppContext';
import { Place } from '../domain/Models';
import { RecoveryEdit, RecoverySnapshot } from './RecoveryTypes';
import { PreferencesRepository } from '../storage/PreferencesRepository';
import { ACTIVE, FACTS, RECENT, endedSummary, revision, stopRoute } from '../storage/RecoveryFacts';
import { Entries, dropLegacy, factsOf, readValue } from '../storage/RetainedData';
import { appVisibility, inForeground, invalidateData, listenForExpiry } from '../storage/RetentionClock';
import { ended, storageFailure } from './PilotExecution';
import { pilotMetrics } from './PilotMetrics';

export { RecoveryEdit, RecoverySnapshot, RecoveryVehicle, RemainingInput } from './RecoveryTypes';

function check(facts: RecoverySnapshot, expected: string): void {
  if (!expected || expected !== facts.revision) throw new Error('记录已变，请重新核对。');
}

function ruleOutRoute(data: Entries, facts: RecoverySnapshot): void {
  data.delete(ACTIVE);
  data.delete(RECENT);
  dropLegacy(data);
  stopRoute(facts, '实际情况有变化，请核对余程。');
}

class RecoveryService {
  private repo(): PreferencesRepository { return new PreferencesRepository(appContext.get()); }
  private async edit(change: (data: Entries) => void): Promise<void> {
    let rejected = false;
    try {
      await this.repo().editRecords(data => {
        try { change(data); }
        catch (error) { rejected = true; throw error as Error; }
      });
    } catch (error) {
      // Stale UI or invalid edits are business rejections, not failed Preferences writes.
      if (!rejected) storageFailure('recovery',error as Error);
      throw error as Error;
    }
  }
  async guard(): Promise<void> { await this.repo().guard(); }
  subscribe(listener: () => void): () => void { return listenForExpiry(listener); }
  isForeground(): boolean { return inForeground(); }
  visibility(value: boolean): void { appVisibility(value, () => this.guard()); }
  async withdrawMapData(): Promise<void> { await this.repo().withdrawMapData(); }
  async read(): Promise<RecoverySnapshot> { return this.repo().recoveryFacts(); }

  async prepareRemaining(expected: string): Promise<RecoverySnapshot> {
    const facts = await this.read();
    check(facts, expected);
    if (facts.vehicles.some(v => v.status === 'unknown')) throw new Error('请先核对状态不明的车辆。');
    if (!facts.canPlan) throw new Error('请先核对办事状态和需要继续的行程。');
    return facts;
  }

  async updateFact(expected: string, edit: RecoveryEdit): Promise<void> {
    let savedNote = false;
    let savedPlace = false;
    await this.edit(data => {
      const facts = factsOf(data);
      check(facts, expected);
      if (facts.state === 'ended' || facts.state === 'empty') throw new Error('没有可调整的行程。');
      let changedRoute = false;
      if (edit.task !== undefined && edit.task !== facts.task) {
        facts.task = edit.task;
        facts.confirmedAtMs = Date.now();
        changedRoute = true;
      }
      if (edit.vehicleId !== undefined) {
        const v = facts.vehicles.find(item => item.id === edit.vehicleId);
        if (!v) throw new Error('找不到这辆车，请重新核对。');
        if ((edit.status !== undefined && edit.status !== v.status) || edit.placeId !== undefined) {
          facts.hasProgress = true;
        }
        if (edit.status !== undefined && edit.status !== v.status) {
          v.status = edit.status;
          changedRoute = true;
          if (v.status === 'unknown') {
            v.reference = v.point ?? v.reference;
            v.point = undefined;
          }
          if (v.status === 'withPerson' || v.status === 'atGoal') {
            v.note = undefined; v.noteAtMs = undefined; v.gate = undefined;
            v.parkingId = undefined; v.point = undefined; v.reference = undefined;
          }
        }
        if (edit.placeId !== undefined) {
          const places = readValue<Place[]>(data, 'places.v1') ?? [];
          const place = places.find(p => p.placeId === edit.placeId);
          if (!place && edit.placeId) throw new Error('请重新选择实际停放处。');
          savedPlace = place !== undefined && (place.placeId !== v.point?.placeId ||
            place.coord?.lat !== v.point?.coord?.lat || place.coord?.lng !== v.point?.coord?.lng);
          v.point = place;
          if (place && v.status !== 'pendingPickup') v.status = 'parked';
          if (place && !v.parkingId) v.parkingId = revision();
          v.reference = undefined;
          v.gate = undefined;
          changedRoute = true;
        }
        if (changedRoute) v.confirmedAtMs = Date.now();
        if (edit.note !== undefined) {
          const note = edit.note.trim();
          if (note && v.status !== 'pendingPickup' && v.status !== 'parked') {
            throw new Error('请先核对这辆车是否仍停在那里。');
          }
          if (note.length > 200) throw new Error('取车线索请写在 200 字以内。');
          if (note && !v.parkingId) v.parkingId = revision();
          savedNote = !!note && v.note !== note;
          v.note = note || undefined;
          v.noteAtMs = note ? Date.now() : undefined;
        }
      }
      if (changedRoute) ruleOutRoute(data, facts);
      facts.revision = revision();
      data.set(FACTS, JSON.stringify(facts));
    });
    if (savedNote) pilotMetrics.record('parking_recorded','note');
    if (savedPlace) pilotMetrics.record('parking_recorded','place');
  }

  async end(expected: string, completed: boolean = false): Promise<void> {
    let closed: RecoverySnapshot | undefined = undefined;
    await this.edit(data => {
      const facts = factsOf(data);
      check(facts, expected);
      if (facts.state === 'ended' || facts.state === 'empty') throw new Error('没有需要结束的行程。');
      if (completed && (facts.task !== 'done' || facts.vehicles.some(v => v.status !== 'atGoal'))) {
        throw new Error('请先核对是否办完，以及人和每辆车是否到达各自终点。');
      }
      data.delete(ACTIVE);
      dropLegacy(data);
      // The storage transaction projects every exit into the same summary.
      closed = facts;
      facts.completed = completed;
      facts.revision = revision();
      data.set(FACTS, JSON.stringify(endedSummary(facts)));
    });
    if (closed) ended(closed,completed);
    invalidateData();
  }

  async clearEnded(expected: string): Promise<void> {
    await this.edit(data => {
      const facts = factsOf(data);
      check(facts, expected);
      if (facts.state !== 'ended') throw new Error('请先核对未完行程。');
      data.delete(FACTS);
    });
    invalidateData();
  }

  async summary(): Promise<string> {
    const repo = this.repo();
    const facts = await repo.recoveryFacts();
    const profile = await repo.loadProfile();
    const recent = await repo.loadJourneyV2();
    const pending = facts.vehicles.filter(v => v.status === 'pendingPickup').length;
    const notes = facts.vehicles.filter(v => !!v.note).length;
    const labels = ['车辆档案 ' + (profile?.vehicles.length ?? 0).toString() + ' 辆',
      recent ? '有最近方案' : '没有可用的最近方案',
      '待取车辆 ' + pending.toString() + ' 辆，本趟停车备注 ' + notes.toString() + ' 条'];
    if (facts.state === 'needsReview') labels.push('行程待核对，请查看停车记录。');
    const end = await repo.nextDeadline();
    if (Number.isFinite(end)) labels.push('现有受限资料最早截止 ' + new Date(end).toLocaleString() + '，更新或授权变化时可提前失效。');
    return labels.join('\n');
  }
}

export const recovery = new RecoveryService();
