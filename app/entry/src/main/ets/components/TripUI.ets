// Native controls shared by planning, execution, recovery and data management.
// Minimum touch sizes, wrapping labels and semantic text keep large type usable.
export class TripStyle {
  static readonly bg: string = '#E4ECEA';
  static readonly surface: string = '#FFFFFF';
  static readonly ink: string = '#142D2A';
  static readonly muted: string = '#526762';
  static readonly accent: string = '#00695C';
  static readonly soft: string = '#CEE9E2';
  static readonly line: string = '#BACDC7';
  static readonly danger: string = '#A33126';
  static readonly warning: string = '#79500C';
  static readonly panel: string = '#D4E4DF';
  static readonly inset: number = 16;
  static readonly gap: number = 10;
  static readonly radius: number = 12;
}

// Icons are decorative. Interactive parents provide the full spoken label.
function glyph(name: string): Resource {
  switch (name) {
    case 'search': return $r('app.media.trip_search');
    case 'home': return $r('app.media.trip_home');
    case 'work': return $r('app.media.trip_work');
    case 'car': return $r('app.media.trip_car');
    case 'bike': return $r('app.media.trip_bike');
    case 'pin': return $r('app.media.trip_pin');
    case 'locate': return $r('app.media.trip_locate');
    case 'route': return $r('app.media.trip_route');
    case 'walk': return $r('app.media.trip_walk');
    case 'bus': return $r('app.media.trip_bus');
    case 'train': return $r('app.media.trip_train');
    case 'parking': return $r('app.media.trip_parking');
    case 'note': return $r('app.media.trip_note');
    case 'edit': return $r('app.media.trip_edit');
    case 'check': return $r('app.media.trip_check');
    case 'plus': return $r('app.media.trip_plus');
    case 'more': return $r('app.media.trip_more');
    case 'next': return $r('app.media.trip_next');
    case 'down': return $r('app.media.trip_down');
    case 'up': return $r('app.media.trip_up');
    case 'back': return $r('app.media.trip_back');
    case 'clock': return $r('app.media.trip_clock');
    case 'alert': return $r('app.media.trip_alert');
    case 'end': return $r('app.media.trip_end');
    case 'delete': return $r('app.media.trip_delete');
    case 'privacy': return $r('app.media.trip_privacy');
    case 'settings': return $r('app.media.trip_settings');
    default: return $r('app.media.trip_next');
  }
}

@Component
export struct TripIcon {
  @Prop name: string = '';
  @Prop edge: number = 22;
  @Prop color: string = TripStyle.accent;

  // Tint the white stroke, preserving the SVG's empty interior and alpha.
  // fillColor would turn the outlined parking sign and search lens into solids.
  private tint(): ColorFilter {
    const rgb = Number.parseInt(this.color.slice(1), 16);
    return new ColorFilter([
      ((rgb >> 16) & 255) / 255, 0, 0, 0, 0,
      0, ((rgb >> 8) & 255) / 255, 0, 0, 0,
      0, 0, (rgb & 255) / 255, 0, 0,
      0, 0, 0, 1, 0
    ]);
  }

  build() {
    Image(glyph(this.name)).width(this.edge).height(this.edge).colorFilter(this.tint())
      .objectFit(ImageFit.Contain).accessibilityLevel('no')
  }
}

@Component
export struct TripLink {
  @Prop label: string = '';
  @Prop icon: string = '';
  @Prop danger: boolean = false;
  @Prop available: boolean = true;
  @Prop spoken: string = '';
  action: () => void = () => {};

  private ink(): string {
    return !this.available ? TripStyle.muted : this.danger ? TripStyle.danger : TripStyle.accent;
  }
  build() {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 6 }) {
        if (this.icon) { TripIcon({ name: this.icon, edge: 18, color: this.ink() }) }
        Text(this.label).fontSize(15).lineHeight(22).fontWeight(FontWeight.Medium).fontColor(this.ink()).flexShrink(1)
      }
    }.padding({ left: 4, right: 4, top: 6, bottom: 6 }).backgroundColor('#00000000')
      .constraintSize({ minWidth: 44, minHeight: 44, maxWidth: '100%' }).enabled(this.available)
      .accessibilityText(this.spoken || this.label).onClick(() => { if (this.available) this.action(); })
  }
}

