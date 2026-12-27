import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { recovery } from '../application/RecoveryService';
import { appContext } from '../config/AppContext';
import { HUAWEI_HOSTED } from '../config/PrivacyPublication';
import { hostedSession } from '../application/HostedPrivacy';
import { invalidatePrivacyRequests } from '../application/PrivacyGate';
import { invalidateData } from '../storage/RetentionClock';
import { pilotMetrics } from '../application/PilotMetrics';
import { pilotDiagnostic } from '../application/PilotDiagnostic';
import { setIntegrityObserver } from '../storage/RetainedData';

const DOMAIN: number = 0x0000;
const TAG: string = 'TripWithVehicle';

export default class EntryAbility extends UIAbility {
  private started: boolean = false;
  private stage?: window.WindowStage;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    appContext.attach(this.context);
    if (!HUAWEI_HOSTED) this.startSession();
    hilog.info(DOMAIN, TAG, 'EntryAbility onCreate');
  }

  private startSession(): void {
    if (this.started) return;
    this.started = true;
    setIntegrityObserver(source => {
      pilotDiagnostic.capture('integrity','invalid');
      pilotMetrics.record('integrity_failed',source);
      pilotMetrics.record('recovery_failed',source);
    });
    pilotMetrics.record('app_open','cold');
  }

  onDestroy(): void {
    hostedSession.pause();
    if (HUAWEI_HOSTED && this.started) invalidatePrivacyRequests();
    if (this.started) pilotMetrics.background();
    setIntegrityObserver();
    pilotDiagnostic.clear();
    hilog.info(DOMAIN, TAG, 'EntryAbility onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    this.stage = windowStage;
    this.showHome();
  }

  private showHome(): void {
    this.stage?.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, TAG, 'loadContent succeeded');
    });
  }

  onWindowStageDestroy(): void {
    this.stage = undefined;
    hilog.info(DOMAIN, TAG, 'EntryAbility onWindowStageDestroy');
  }

  onForeground(): void {
    if (HUAWEI_HOSTED && !hostedSession.check(() => this.activate())) {
      // A previous session may have left a route on top while a new agreement became mandatory.
      if (this.started) {
        // Invalidate unfinished requests and previews. The user's saved trip stays intact.
        invalidatePrivacyRequests();
        invalidateData();
        this.showHome();
      }
      return;
    }
    this.activate();
  }

  private activate(): void {
    this.startSession();
    recovery.visibility(true);
    pilotMetrics.foreground();
    hilog.info(DOMAIN, TAG, 'EntryAbility onForeground');
  }

  onBackground(): void {
    const running = hostedSession.ready();
    hostedSession.pause();
    if (!running || !this.started) return;
    pilotMetrics.background();
    recovery.visibility(false);
    hilog.info(DOMAIN, TAG, 'EntryAbility onBackground');
  }
}
