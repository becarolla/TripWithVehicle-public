import { deviceInfo } from '@kit.BasicServicesKit';
import { PILOT_VERSION } from '../config/PilotConfig';

const stages: string[] = ['setup','search','location','planning','compare','navigation','storage','recovery','integrity'];
const labels: string[] = ['资料设置','地点查询','定位','行程规划','方案比较','调起地图','保存','恢复','记录校验'];
const reasons: string[] = ['network','quota','limited','access','storage','invalid','noPlan','noOffer','other'];
const explanations: string[] = ['网络不可用','额度不足','限流或繁忙','权限或服务不可用','写入失败','资料校验失败',
  '无完整方案','无可推荐方案','其他异常'];
const phases: string[] = ['input', 'discovery', 'search', 'audit', 'presentation', 'storage'];
const phaseNames: string[] = ['准备','发现候选','组合路线','复核','生成方案','保存方案'];

/** Latest diagnostic only. No exception text, IDs or coordinates are accepted. */
class PilotDiagnostic {
  private current: string = '';
  private value: string = '';

  capture(stage: string, reason: string, code?: number): void {
    const idx = stages.indexOf(stage);
    if (idx < 0) return;
    this.current = stage;
    const n = reasons.indexOf(reason);
    const api = deviceInfo?.sdkApiVersion;
    this.value = '带车出行 ' + PILOT_VERSION + '  /  API ' + (api > 0 ? api.toString() : '未知') +
      '\n问题环节 ' + labels[idx] + ' · ' + explanations[n < 0 ? 8 : n];
    if (code !== undefined && Number.isInteger(code) && code >= 1002600001 && code <= 1002600010) {
      this.value += ' · ' + code.toString();
    }
  }

  planning(reason: string, code: number | undefined, phase: string, fleet: string, elapsed: number,
    calls: number, plans: number, truncated: boolean): void {
    this.capture('planning', reason, code);
    const f = ['one','twoMoveBoth','twoOther','none'].indexOf(fleet);
    const p = phases.indexOf(phase);
    this.value += '\n计算阶段 ' + (p < 0 ? '未知' : phaseNames[p]) +
      ' · ' + (f < 0 ? '未知' : ['单车','两车均需移动','其他双车','无车余程'][f]) +
      '\n耗时 ' + (elapsed / 1000).toFixed(1) + ' 秒 · 地图调用 ' + (calls < 0 ? '未知' : calls.toString()) +
      '\n完整候选 ' + (plans < 0 ? '未知' : plans.toString()) + ' · 搜索截断 ' + (truncated ? '是' : '否');
  }

  summary(stage: string = ''): string {
    if (!stage || stage === this.current) return this.value;
    for (const group of [['planning','compare'],['recovery','integrity','storage']]) {
      if (group.includes(stage) && group.includes(this.current)) return this.value;
    }
    return '';
  }

  clear(): void { this.value = ''; this.current = ''; }
}

export const pilotDiagnostic = new PilotDiagnostic();
