import { pasteboard } from '@kit.BasicServicesKit';
import { appContext } from '../config/AppContext';
import { FEEDBACK_URL } from '../config/PilotConfig';
import { pilotDiagnostic } from './PilotDiagnostic';
import { pilotMetrics } from './PilotMetrics';
import { recovery } from './RecoveryService';
import { AppError } from '../domain/Models';

export function elapsedBucket(startedAt: number): string {
  const elapsed = Date.now() - startedAt;
  return elapsed <= 3000 ? 'le3' : elapsed <= 10000 ? 'gt3le10' : elapsed <= 30000 ? 'gt10le30' : 'gt30';
}

export function recordLocationResult(ok: boolean, error?: AppError, automatic: boolean = true): void {
  const denied = error?.code === 'E_PERMISSION_DENIED';
  const timeout = error?.message.includes('超时') === true;
  if (automatic) pilotMetrics.record('location_result', ok ? 'ok' : denied ? 'denied' : timeout ? 'timeout' : 'other');
  if (!ok) pilotDiagnostic.capture('location', denied ? 'access' : timeout ? 'network' : 'other');
}

// The form receives no context. The user decides what to paste and submit.
export async function openFeedback(source: string): Promise<string> {
  if (!/^https:\/\/my\.feishu\.cn\/share\/base\/form\/[a-zA-Z0-9_-]+$/.test(FEEDBACK_URL)) {
    return '暂时没有可用的反馈问卷。';
  }
  try {
    if (!recovery.isForeground()) return '请回到应用后重试。';
    await appContext.get().startAbility({ action: 'ohos.want.action.viewData', uri: FEEDBACK_URL,
      entities: ['entity.system.browsable'] });
    pilotMetrics.record('feedback_opened', source);
    return '';
  } catch (_) {
    return '未能打开飞书问卷，请检查浏览器后重试。';
  }
}

export async function copyDiagnostic(shown: string, stage: string, source: string, andOpen: boolean): Promise<string> {
  if (!shown || shown !== pilotDiagnostic.summary(stage) || !recovery.isForeground()) {
    return '诊断信息已变化，请重新查看。';
  }
  try {
    await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, shown));
    pilotMetrics.record('diagnostic_copied');
  } catch (_) {
    return '复制失败，仍可直接填写问卷。';
  }
  if (andOpen && shown === pilotDiagnostic.summary(stage)) {
    const error = await openFeedback(source);
    if (error) return '已复制。' + error;
  }
  return '已复制到系统剪贴板，可自行粘贴到问卷。';
}
