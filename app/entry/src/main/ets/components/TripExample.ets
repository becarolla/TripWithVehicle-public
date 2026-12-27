import { TripButton, TripHeader, TripIcon, TripLink, TripNotice, TripStyle } from './TripUI';

// These fictional choices are presentation data only. They have no Place IDs,
// coordinates, service dependencies or connection to the user's current trip.
interface ExampleStop {
  name: string;
  approach: string;
  minutes: number;
  walk: number;
  pickup: string;
  returnRoute: string;
}

interface ExampleStory {
  question: string;
  situation: string;
  estimate: string;
  returnQuestion: string;
  stops: ExampleStop[];
}

const BIKE: ExampleStory = {
  question: '电瓶车停哪一站？',
  situation: '骑车来健身，刚练完就要坐地铁去办事。晚上还得把车骑回家。',
  estimate: '只算骑行、地铁和步行，不含办事、取车和停车时间。',
  returnQuestion: '晚上办完事，回程地铁先到回家站，再到健身站。你在哪儿下车？',
  stops: [
    { name: '健身站西口', approach: '离健身房近，骑 1 分钟就到', minutes: 49, walk: 520,
      pickup: '多坐一站，到健身站西口', returnRoute: '经过回家站，再坐一站到健身站。从西口取回电瓶车，骑回家。' },
    { name: '回家站北口', approach: '多骑 3 分钟，停在家附近', minutes: 45, walk: 680,
      pickup: '在回家站下车，走北口', returnRoute: '在回家站下车，从北口取回电瓶车，骑回家。' }
  ]
};

const CAR: ExampleStory = {
  question: '开车去市中心，停哪儿？',
  situation: '从家开车去办事。直接开进市中心，还是中途停好车换地铁？',
  estimate: '示例含取车和停车时间，不含办事时间。车位与收费以现场为准。',
  returnQuestion: '办完事了，先去哪儿取车，再开回家？',
  stops: [
    { name: '办事点附近停车场', approach: '开到市中心，停好车走过去', minutes: 46, walk: 200,
      pickup: '步行到办事点附近停车场', returnRoute: '步行回办事点附近停车场，取回原来的汽车，开回家。' },
    { name: '站旁停车场', approach: '开到地铁站，停好车换地铁', minutes: 33, walk: 600,
      pickup: '坐地铁回站旁停车场', returnRoute: '坐地铁回到停车的那一站，去站旁停车场取回原来的汽车，开回家。' }
  ]
};

enum ExampleStep { Park, Compare, Return, Home }

@Component
export struct TripExample {
  onExit: () => void = () => {};
  @State private car: boolean = false;
  @State private step: ExampleStep = ExampleStep.Park;
  @State private chosen: number = 0;
  @State private wrong: boolean = false;
  private scroller: Scroller = new Scroller();

  private story(): ExampleStory {
    return this.car ? CAR : BIKE;
  }

  private stop(index: number): ExampleStop {
    return this.story().stops[index];
  }

  private moveTo(step: ExampleStep): void {
    this.wrong = false;
    this.step = step;
    this.scroller.scrollTo({ xOffset: 0, yOffset: 0 });
  }

  private changeVehicle(car: boolean): void {
    if (this.car === car) return;
    this.car = car;
    this.chosen = 0;
    this.moveTo(ExampleStep.Park);
  }

  private choose(index: number): void {
    this.chosen = index;
    if (this.step !== ExampleStep.Compare) this.moveTo(ExampleStep.Compare);
  }

  private answer(index: number): void {
    if (this.step !== ExampleStep.Return) return;
    if (this.chosen === index) {
      this.moveTo(ExampleStep.Home);
    } else {
      this.wrong = true;
      this.scroller.scrollTo({ xOffset: 0, yOffset: 0 });
    }
  }

  private totals(index: number): string {
    const option = this.stop(index);
    return '往返' + option.minutes + '分钟 · 步行' + option.walk + '米';
  }

  private difference(): string {
    const current = this.stop(this.chosen);
    const other = this.stop(1 - this.chosen);
    const time = current.minutes - other.minutes;
    const walk = current.walk - other.walk;
    return '往返' + (time < 0 ? '快 ' : '多花 ') + Math.abs(time) + ' 分钟，' +
      (walk < 0 ? '少走 ' : '多走 ') + Math.abs(walk) + ' 米。';
  }

  private heading(): string {
    if (this.step === ExampleStep.Park) return this.story().question;
    if (this.step === ExampleStep.Compare) return '算上返程，选哪条？';
    return this.step === ExampleStep.Return ? '回来取原车' : '人和车，一起到家。';
  }

