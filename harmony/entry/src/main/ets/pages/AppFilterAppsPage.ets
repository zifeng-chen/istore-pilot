import { router } from '@kit.ArkUI';
import { promptAction } from '@kit.ArkUI';
import { Api, ApiResult } from '../api/Api';
import { J } from '../core/Json';
import { UI } from '../core/UIState';
import { Pal, T } from '../ui/Theme';
import { GlyphIcon } from '../ui/Comp';
import { Glyph } from '../ui/comp/Icons';

/** 一个可勾选的应用 */
interface AppItem {
  id: number;
  name: string;
}

/** 一个分类 */
interface AppCat {
  name: string;
  apps: AppItem[];
}

/**
 * 选择要过滤的应用。
 *
 * 和 Android 端同一套交互：分类是胶囊行，点开展开五列格子，
 * 格子上点一下切换勾选，右上角角标显示状态。
 *
 * 图标走 agent 的 /api/v1/appfilter/icon，用 http 拉字节再转 PixelMap：
 * 鸿蒙的 Image 不能给网络请求加 Authorization 头，只能自己取。
 */
@Entry
@ComponentV2
struct AppFilterAppsPage {
  @Local cats: AppCat[] = [];
  @Local selected: number[] = [];
  @Local expanded: string[] = [];
  @Local keyword: string = '';
  @Local loading: boolean = true;
  @Local err: string = '';
  @Local dirty: boolean = false;
  @Local topPad: number = 24;

  aboutToAppear(): void {
    this.topPad = UI.safeTop > 0 ? UI.safeTop + 2 : 24;
    this.load();
  }

  private ctx(): Context {
    return this.getUIContext().getHostContext() as Context;
  }

  private async load(): Promise<void> {
    this.loading = true;
    this.err = '';
    const r: ApiResult = await Api.getFresh(this.ctx(), '/api/v1/appfilter/apps');
    if (!r.ok) {
      this.loading = false;
      this.err = r.error;
      return;
    }
    const list: AppCat[] = [];
    const cs: J[] = r.data.arr('categories');
    for (let i = 0; i < cs.length; i++) {
      const appsJ: J[] = cs[i].arr('apps');
      const apps: AppItem[] = [];
      for (let k = 0; k < appsJ.length; k++) {
        apps.push({ id: appsJ[k].num('id', 0), name: appsJ[k].str('name', '') });
      }
      list.push({ name: cs[i].str('name', ''), apps: apps });
    }
    this.cats = list;

    const sel: number[] = [];
    const sj = r.data.arr('selected');
    for (let i = 0; i < sj.length; i++) {
      sel.push(Number(sj[i]));
    }
    this.selected = sel;
    this.loading = false;
  }

  private has(id: number): boolean {
    return this.selected.indexOf(id) >= 0;
  }

  private toggle(id: number): void {
    const next: number[] = [];
    for (let i = 0; i < this.selected.length; i++) {
      if (this.selected[i] !== id) {
        next.push(this.selected[i]);
      }
    }
    if (next.length === this.selected.length) {
      next.push(id);
    }
    this.selected = next;
    this.dirty = true;
  }

  private pickedOf(cat: AppCat): number {
    let n: number = 0;
    for (let i = 0; i < cat.apps.length; i++) {
      if (this.has(cat.apps[i].id)) {
        n++;
      }
    }
    return n;
  }

  private selectAll(cat: AppCat, on: boolean): void {
    const next: number[] = [];
    for (let i = 0; i < this.selected.length; i++) {
      const id: number = this.selected[i];
      let inCat: boolean = false;
      for (let k = 0; k < cat.apps.length; k++) {
        if (cat.apps[k].id === id) {
          inCat = true;
          break;
        }
      }
      if (!inCat) {
        next.push(id);
      }
    }
    if (!on) {
      for (let k = 0; k < cat.apps.length; k++) {
        next.push(cat.apps[k].id);
      }
    }
    this.selected = next;
    this.dirty = true;
    if (this.expanded.indexOf(cat.name) < 0) {
      const e: string[] = [];
      for (let i = 0; i < this.expanded.length; i++) {
        e.push(this.expanded[i]);
      }
      e.push(cat.name);
      this.expanded = e;
    }
  }

