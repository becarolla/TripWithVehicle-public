import { privacyManager } from '@kit.AppGalleryKit';
import { commonEventManager } from '@kit.BasicServicesKit';
import { HUAWEI_HOSTED } from '../config/PrivacyPublication';
import { appContext } from '../config/AppContext';

// The store manages the agreements. Permission to use maps or precise location is separate.
export function agreementsSigned(): boolean {
  if (!HUAWEI_HOSTED) return true;
  try {
    const results = privacyManager.getAppPrivacyResult();
    // Hosted distribution of this app explicitly links both documents.
    return results.some(r => r.type === privacyManager.AppPrivacyType.PRIVACY_AGREEMENT) &&
      results.some(r => r.type === privacyManager.AppPrivacyType.USER_AGREEMENT) &&
      results.every(r => r.result === privacyManager.AppPrivacyResultType.FULL_MODE_AGREED);
  } catch (_) { return false; }
}

export async function openAgreement(terms: boolean): Promise<string> {
  if (!HUAWEI_HOSTED) return '当前版本未使用托管协议。';
  try {
    // Read again on every tap. The operator can update a hosted document without a new build.
    const info = privacyManager.getAppPrivacyMgmtInfo();
    const kind = terms ? privacyManager.AppPrivacyLinkType.USER_AGREEMENT_LINK :
      privacyManager.AppPrivacyLinkType.PRIVACY_STATEMENT_LINK;
    const link = info.privacyInfo.find(item => item.type === kind);
    if (info.type !== privacyManager.AppPrivacyMgmtType.FULL_MODE || !link ||
      !/^https:\/\/[a-zA-Z0-9.-]+(?:[/?#][^\s]*)?$/.test(link.url)) return '暂时无法取得协议链接，请稍后重试。';
    await appContext.get().startAbility({ action: 'ohos.want.action.viewData', uri: link.url,
      entities: ['entity.system.browsable'] });
    return '';
  } catch (_) { return '暂时无法打开协议，请稍后重试。'; }
}

class HostedSession {
  private resume?: () => void;
  private allowed: boolean = false;
  private visit: number = 0;
  private subscriber?: commonEventManager.CommonEventSubscriber;

  ready(): boolean { return !HUAWEI_HOSTED || this.allowed; }

  check(onReady: () => void): boolean {
    this.pause();
    this.resume = onReady;
    this.allowed = agreementsSigned();
    if (!this.allowed) this.watch(this.visit);
    return this.allowed;
  }

  private release(subscriber?: commonEventManager.CommonEventSubscriber): void {
    if (!subscriber) return;
    try { commonEventManager.unsubscribe(subscriber); } catch (_) { /* Late messages still require the same visit. */ }
  }

  private async watch(visit: number): Promise<void> {
    // Even a synchronous registration error must not resume during check() and then again in onForeground.
    await Promise.resolve();
    if (visit !== this.visit || this.allowed) return;
    try {
      const listener = commonEventManager.createSubscriberSync({ events: ['usual.event.PRIVACY_STATE_CHANGED'] });
      // System consent can finish without another foreground callback. Never trust the event payload.
      await commonEventManager.subscribeToEvent(listener, () => this.recheck(visit));
      if (visit !== this.visit || this.allowed) {
        this.release(listener);
        return;
      }
      this.subscriber = listener;
      this.recheck(visit); // Covers a change while registration was pending.
    } catch (_) {
      // The retry button remains available even if the system event service is unavailable.
      this.recheck(visit);
    }
  }

  private recheck(visit: number): void {
    if (visit !== this.visit || !this.resume || this.allowed || !agreementsSigned()) return;
    const start = this.resume;
    this.resume = undefined;
    this.allowed = true;
    this.release(this.subscriber);
    this.subscriber = undefined;
    start();
  }

  pause(): void {
    this.visit++;
    this.resume = undefined;
    this.allowed = false;
    this.release(this.subscriber);
    this.subscriber = undefined;
  }

  async retry(): Promise<void> {
    if (!HUAWEI_HOSTED || !this.resume || this.allowed) return;
    const visit = this.visit;
    if (!agreementsSigned()) {
      // Only a deliberate retry may request the system dialog. Never duplicate it during launch.
      try { await privacyManager.requestAppPrivacyConsent(appContext.get()); } catch (_) { return; }
    }
    this.recheck(visit);
  }
}

export const hostedSession: HostedSession = new HostedSession();
