import { StageLine } from './DestinationStages';
import { TripStyle, TripIcon } from './TripUI';

// Full-width instructions are shared by previews and execution. Map controls belong to the current stage footer.
@Component
export struct StagePath {
  @Prop lines: StageLine[] = [];
  @Prop current: boolean = false;

  @Builder
  lineText(line: StageLine, last: boolean) {
    Column({ space: 3 }) {
      Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
        Text(line.title).constraintSize({ maxWidth: '100%' })
          .fontSize(last ? (this.current ? 26 : 21) : 18)
          .lineHeight(last ? (this.current ? 36 : 30) : 26)
          .fontWeight(FontWeight.Bold).fontColor(TripStyle.ink).margin({ right: 8 })
        if (line.tag) {
          Text(line.tag).fontSize(15).lineHeight(22).fontColor(TripStyle.accent).fontWeight(FontWeight.Medium)
        }
      }.width('100%')
      if (line.note) {
        Text(line.note).fontSize(line.icon === 'train' ? 18 : 16).lineHeight(line.icon === 'train' ? 26 : 23)
          .width('100%').fontColor(line.icon === 'train' ? TripStyle.accent : TripStyle.muted)
          .fontWeight(line.icon === 'train' ? FontWeight.Medium : FontWeight.Regular)
      }
    }.width('100%').accessibilityGroup(true)
      .accessibilityText(line.title + ' ' + line.tag + ' ' + line.note)
  }

  build() {
    Column() {
      ForEach(this.lines, (line: StageLine, i: number) => {
        if (i > 0) {
          Row() {
            Divider().vertical(true).height(this.current ? 15 : 10).strokeWidth(2).color(TripStyle.line)
              .margin({ left: 15 })
          }.width('100%').justifyContent(FlexAlign.Start)
        }
        Row({ space: 10 }) {
          Stack() {
            TripIcon({ name: line.icon, edge: 20,
              color: i === this.lines.length - 1 ? TripStyle.surface : TripStyle.accent })
          }.width(32).height(32).borderRadius(16)
            .backgroundColor(i === this.lines.length - 1 ? TripStyle.accent : TripStyle.soft)
          Column() { this.lineText(line, i === this.lines.length - 1) }.layoutWeight(1)
        }.width('100%')
      }, (line: StageLine, i: number) => i.toString() + JSON.stringify(line))
    }.width('100%')
  }
}