  @Builder
  vehicle(car: boolean) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 6 }) {
        TripIcon({ name: car ? 'car' : 'bike', edge: 21, color: this.car === car ? TripStyle.surface : TripStyle.accent })
        Text(car ? '汽车' : '电瓶车').fontSize(16).lineHeight(24).fontWeight(FontWeight.Medium)
          .fontColor(this.car === car ? TripStyle.surface : TripStyle.accent).flexShrink(1)
        if (this.car === car) { TripIcon({ name: 'check', edge: 18, color: TripStyle.surface }) }
      }.width('100%').justifyContent(FlexAlign.Center)
    }.layoutWeight(1).constraintSize({ minHeight: 44 }).padding(6).borderRadius(TripStyle.radius)
      .backgroundColor(this.car === car ? TripStyle.accent : TripStyle.surface)
      .accessibilityText((car ? '汽车' : '电瓶车') + '示例' + (this.car === car ? '，已选' : '，切换并从头开始'))
      .onClick(() => this.changeVehicle(car))
  }

  @Builder
  option(index: number) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 10 }) {
        TripIcon({ name: this.step === ExampleStep.Compare && this.chosen === index ? 'check' : 'parking' })
        Column({ space: 4 }) {
          Text(this.stop(index).name).width('100%').fontSize(18).lineHeight(26)
            .fontWeight(FontWeight.Bold).fontColor(TripStyle.ink)
          if (this.step === ExampleStep.Compare) {
            Text(this.totals(index)).width('100%').fontSize(16).lineHeight(24)
              .fontWeight(FontWeight.Medium).fontColor(TripStyle.accent)
          } else {
            Text(this.stop(index).approach).width('100%').fontSize(15).lineHeight(23).fontColor(TripStyle.muted)
          }
        }.layoutWeight(1)
        if (this.step === ExampleStep.Compare && this.chosen === index) {
          Text('已选').fontSize(14).lineHeight(20).fontColor(TripStyle.accent)
        } else {
          TripIcon({ name: 'next', edge: 18, color: TripStyle.muted })
        }
      }.width('100%')
    }.width('100%').padding({ left: 10, right: 10, top: 14, bottom: 14 })
      .backgroundColor(this.step === ExampleStep.Compare && this.chosen === index ? TripStyle.soft : TripStyle.surface)
      .border({ width: 1, color: this.step === ExampleStep.Compare && this.chosen === index ? TripStyle.accent : TripStyle.surface })
      .borderRadius(TripStyle.radius)
      .accessibilityText(this.stop(index).name + '，' + (this.step === ExampleStep.Compare ?
        this.totals(index) + (this.chosen === index ? '，已选' : '，点按改选') : this.stop(index).approach))
      .onClick(() => this.choose(index))
  }

  @Builder
  planning() {
    if (this.step === ExampleStep.Park) {
      Text(this.story().situation).width('100%').fontSize(17).lineHeight(26).fontColor(TripStyle.ink)
    }
    this.option(0)
    this.option(1)
    if (this.step === ExampleStep.Compare) {
      Text(this.difference()).width('100%').fontSize(17).lineHeight(26).fontColor(TripStyle.accent)
        .fontWeight(FontWeight.Medium)
      Text(this.story().estimate).width('100%').fontSize(14).lineHeight(21).fontColor(TripStyle.muted)
    }
  }

  @Builder
  returning() {
    Text(this.story().returnQuestion).width('100%').fontSize(17).lineHeight(26).fontColor(TripStyle.ink)
    if (this.wrong) {
      TripNotice({ kind: 'warning', message: '从这里取不到车。你把车停在了' + this.stop(this.chosen).name + '，再选一次吧。' })
    } else {
      TripNotice({ message: '去程停在' + this.stop(this.chosen).name })
    }
    TripButton({ label: this.stop(1).pickup, icon: this.car ? 'train' : 'pin', kind: 'secondary', action: () => this.answer(1) })
    TripButton({ label: this.stop(0).pickup, icon: this.car ? 'walk' : 'pin', kind: 'secondary', action: () => this.answer(0) })
    TripLink({ label: '重新选停车点', icon: 'back', action: () => this.moveTo(ExampleStep.Compare) })
  }

  @Builder
  arrived() {
    Text(this.stop(this.chosen).returnRoute).width('100%').fontSize(17).lineHeight(26).fontColor(TripStyle.ink)
    Column({ space: 12 }) {
      Row({ space: 10 }) {
        TripIcon({ name: 'home' })
        Text('我的终点').fontSize(16).lineHeight(24).fontColor(TripStyle.muted).layoutWeight(1)
        Text('家').fontSize(18).lineHeight(26).fontWeight(FontWeight.Medium).fontColor(TripStyle.ink)
      }.width('100%').accessibilityGroup(true)
      Divider().color(TripStyle.line)
      Row({ space: 10 }) {
        TripIcon({ name: this.car ? 'car' : 'bike' })
        Text(this.car ? '汽车最后停到' : '电瓶车最后停到').fontSize(16).lineHeight(24)
          .fontColor(TripStyle.muted).layoutWeight(1)
        Text('家').fontSize(18).lineHeight(26).fontWeight(FontWeight.Medium).fontColor(TripStyle.ink)
      }.width('100%').accessibilityGroup(true)
    }.width('100%').padding(16).borderRadius(TripStyle.radius).backgroundColor(TripStyle.surface)
    TripLink({ label: '试试另一种停法', icon: 'route', action: () => this.choose(1 - this.chosen) })
  }

  build() {
    Column({ space: 12 }) {
      TripHeader({ title: '虚构示例', extraLabel: this.step === ExampleStep.Home ? '' : '跳过示例',
        extraAction: () => this.onExit() })
      Scroll(this.scroller) {
        Column({ space: 12 }) {
          Row({ space: 6 }) {
            this.vehicle(false)
            this.vehicle(true)
          }.width('100%').margin({ bottom: 4 })
          Text(this.heading()).width('100%').fontSize(23).lineHeight(32).fontWeight(FontWeight.Bold).fontColor(TripStyle.ink)
          if (this.step === ExampleStep.Park || this.step === ExampleStep.Compare) {
            this.planning()
          } else if (this.step === ExampleStep.Return) {
            this.returning()
          } else {
            this.arrived()
          }
        }.width('100%').padding({ bottom: 8 })
      }.width('100%').layoutWeight(1).align(Alignment.Top)
      if (this.step === ExampleStep.Compare) {
        TripButton({ label: '模拟返程取车', action: () => this.moveTo(ExampleStep.Return) })
      } else if (this.step === ExampleStep.Home) {
        TripButton({ label: '结束示例', action: () => this.onExit() })
      }
    }.width('100%').height('100%')
  }
}
