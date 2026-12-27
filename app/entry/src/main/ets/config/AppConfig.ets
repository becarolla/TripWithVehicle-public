/**
 * 应用级工程常量与展示口径。只放配置，不放业务算法（算法在 domain/）。
 */

import { EventBufferConfig } from '../domain/Models';

export class AppConfig {
  /** 搜索输入提示节流窗口（毫秒），落在规格建议的 300–500 区间。 */
  static readonly SUGGEST_THROTTLE_MS: number = 400;
  /** 输入提示条数上限（腾讯 page_size 1–20）。 */
  static readonly SUGGEST_LIMIT: number = 10;
  /** 地点搜索默认条数（腾讯 page_size 默认 10、最大 20）。 */
  static readonly SEARCH_LIMIT: number = 10;
  /** 应用输入框统一按 UTF-8 ≤96 字节校验（比腾讯字符口径更严）。 */
  static readonly QUERY_MAX_UTF8_BYTES: number = 96;
  /** 候选停车场周边半径，首发固定 1000 米（腾讯上限）。 */
  static readonly PARKING_RADIUS_M: number = 1000;
  /**
   * 事件缓冲：本机默认没有可靠口径，保持未配置，含事件总时间显示为未知。
   * 若将来给出可解释的配置，再在此填入，不在界面写死分钟数。
   */
  static readonly EVENT_BUFFER: EventBufferConfig | undefined = undefined;
  /** 本机保留的最近事件条数上限。 */
  static readonly EVENT_LOG_LIMIT: number = 200;
  /** 应用版本口径。 */
  static readonly APP_VERSION: string = '1.0.18';
  static readonly APP_BUILD: number = 1000018;
}

/** 按 UTF-8 统计字符串字节数，用于输入长度校验。 */
export function utf8ByteLength(text: string): number {
  let bytes = 0;
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if (code < 0x80) {
      bytes += 1;
    } else if (code < 0x800) {
      bytes += 2;
    } else if (code >= 0xd800 && code <= 0xdbff) {
      bytes += 4;
      i++;
    } else {
      bytes += 3;
    }
  }
  return bytes;
}
