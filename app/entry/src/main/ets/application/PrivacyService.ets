import { appContext } from '../config/AppContext';
import { pilotMetrics } from './PilotMetrics';
import { pickerBroker } from '../components/PlacePicker';
import { PreferencesRepository } from '../storage/PreferencesRepository';
import { resetJourneyService } from './JourneyServiceV2';
import { resetTripService } from './TripService';
import { PrivacyChoice, invalidatePrivacyRequests, needsRenewal, privacyChoice, restrictToLocalSession,
  setPrivacyChoice } from './PrivacyGate';
import { recovery } from './RecoveryService';
export { PrivacyChoice } from './PrivacyGate';

function resetSessions(): void {
  resetJourneyService();
  resetTripService();
  pickerBroker.cancel();
  AppStorage.delete('pendingErrandId');
  AppStorage.delete('activeTripId');
}

class PrivacyService {
  private ready?: Promise<void>;
  private transition: number = 0;

  // Subscribers can re-enter state() when cleanup hides old pages. They must wait
  // for this operation rather than starting another withdrawal against the same store.
  private async track(operation: Promise<void>): Promise<void> {
    this.ready = operation;
    try { await operation; }
    catch (error) {
      if (this.ready === operation) this.ready = undefined;
      throw error as Error;
    }
  }

  async state(): Promise<PrivacyChoice> {
    const current = this.ready ?? this.prepare();
    await this.track(current);
    const choice = await privacyChoice();
    if (this.ready !== current) return this.state();
    return choice;
  }

  private async prepare(): Promise<void> {
    // Pending renewal keeps still-lawful data quarantined behind the choice screen.
    // guard() continues migration and expiry even while the owner is deciding.
    if (await privacyChoice() === 'accepted' || await needsRenewal()) await recovery.guard();
    else await recovery.withdrawMapData();
  }

  needsRenewal(): Promise<boolean> { return needsRenewal(); }

  async accept(): Promise<void> {
    const request = ++this.transition;
    await this.state();
    await recovery.guard();
    if (request !== this.transition) throw new Error('选择已改变，请重新核对。');
    try {
      await setPrivacyChoice('accepted');
      pilotMetrics.record('privacy_decision','accepted');
      pilotMetrics.resume();
    } catch (_) {
      this.ready = undefined;
      throw new Error('未能保存同意。本次已暂停联网，请重试或改用本机模式。');
    }
  }

  useLocalOnly(): Promise<void> {
    this.transition++;
    pilotMetrics.pause();
    restrictToLocalSession();
    resetSessions();
    return this.track(Promise.resolve().then(() => recovery.withdrawMapData()));
  }

  decline(): Promise<void> {
    this.transition++;
    pilotMetrics.pause();
    const saved = setPrivacyChoice('declined').then(() => true, () => false);
    resetSessions();
    return this.track(Promise.resolve().then(async (): Promise<void> => {
      const removed = await recovery.withdrawMapData().then(() => true, () => false);
      const recorded = await saved;
      if (recorded) pilotMetrics.record('privacy_decision','declined');
      if (!recorded || !removed) {
        throw new Error('本次已停用联网。' + (recorded ? '已保存本机选择。' : '选择未能可靠保存，重开后请核对。') +
          (removed ? '已处理受限资料。' : '受限资料清理未完成。') + '请重试。');
      }
    }));
  }

  clearTripData(): Promise<void> {
    this.transition++;
    invalidatePrivacyRequests();
    const erased = PreferencesRepository.eraseTripData(appContext.get());
    resetSessions();
    const cleared = pilotMetrics.clear();
    return this.track(Promise.all([erased,cleared]).then(():void=>{}));
  }

  async localSummary(): Promise<string> {
    if (await this.state() === 'required') throw new Error('请先选择使用方式。');
    return recovery.summary();
  }

  async eraseWarning(withdrawing: boolean = false): Promise<string> {
    const current = await recovery.read();
    const vehicles: string[] = [];
    for (const vehicle of current.vehicles) {
      if (vehicle.status !== 'atGoal' || vehicle.note) {
        vehicles.push(vehicle.kind === 'car' ? '汽车' : '电瓶车');
      }
    }
    if (vehicles.length > 0) return vehicles.join('、') + '可能仍待取。请先独立记好实际停车处。';
    return '如还有车未取，请先独立记好停车处。' + (withdrawing ? '' : '清除后无法在这里找回。');
  }
}

export const privacyService = new PrivacyService();