  private isOpen(name: string): boolean {
    return this.keyword.length > 0 || this.expanded.indexOf(name) >= 0;
  }

  private toggleOpen(name: string): void {
    const next: string[] = [];
    for (let i = 0; i < this.expanded.length; i++) {
      if (this.expanded[i] !== name) {
        next.push(this.expanded[i]);
      }
    }
    if (next.length === this.expanded.length) {
      next.push(name);
    }
    this.expanded = next;
  }

  private shown(cat: AppCat): AppItem[] {
    if (this.keyword.length === 0) {
      return cat.apps;
    }
    const k: string = this.keyword.toLowerCase();
    const out: AppItem[] = [];
    for (let i = 0; i < cat.apps.length; i++) {
      if (cat.apps[i].name.toLowerCase().indexOf(k) >= 0) {
        out.push(cat.apps[i]);
      }
    }
    return out;
  }

  private async save(): Promise<void> {
    if (!this.dirty) {
      router.back();
      return;
    }
    const body: Record<string, Object> = { 'apps': this.selected };
    const r: ApiResult = await Api.post(this.ctx(), '/api/v1/appfilter/apps', body);
    if (r.ok && r.data.bool('ok', false)) {
      promptAction.showToast({ message: '已保存 ' + this.selected.length.toString() + ' 个应用' });
      UI.backTick += 1;
      router.back();
    } else {
      promptAction.showToast({ message: r.ok ? '保存失败' : r.error });
    }
  }

  @Builder
  catRow(cat: AppCat) {
    Row({ space: 10 }) {
      Text(cat.name.length > 0 ? cat.name.substring(0, 1) : '·')
        .fontSize(T.fs(T.F_TINY))
        .fontColor(Pal.primary())
        .width(26)
        .height(26)
        .textAlign(TextAlign.Center)
        .borderRadius(8)
        .backgroundColor(Pal.alpha(Pal.primary(), 0.12))
      Text(cat.name + ' · ' + cat.apps.length.toString() + ' 个')
        .fontSize(T.fs(T.F_BODY))
        .fontColor($r('app.color.text_primary'))
        .layoutWeight(1)
      if (this.pickedOf(cat) > 0) {
        Text('已选 ' + this.pickedOf(cat).toString())
          .fontSize(T.fs(T.F_TINY))
          .fontColor(Pal.primary())
      }
      Text(this.pickedOf(cat) === cat.apps.length ? '取消' : '全选')
        .fontSize(T.fs(T.F_SUB))
        .fontColor(Pal.primary())
        .padding({ left: 10, right: 10 })
        .height(44)
        .textAlign(TextAlign.Center)
        .onClick(() => {
          this.selectAll(cat, this.pickedOf(cat) === cat.apps.length);
        })
      GlyphIcon({
        kind: this.isOpen(cat.name) ? Glyph.CHEVRON_DOWN : Glyph.CHEVRON_RIGHT,
        side: 16,
        color: Pal.textTertiary()
      })
    }
    .width('100%')
    .height(48)
    .padding({ left: 10, right: 10 })
    .borderRadius(14)
    .backgroundColor(Pal.alpha(Pal.primary(), this.isOpen(cat.name) ? 0.07 : 0.0))
    .border({
      width: this.isOpen(cat.name) ? 1 : 0,
      color: Pal.alpha(Pal.primary(), 0.35)
    })
    .onClick(() => {
      if (this.keyword.length === 0) {
        this.toggleOpen(cat.name);
      }
    })
  }

