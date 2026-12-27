import { http } from '@kit.NetworkKit';
import { PILOT_ENDPOINT, PILOT_TOKEN } from '../config/PilotConfig';
import { privacyChoice, privacyEpoch } from './PrivacyGate';
import { PilotStore, Report, snapshot, sendingSupported } from './PilotStore';

interface Receipt { ok: boolean; status: string; revision: number }

export function canUpload(): boolean {
  return sendingSupported();
}

export class PilotUpload {
  private store: PilotStore;
  private active: boolean = false;
  private sending: boolean = false;
  private epoch: number = 0;
  private timer?: number;
  private request?: http.HttpRequest;
  private attempts: number = 0;
  private next: number = 0;
  private backoff: number[] = [5000,30000,120000];

  constructor(store: PilotStore) { this.store = store; }
  foreground(): void {
    this.active = true;
    this.attempts = 0;
    this.schedule();
  }
  stop(): void {
    this.active = false;
    this.epoch++;
    this.cancelTimer();
    try { this.request?.destroy(); } catch (_) {}
    this.request = undefined;
  }
  private cancelTimer(): void {
    if (this.timer !== undefined) clearTimeout(this.timer);
    this.timer = undefined;
  }
  schedule(): void {
    if (!this.active || !canUpload() || this.sending || this.timer !== undefined || this.attempts > this.backoff.length) return;
    this.timer = setTimeout(() => {
      this.timer = undefined;
      this.flush();
    }, Math.max(2000,this.next - Date.now()));
  }

  // Acknowledge precisely the revision that was sent. The user can keep using the app during HTTP.
  async flush(): Promise<void> {
    if (!canUpload() || !this.active || this.sending) return;
    this.cancelTimer();
    this.sending = true;
    const epoch = this.epoch;
    const generation = this.store.generation();
    const privacy = privacyEpoch();
    const valid = (): boolean => this.active && epoch === this.epoch && privacy === privacyEpoch() &&
      generation === this.store.generation();
    let sent: Report | undefined;
    let ok = false;
    let retry = true;
    let retryAfter = 0;
    try {
      if (await privacyChoice() !== 'accepted' || !valid()) return;
      const state = await this.store.inspect();
      if (!valid() || !state.enabled) return;
      for (const row of state.days) {
        // A pending planning round has no final outcome yet. A later commit schedules its snapshot.
        if (state.pending?.day === row.day && state.pending.build === row.buildCode) continue;
        sent = snapshot(row);
        if (sent) break;
      }
      if (!sent) return;
      const client = http.createHttp();
      this.request = client;
      const result = await client.request(PILOT_ENDPOINT, {
        method: http.RequestMethod.POST, header: { 'Authorization': 'Bearer ' + PILOT_TOKEN,
          'Content-Type': 'application/json' }, extraData: JSON.stringify(sent),
        connectTimeout: 5000, readTimeout: 6000, maxRedirects: 0, usingCache: false,
        expectDataType: http.HttpDataType.STRING
      });
      if ([400,401,403,409,413,415].includes(result.responseCode)) retry = false;
      if ((result.responseCode === 429 || result.responseCode === 503) && result.header) {
        const headers = result.header as Record<string,string>;
        const delay = Number(headers['retry-after'] ?? headers['Retry-After']);
        if (Number.isFinite(delay) && delay > 0) retryAfter = Math.min(86400,delay)*1000;
      }
      if (result.responseCode === 200 && typeof result.result === 'string') {
        const ack = JSON.parse(result.result) as Receipt;
        ok = ack.ok === true && Number.isInteger(ack.revision) &&
          (['created','updated','duplicate'].includes(ack.status) && ack.revision === sent.revision ||
            ack.status === 'stale' && ack.revision > sent.revision);
      }
    } catch (_) {
      // Never log payloads, addresses, tokens or network exceptions.
    } finally {
      try { this.request?.destroy(); } catch (_) {}
      this.request = undefined;
      this.sending = false;
      if (valid() && sent) {
        const report = sent;
        let more = false;
        this.attempts = ok ? 0 : retry ? this.attempts + 1 : this.backoff.length + 1;
        this.next = Date.now() + (ok ? 30000 :
          Math.max(retryAfter,this.backoff[Math.min(this.attempts,this.backoff.length)-1]));
        await this.store.record(s => {
          if (!valid()) return;
          const row = s.days.find(d => d.reportId === report.reportId);
          if (!row) return;
          if (ok) row.acknowledged = Math.max(row.acknowledged,report.revision);
          else s.failures = Math.min(2147483647,s.failures + 1);
          more = s.days.some(d => d.uploadable && d.acknowledged < d.revision);
        },generation);
        if (more) this.schedule();
      } else if (this.active && epoch !== this.epoch) this.schedule();
    }
  }
}
