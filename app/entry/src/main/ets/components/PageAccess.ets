import { router, UIContext } from '@kit.ArkUI';
import { privacyService } from '../application/PrivacyService';
import { recovery } from '../application/RecoveryService';

// Recheck after an external app or a long wait, including the instant before copying.
export async function verifyPage(): Promise<boolean> {
  const choice = await privacyService.state();
  if (choice === 'required') throw new Error('请先回首页选择联网或本机使用。');
  await recovery.guard();
  return choice === 'accepted';
}

export function openRecovery(): void {
  router.pushUrl({ url: 'pages/RecoveryPage' });
}

// Confirm the revision rendered by the caller. A changed or hidden page cannot
// end a different trip, even if the native dialog was still on screen.
export async function confirmTripEnd(ui: UIContext, revision: string, current: () => boolean): Promise<boolean> {
  if (!revision || !current()) return false;
  const prompt = ui.getPromptAction();
  try {
    const answer = await prompt.showDialog({
      title: '提前结束行程？',
      message: '结束后无法继续，本次停车位置和备注将一并清除。',
      buttons: [{ text: '取消', color: '#075E58' }, { text: '确认结束', color: '#B3261E' }]
    });
    if (answer.index !== 1) return false;
  } catch (_) {
    // Back or dismissal of the system dialog leaves the trip untouched.
    return false;
  }
  if (!current()) return false;
  await recovery.guard();
  if (!current() || !recovery.isForeground()) return false;
  await recovery.end(revision);
  try { prompt.showToast({ message: '行程已结束' }); } catch (_) {}
  return true;
}