@Component
export struct TripFold {
  @Prop label: string = '';
  @Prop open: boolean = false;
  @Prop icon: string = '';
  action: () => void = () => {};

  build() {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 10 }) {
        if (this.icon) { TripIcon({ name: this.icon }) }
        Text(this.label).fontSize(16).lineHeight(24).fontWeight(FontWeight.Medium)
          .fontColor(TripStyle.ink).layoutWeight(1)
        TripIcon({ name: this.open ? 'up' : 'down', edge: 20, color: TripStyle.muted })
      }.width('100%')
    }.width('100%').padding({ top: 8, bottom: 8, left: 0, right: 0 }).constraintSize({ minHeight: 48 })
      .backgroundColor('#00000000').accessibilityText(this.label + (this.open ? '，已展开，点按收起' : '，已收起，点按展开'))
      .onClick(() => this.action())
  }
}

@Component
export struct TripButton {
  @Prop icon: string = '';
  @Prop label: string = '';
  @Prop kind: string = 'primary';
  @Prop available: boolean = true;
  action: () => void = () => {};

  private fill(): string {
    if (!this.available) return '#E6EBE9';
    if (this.kind === 'primary') return TripStyle.accent;
    if (this.kind === 'secondary') return TripStyle.soft;
    if (this.kind === 'endTrip') return '#FCECE9';
    if (this.kind === 'destructive') return TripStyle.danger;
    return '#00000000';
  }
  private ink(): string {
    if (!this.available) return TripStyle.muted;
    if (this.kind === 'primary' || this.kind === 'destructive') return TripStyle.surface;
    return this.kind === 'danger' || this.kind === 'endTrip' ? TripStyle.danger : TripStyle.accent;
  }
  build() {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 8 }) {
        if (this.icon) { TripIcon({ name: this.icon, edge: 21, color: this.ink() }) }
        Text(this.label).fontSize(16).fontWeight(FontWeight.Medium).fontColor(this.ink())
          .textAlign(TextAlign.Center).lineHeight(24).flexShrink(1)
      }.width('100%').justifyContent(FlexAlign.Center)
    }.width('100%').constraintSize({ minHeight: this.kind === 'primary' || this.kind === 'endTrip' ? 48 : 44 })
      .padding({ left: 12, right: 12, top: 8, bottom: 8 }).borderRadius(12)
      .backgroundColor(this.fill()).enabled(this.available).accessibilityText(this.label)
      .onClick(() => { if (this.available) this.action(); })
  }
}

@Component
export struct TripHeader {
  @Prop title: string = '';
  back?: () => void;
  @Prop extraLabel: string = '';
  extraAction?: () => void;

  build() {
    Row({ space: 10 }) {
      if (this.back !== undefined) {
        Button({ type: ButtonType.Normal }) {
          TripIcon({ name: 'back', edge: 24, color: TripStyle.ink })
        }.width(44).constraintSize({ minHeight: 44 }).padding(0).margin({ left: -10 })
          .backgroundColor('#00000000').accessibilityText('返回').onClick(() => this.back?.())
      }
      Text(this.title).layoutWeight(1).fontSize(22).lineHeight(31).fontWeight(FontWeight.Bold).fontColor(TripStyle.ink)
      if (this.extraLabel) {
        Button({ type: ButtonType.Normal }) {
          Text(this.extraLabel).fontSize(15).lineHeight(22).fontColor(TripStyle.accent)
        }.constraintSize({ minHeight: 44, minWidth: 44, maxWidth: '40%' }).padding(0)
          .backgroundColor('#00000000').accessibilityText(this.extraLabel).onClick(() => this.extraAction?.())
      }
    }.width('100%').constraintSize({ minHeight: 44 })
  }
}

