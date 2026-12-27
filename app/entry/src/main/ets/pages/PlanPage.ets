import { TripStyle, TripHeader, TripButton, TripLink } from '../components/TripUI';
import { router } from '@kit.ArkUI';
import { openRecovery } from '../components/PageAccess';

// Retired V1 planning route. Never deserialize old suggestions or create a second execution here.
@Entry
@Component
struct PlanPage {
  build() {
    Column({ space: TripStyle.gap }) {
      TripHeader({ title: '核对旧行程', back: () => router.back() })
      Scroll() {
        Column({ space: TripStyle.gap }) {
          Text('这份旧方案不能重用。可查看进度和停车位置，或回首页重新规划。')
            .width('100%').fontSize(16).lineHeight(23).fontColor(TripStyle.ink)
            .padding(12).borderRadius(TripStyle.radius).backgroundColor(TripStyle.surface)
        }.width('100%')
      }.layoutWeight(1).width('100%').align(Alignment.Top)
      TripLink({ label: '回首页', icon: 'home', action: () => router.replaceUrl({ url: 'pages/Index' }) })
      TripButton({ label: '查看停车记录', action: () => openRecovery() })
    }.width('100%').height('100%').padding({ left: TripStyle.inset, right: TripStyle.inset, top: 6, bottom: 10 }).backgroundColor(TripStyle.bg)
  }
}
