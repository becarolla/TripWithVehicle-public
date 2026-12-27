/**
 * 地点选择的中转：任意页面请求选点 → 打开搜索页 → 选中后回调。
 * 只转发用户明确选中的地点，不做任何默认或模拟地点。
 */

import { router } from '@kit.ArkUI';
import { Place, PlaceRole } from '../domain/Models';

// Only identifiers and role labels cross the picker boundary. Re-read the
// point before showing it, including recovery-only parking references.
export interface TripPlaceChoice {
  id: string;
  label: string;
}

export interface PickerRequest {
  title: string;
  role: PlaceRole;
  tripPlaces?: TripPlaceChoice[];
  vehicleRoute?: TripPlaceChoice[];
  currentPlaceId?: string;
  recoveryRevision?: string;
  chooseKindOnBack?: boolean;
  hideSetup?: boolean;
  setupShortcut?: 'home' | 'work';
}

export type PlacePickHandler = (place: Place) => void;

class PlacePickerBroker {
  private request: PickerRequest | null = null;
  private handler: PlacePickHandler | null = null;
  private seq: number = 0;

  current(): PickerRequest | null {
    return this.request;
  }

  /** 本次 picker 的所有权令牌；搜索页据此只注销自己那一次请求。 */
  token(): number {
    return this.seq;
  }

  open(request: PickerRequest, handler: PlacePickHandler, onFailure?: () => void): void {
    // 新的选点接管旧请求，避免上一页残留的 handler 被下一次搜索回填。
    this.request = request;
    this.handler = handler;
    this.seq++;
    const token = this.seq;
    router.pushUrl({ url: 'pages/SearchPage' }).catch(() => {
      if (this.seq !== token) return;
      this.cancelToken(token);
      onFailure?.();
    });
  }

  /** 只在仍有活动 picker 时回调一次；没有请求或已取消时什么都不做。 */
  resolve(place: Place): void {
    const handler = this.handler;
    if (this.request === null || handler === null) {
      return;
    }
    this.request = null;
    this.handler = null;
    this.seq++;
    handler(place);
  }

  /** 取消指定那次 picker；令牌不匹配说明已被新请求接管，不能误清。 */
  cancelToken(token: number): void {
    if (token === this.seq) {
      this.request = null;
      this.handler = null;
      this.seq++;
    }
  }

  /** 无条件清空（例如从首页发起全新的办事点搜索前）。 */
  cancel(): void {
    this.request = null;
    this.handler = null;
    this.seq++;
  }
}

export const pickerBroker: PlacePickerBroker = new PlacePickerBroker();