@Component
export struct TripRouteSummary {
  @Prop text: string = '';

  build() {
    Scroll() {
      Text(this.text).fontSize(14).lineHeight(20).fontColor(TripStyle.ink).width('100%')
        .padding({ left: 10, right: 10, top: 6, bottom: 6 })
    }.width('100%').constraintSize({ maxHeight: '20%' }).backgroundColor(TripStyle.panel).borderRadius(12)
  }
}

// A location can arrive after the form is visible. Bind both display lines
// and the spoken text to the same live values, including an initially empty hint.
@Component
export struct TripPlaceField {
  @Prop label: string = '';
  @Prop value: string = '';
  @Prop hint: string = '';
  @Prop spoken: string = '';
  action: () => void = () => {};

  build() {
    Row({ space: 10 }) {
      Text(this.label).fontSize(15).lineHeight(22).fontColor(TripStyle.muted)
      Column({ space: 2 }) {
        Text(this.value).width('100%').fontSize(17).lineHeight(24).fontWeight(FontWeight.Medium).fontColor(TripStyle.ink)
        if (this.hint) {
          Text(this.hint).width('100%').fontSize(14).lineHeight(20).fontColor(TripStyle.muted)
        }
      }.layoutWeight(1)
      TripIcon({ name: 'next', edge: 18, color: TripStyle.muted })
    }.width('100%').constraintSize({ minHeight: 44 }).padding({ top: 4, bottom: 4 })
      .accessibilityGroup(true).accessibilityText(this.spoken || this.label + '，' + this.value + '，' + this.hint + '，点按更改').onClick(this.action)
  }
}

@Component
export struct TripRow {
  @Prop icon: string = '';
  @Prop selected: boolean = false;
  @Prop label: string = '';
  @Prop value: string = '';
  @Prop hint: string = '';
  @Prop available: boolean = true;
  action: () => void = () => {};

  build() {
    Row({ space: 10 }) {
      if (this.icon) { TripIcon({ name: this.icon, color: this.available ? TripStyle.accent : TripStyle.muted }) }
      Column({ space: 1 }) {
        Text(this.label).width('100%').fontSize(this.value ? 14 : 16).lineHeight(this.value ? 21 : 24)
          .fontColor(this.value ? TripStyle.muted : TripStyle.ink).fontWeight(this.value ? FontWeight.Regular : FontWeight.Medium)
        if (this.value) {
          Text(this.value).width('100%').fontSize(17).lineHeight(25).fontWeight(FontWeight.Medium).fontColor(TripStyle.ink)
        }
        if (this.hint) {
          Text(this.hint).width('100%').fontSize(14).lineHeight(21).fontColor(TripStyle.muted)
        }
      }.layoutWeight(1)
      if (this.selected) {
        Text('已选').fontSize(14).fontColor(TripStyle.accent)
        TripIcon({ name: 'check', edge: 20 })
      } else if (this.available) { TripIcon({ name: 'next', edge: 18, color: TripStyle.muted }) }
    }.width('100%').padding({ top: 8, bottom: 8 }).constraintSize({ minHeight: 44 })
      .accessibilityGroup(true).accessibilityText(this.label + ' ' + this.value + ' ' + this.hint + (this.selected ? '，已选' : ''))
      .enabled(this.available).onClick(() => { if (this.available) this.action(); })
  }
}

@Component
export struct TripNotice {
  @Prop message: string = '';
  @Prop kind: string = 'info';

  build() {
    Text(this.message).width('100%').fontSize(15).lineHeight(23).padding(10).borderRadius(10)
      .fontColor(this.kind === 'error' ? TripStyle.danger : this.kind === 'warning' ? TripStyle.warning : TripStyle.ink)
      .backgroundColor(this.kind === 'error' ? '#FCECE9' : this.kind === 'warning' ? '#FFF1D7' : TripStyle.soft)
  }
}