  @Builder
  appCell(app: AppItem) {
    Column() {
      Stack({ alignContent: Alignment.TopEnd }) {
        // 图标暂用应用名首字：鸿蒙 Image 不能给网络请求加 Authorization 头，
        // 拉 icon 得先下载再转 PixelMap，留到下一版补
        Text(app.name.length > 0 ? app.name.substring(0, 1) : '·')
          .fontSize(T.fs(T.F_BODY))
          .fontColor(Pal.primary())
          .width(44)
          .height(44)
          .textAlign(TextAlign.Center)
          .borderRadius(12)
          .backgroundColor(Pal.alpha(Pal.primary(), 0.1))
        Column()
          .width(15)
          .height(15)
          .borderRadius(8)
          .margin({ top: 1, right: 10 })
          .backgroundColor(this.has(app.id) ? Pal.primary() : Pal.alpha('#FFFFFF', 0.55))
          .border({ width: 1.5, color: Color.White })
      }
      .width(44)

      Text(app.name)
        .fontSize(T.fs(T.F_TINY))
        .fontColor($r('app.color.text_primary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ top: 6 })
    }
    .width('20%')
    .padding({ top: 8, bottom: 8 })
    .onClick(() => {
      this.toggle(app.id);
    })
  }

  build() {
    Column() {
      Row({ space: 6 }) {
        GlyphIcon({ kind: Glyph.BACK, side: 22, color: Pal.textPrimary() })
          .onClick(() => router.back())
        Text('选择应用')
          .fontSize(T.fs(T.F_H2))
          .fontColor($r('app.color.text_primary'))
        Blank()
        Text(this.dirty ? '保存' : '')
          .fontSize(T.fs(T.F_BODY))
          .fontColor(Pal.primary())
          .padding({ left: 12, right: 4 })
          .onClick(() => {
            this.save();
          })
      }
      .width('100%')
      .height(52)
      .padding({ left: 16, right: 16 })

      TextInput({ placeholder: '搜索应用', text: this.keyword })
        .height(40)
        .fontSize(T.fs(T.F_BODY))
        .borderRadius(10)
        .backgroundColor($r('app.color.surface'))
        .margin({ left: 16, right: 16, bottom: 8 })
        .onChange((v: string) => {
          this.keyword = v;
        })

      if (this.loading) {
        Text('读取中…').fontSize(T.fs(T.F_SUB)).fontColor($r('app.color.text_tertiary'))
          .margin({ top: 40 })
      } else if (this.err.length > 0) {
        Text(this.err).fontSize(T.fs(T.F_SUB)).fontColor($r('app.color.danger'))
          .margin({ top: 40 })
      } else {
        Scroll() {
          Column({ space: 8 }) {
            ForEach(this.cats, (cat: AppCat) => {
              if (this.shown(cat).length > 0) {
                this.catRow(cat)
                if (this.isOpen(cat.name)) {
                  Flex({ wrap: FlexWrap.Wrap }) {
                    ForEach(this.shown(cat), (app: AppItem) => {
                      this.appCell(app);
                    }, (app: AppItem) => app.id.toString())
                  }
                  .width('100%')
                  .padding({ bottom: 4 })
                }
              }
            }, (cat: AppCat) => cat.name)
          }
          .padding({ left: 16, right: 16, bottom: 20 })
        }
        .layoutWeight(1)
        .scrollBar(BarState.Off)
      }

      Row() {
        Text('已选 ' + this.selected.length.toString() + ' 个')
          .fontSize(T.fs(T.F_SUB))
          .fontColor($r('app.color.text_secondary'))
          .layoutWeight(1)
        Button('保存')
          .fontSize(T.fs(T.F_BODY))
          .height(40)
          .backgroundColor(Pal.primary())
          .fontColor(Color.White)
          .enabled(this.dirty)
          .opacity(this.dirty ? 1 : 0.45)
          .onClick(() => {
            this.save();
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 8, bottom: 12 })
    }
    .width('100%')
    .height('100%')
    .padding({ top: this.topPad })
    .backgroundColor($r('app.color.app_bg'))
  }
}
