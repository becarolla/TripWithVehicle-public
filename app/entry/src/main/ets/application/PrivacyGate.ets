import { preferences } from '@kit.ArkData';
import { appContext } from '../config/AppContext';
import { AppError } from '../domain/Models';
import { hostedSession } from './HostedPrivacy';

export type PrivacyChoice = 'required' | 'accepted' | 'declined';

const POLICY_STORE = 'tripprivacy';
// A new material policy version starts with no decision, including for older installs.
const LEGACY_KEY = 'online-map-policy-v1';
const PREVIOUS_KEY = 'online-map-policy-v2';
const CHOICE_KEY = 'online-map-policy-v3';
// Separate opt-in for foreground positioning, including the automatic trip origin.
const LOCATION_KEY = 'precise-location-v1';
export const POLICY_DATE: string = '2026 年 12 月 18 日';
let epoch: number = 0;
let cached: PrivacyChoice | undefined;
let decidedAt: number = 0;
let persisted: Promise<void> = Promise.resolve();
let decisionRevision: number = 0;

export function privacyEpoch(): number { return epoch; }
export function invalidatePrivacyRequests(): void { epoch++; }
export function choiceTime(): number { return decidedAt; }

export async function locationChoice(): Promise<PrivacyChoice> {
  if (await privacyChoice() !== 'accepted') return 'declined';
  const time = decidedAt;
  const store = await preferences.getPreferences(appContext.get(), { name: POLICY_STORE });
  const recorded = await store.get(LOCATION_KEY, '');
  if (recorded === 'accepted:' + time.toString()) return 'accepted';
  if (recorded === 'declined:' + time.toString()) return 'declined';
  return 'required';
}

// Serialize with network withdrawal. A late answer never re-enables an older consent.
export function setLocationChoice(allow: boolean, generation: number): Promise<void> {
  const save = persisted.then(async (): Promise<void> => {
    if (generation !== epoch || cached !== 'accepted' || !decidedAt) throw new Error('定位选择已失效。');
    const store = await preferences.getPreferences(appContext.get(), { name: POLICY_STORE });
    const value = (allow ? 'accepted:' : 'declined:') + decidedAt.toString();
    try {
      await store.put(LOCATION_KEY, value);
      await store.flush();
      if (generation !== epoch || await store.get(LOCATION_KEY, '') !== value) throw new Error('定位选择已变化。');
    } catch (_) {
      await store.delete(LOCATION_KEY);
      await store.flush();
      throw new Error('无法保存定位选择。');
    }
  });
  persisted = save.then((): void => {}, (): void => {});
  return save;
}

async function pendingRenewal(store: preferences.Preferences): Promise<boolean> {
  const current = await store.get(CHOICE_KEY, '');
  if (current !== '') return current === 'renew';
  // An older opt-in can preserve quarantine. It can never unlock the new location use.
  const previous = await store.get(PREVIOUS_KEY, '');
  if (previous === '') return await store.get(LEGACY_KEY, '') === 'accepted';
  if (previous === 'renew') return true;
  if (typeof previous !== 'string') return false;
  const parts: string[] = previous.split(':');
  const time = Number(parts[1]);
  return parts.length === 2 && parts[0] === 'accepted' &&
    Number.isSafeInteger(time) && time > 0 && time <= Date.now();
}

export async function needsRenewal(): Promise<boolean> {
  if (await privacyChoice() !== 'required') return false;
  return pendingRenewal(await preferences.getPreferences(appContext.get(), { name: POLICY_STORE }));
}

export function restrictToLocalSession(): void {
  decisionRevision++;
  invalidatePrivacyRequests();
  cached = 'declined';
  decidedAt = 0;
}

export async function privacyChoice(): Promise<PrivacyChoice> {
  const generation = epoch;
  await persisted;
  if (generation !== epoch) return privacyChoice();
  if (cached !== undefined) return cached;
  const store = await preferences.getPreferences(appContext.get(), { name: POLICY_STORE });
  const raw = await store.get(CHOICE_KEY, '');
  if (generation !== epoch) return privacyChoice();
  const fields: string[] = typeof raw === 'string' ? raw.split(':') : [];
  const time = Number(fields[1]);
  const decision = fields[0];
  if (fields.length === 2 && (decision === 'accepted' || decision === 'declined') &&
    Number.isSafeInteger(time) && time > 0 && time <= Date.now()) {
    cached = decision;
    decidedAt = time;
  } else {
    cached = 'required';
    decidedAt = 0;
  }
  return cached;
}

export function setPrivacyChoice(choice: 'accepted' | 'declined'): Promise<void> {
  invalidatePrivacyRequests();
  cached = 'required';
  decidedAt = 0;
  const revision = ++decisionRevision;
  const save = persisted.then(async (): Promise<void> => {
    const store = await preferences.getPreferences(appContext.get(), { name: POLICY_STORE });
    const time = Date.now();
    const renew = choice === 'accepted' && await pendingRenewal(store);
    const recorded = choice + ':' + time.toString();
    try {
      // Both markers deny access. An interrupted opt-in may retain the quarantine.
      await store.put(CHOICE_KEY, renew ? 'renew' : 'pending');
      await store.delete(LOCATION_KEY);
      await store.delete(PREVIOUS_KEY);
      await store.delete(LEGACY_KEY);
      await store.flush();
      await store.put(CHOICE_KEY, recorded);
      await store.flush();
      await preferences.removePreferencesFromCache(appContext.get(), POLICY_STORE);
      const reopened = await preferences.getPreferences(appContext.get(), { name: POLICY_STORE });
      if (await reopened.get(CHOICE_KEY, '') !== recorded) throw new Error('联网选择读回不一致。');
      if (revision === decisionRevision) {
        cached = choice;
        decidedAt = time;
      }
    } catch (_) {
      try {
        const retry = await preferences.getPreferences(appContext.get(), { name: POLICY_STORE });
        if (renew) await retry.put(CHOICE_KEY, 'renew');
        else await retry.delete(CHOICE_KEY);
        await retry.delete(PREVIOUS_KEY);
        await retry.delete(LEGACY_KEY);
        await retry.flush();
      } catch (_) { /* Storage may be entirely unavailable. Keep this process closed. */ }
      throw new Error('联网选择未能可靠保存。本次已暂停联网，请重试并在重开后核对。');
    }
  });
  persisted = save.then((): void => {}, (): void => {});
  return save;
}

// An old local opt-in cannot authorize a request while either hosted agreement
// is missing. A later signature permits new requests, never a suspended one.
export function checkOnlineSession(generation: number): void {
  if (generation !== epoch) throw new Error('隐私设置或本机资料已更新，请重新操作。');
  if (!hostedSession.ready()) {
    throw new AppError('E_PERMISSION_DENIED', '请先回到首页确认隐私政策和用户协议。', false);
  }
}

export async function requireOnline(): Promise<void> {
  const generation = epoch;
  checkOnlineSession(generation);
  if (await privacyChoice() !== 'accepted') {
    throw new AppError('E_PERMISSION_DENIED', '此功能需要联网。可在首页“隐私与数据”开启联网规划。', false);
  }
  checkOnlineSession(generation);
}

export async function withOnlineAccess<T>(run: () => Promise<T>): Promise<T> {
  const generation = epoch;
  await requireOnline();
  checkOnlineSession(generation);
  const result = await run();
  if (generation !== epoch) throw new Error('隐私设置或本机资料已更新，请重新操作。');
  return result;
}
