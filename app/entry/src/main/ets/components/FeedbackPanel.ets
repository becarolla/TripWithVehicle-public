import { TripButton, TripLink, TripNotice, TripStyle } from './TripUI';
import { copyDiagnostic, openFeedback } from '../application/FeedbackService';

@Component
export struct FeedbackPanel {
  @Prop source: string = 'other';
  @Prop stage: string = '';
  @Prop preview: string = '';
  @State expanded: boolean = false;
  @State busy: boolean = false;
  @State message: string = '';

  private async submit(copy: boolean, open: boolean): Promise<void> {
    if (this.busy) return;
    this.busy = true;
    try {
      this.message = copy ? await copyDiagnostic(this.preview, this.stage, this.source, open) : await openFeedback(this.source);
    } finally { this.busy = false; }
  }

  build() {
    Column({ space: 6 }) {
      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceAround }) {
        TripLink({ label: '飞书反馈', icon: 'note', available: !this.busy, action: () => this.submit(false, true) })
        if (this.preview) {
          TripLink({ label: this.expanded ? '收起诊断' : '诊断（可选）', available: !this.busy, action: () => {
            this.expanded = !this.expanded;
            this.message = '';
          } })
        }
      }.width('100%')
      if (this.message) { TripNotice({ message: this.message }) }
      if (this.expanded && this.preview) {
        Column({ space: 8 }) {
          Text(this.preview).fontSize(15).lineHeight(21).fontColor(TripStyle.ink).width('100%')
          Text('可复制到剪贴板，再粘贴到问卷。无需截图。')
            .fontSize(14).lineHeight(21).fontColor(TripStyle.muted).width('100%')
          Row({ space: 8 }) {
            TripButton({ label: '仅复制诊断', kind: 'plain', available: !this.busy,
              action: () => this.submit(true, false) }).layoutWeight(1)
            TripButton({ label: '复制并反馈', kind: 'secondary', available: !this.busy,
              action: () => this.submit(true, true) }).layoutWeight(1)
          }.width('100%')
        }.width('100%').padding(12).backgroundColor(TripStyle.surface).borderRadius(TripStyle.radius)
      }
    }.width('100%')
  }
}
