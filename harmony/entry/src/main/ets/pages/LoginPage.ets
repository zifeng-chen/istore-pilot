import { common } from '@kit.AbilityKit';
import { display, LengthMetrics, router, window } from '@kit.ArkUI';
import { Api, ApiResult } from '../api/Api';
import { Session } from '../core/Session';
import { Tls } from '../core/Tls';
import { Demo } from '../core/Demo';
import { Snap } from '../core/Snap';
import { UI } from '../core/UIState';
import { SystemBar } from '../core/SystemBar';
import { T } from '../ui/Theme';

const DEFAULT_BASE: string = 'http://192.168.100.1:8443';

@Entry
@Component
struct LoginPage {
  @State host: string = DEFAULT_BASE;
  @State password: string = '';
  @State busy: boolean = false;
  @State err: string = '';
  @State probe: string = '';
  /** 是否勾选同意协议。审核要求使用前明确同意，不勾不登录 */
  @State agreed: boolean = false;
  @State safeTop: number = 0;

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    // 登录页是浅色底。从启动页（深绿底、白图标）跳过来时，状态栏图标还是白的，
    // 白压白看不见 —— 这里按当前色彩模式再校准一次
    SystemBar.sync(ctx);
    Session.init(ctx).then(() => Tls.init(ctx)).then(() => {
      // 上次填过的地址要带出来，省得每次重输 IP
      if (Session.base().length > 0) {
        this.host = Session.base();
      }
      this.agreed = Session.accepted();
    });
    this.safeTop = UI.safeTop;
    // 再从窗口量一次：冷启动直接进登录页时，Index 的 measureSafeArea 还没跑过，
    // UI.safeTop 可能是 0 / 旧值 —— 那样标题会钻到状态栏底下
    this.measureSafeTop(ctx);
  }

  onPageShow(): void {
    // 每次显示（含从帮助页返回）都校准一次：状态栏图标色是按窗口设的，
    // 不会随页面切换自动复原，上一页留下的颜色会带过来
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    if (ctx) {
      SystemBar.sync(ctx);
    }
  }

  private measureSafeTop(ctx: common.UIAbilityContext): void {
    window.getLastWindow(ctx).then((win: window.Window) => {
      const sys = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const d: number = display.getDefaultDisplaySync().densityPixels;
      if (d > 0 && sys.topRect.height > 0) {
        const vp: number = sys.topRect.height / d;
        this.safeTop = vp;
        UI.safeTop = vp;
      }
    }).catch(() => {
    });
  }

  /**
   * 进演示模式：不需要地址和密码，数据全部来自包内的示例。
   *
   * 协议勾选照样要：商店审核要求「使用前明确同意」，演示也是使用。
   */
  private async openDemo(): Promise<void> {
    if (!this.agreed) {
      this.err = '请先阅读并同意《用户协议》和《隐私政策》';
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    await Demo.init(ctx);
    if (!await Demo.enter(ctx)) {
      this.err = '演示数据缺失，请更新到最新版本';
      return;
    }
    // 演示态也给一个假令牌：Session.loggedIn() 用它决定进不进 App，
    // 真的请求一个都不会发出去（Api 层先拦了）
    await Session.signIn(ctx, 'demo', 'demo-mode', '演示模式');
    router.replaceUrl({ url: 'pages/Index' });
  }

  private openAgreement(kind: string): void {
    router.pushUrl({ url: 'pages/AgreementPage', params: { kind: kind } });
  }

  private async doLogin(): Promise<void> {
    if (this.busy) {
      return;
    }
    if (this.host.length === 0) {
      this.err = '请填写服务器地址';
      return;
    }
    if (this.password.length === 0) {
      this.err = '请填写密码';
      return;
    }
    if (!this.agreed) {
      this.err = '请先阅读并同意《用户协议》和《隐私政策》';
      return;
    }
    this.busy = true;
    this.err = '';
    this.probe = '';
    const appCtx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    await Session.accept(appCtx);

    const target: string = Session.normalize(this.host);
    this.host = target;
    try {
      const res: ApiResult = await Api.login(target, this.password);
      if (!res.ok) {
        this.err = res.error;
        this.busy = false;
        return;
      }
      const token: string = res.data.str('token', '');
      if (token.length === 0) {
        this.err = '服务器没有返回令牌';
        this.busy = false;
        return;
      }
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      // 换了服务器等于换了数据源，旧快照必须清掉，否则会先看到上一台路由的数字
      await Snap.clear(ctx);
      await Session.signIn(ctx, target, token, 'admin');
      router.replaceUrl({ url: 'pages/Index' });
    } catch (e) {
      this.err = '登录失败，请检查地址与网络';
    }
    this.busy = false;
  }

  private async doProbe(): Promise<void> {
    this.probe = '正在连接…';
    const res: ApiResult = await Api.ping(Session.normalize(this.host));
    if (res.ok) {
      // 只说「通了、Agent 在跑」，不报版本号。
      // 以前显示「Agent v0.19」这种裸版本，用户不知道是好是坏、也看不出
      // 和自己路由器上的 Agent 版本是否匹配 —— 对「连不连得上」这个动作
      // 没有帮助，反而制造疑问。
      this.probe = '连上了，Agent 正常响应';
    } else {
      this.probe = '连不上：' + res.error;
    }
  }

  build() {
    Column() {
      Column() {
        // 品牌区：用 App 自己的图标，不再拿「安全盾牌」顶替
        Column() {
          Image($r('app.media.app_icon'))
            .width(76)
            .height(76)
            .borderRadius(T.R_XL)
            .shadow({ radius: 18, color: $r('app.color.shadow_2'), offsetX: 0, offsetY: 5 });

          Text('iStore Pilot')
            .fontSize(T.fs(T.F_HERO))
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .margin({ top: 18 });

          Text('连接你的 iStoreOS 路由器')
            .fontSize(T.fs(T.F_BODY))
            .fontColor($r('app.color.text_secondary'))
            .margin({ top: 6 });
        }
        .alignItems(HorizontalAlign.Center)
        .width('100%')
        .margin({
          top: this.safeTop + 56,
          bottom: 36,
          left: UI.safeLeft,
          right: UI.safeRight
        });

        // 表单
        Column() {
          Text('服务器地址')
            .fontSize(T.fs(T.F_SUB))
            .fontColor($r('app.color.text_secondary'))
            .width('100%')
            .margin({ bottom: 6 });

          TextInput({ text: this.host, placeholder: DEFAULT_BASE })
            .type(InputType.URL)
            .height(48)
            .borderRadius(T.R_PILL)
            .backgroundColor($r('app.color.surface_sunken'))
            .fontSize(T.fs(T.F_BODY))
            .fontColor($r('app.color.text_primary'))
            .placeholderColor($r('app.color.text_tertiary'))
            .onChange((v: string) => {
              this.host = v;
              this.err = '';
              this.probe = '';
            });

          Text('登录密码')
            .fontSize(T.fs(T.F_SUB))
            .fontColor($r('app.color.text_secondary'))
            .width('100%')
            .margin({ top: 16, bottom: 6 });

          TextInput({ text: this.password, placeholder: '请输入密码' })
            .type(InputType.Password)
            .height(48)
            .borderRadius(T.R_PILL)
            .backgroundColor($r('app.color.surface_sunken'))
            .fontSize(T.fs(T.F_BODY))
            .fontColor($r('app.color.text_primary'))
            .placeholderColor($r('app.color.text_tertiary'))
            .enterKeyType(EnterKeyType.Go)
            .onChange((v: string) => {
              this.password = v;
              this.err = '';
            })
            .onSubmit(() => {
              this.doLogin();
            });

          if (this.err.length > 0) {
            Text(this.err)
              .fontSize(T.fs(T.F_SUB))
              .fontColor($r('app.color.danger'))
              .width('100%')
              .margin({ top: 10 });
          }
          if (this.probe.length > 0) {
            Text(this.probe)
              .fontSize(T.fs(T.F_SUB))
              .fontColor(this.probe.startsWith('已连接')
                ? $r('app.color.primary')
                : $r('app.color.text_secondary'))
              .width('100%')
              .margin({ top: 8 });
          }

          // 协议同意：审核要求「使用前明确同意」，两条协议都是本地页面，不跳外链
          Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center, space: { main: LengthMetrics.vp(4) } }) {
            Toggle({ type: ToggleType.Checkbox, isOn: this.agreed })
              .selectedColor($r('app.color.primary'))
              // 20 是 Material checkbox 的标准视觉尺寸；28 在一行小字旁边太抢眼
              .width(20)
              .height(20)
              .margin({ right: 6 })
              .onChange((on: boolean) => {
                this.agreed = on;
              });
            Text('我已阅读并同意')
              .fontSize(T.fs(T.F_TINY))
              .fontColor($r('app.color.text_secondary'));
            Text('《用户协议》')
              .fontSize(T.fs(T.F_TINY))
              .fontColor($r('app.color.primary'))
              .onClick(() => {
                this.openAgreement('terms');
              });
            Text('和')
              .fontSize(T.fs(T.F_TINY))
              .fontColor($r('app.color.text_secondary'));
            Text('《隐私政策》')
              .fontSize(T.fs(T.F_TINY))
              .fontColor($r('app.color.primary'))
              .onClick(() => {
                this.openAgreement('privacy');
              });
          }
          .width('100%')
          .margin({ top: 18 });

          Row({ space: 10 }) {
            Button('测试连接')
              .fontSize(T.fs(T.F_H2))
              .fontColor($r('app.color.text_primary'))
              .backgroundColor($r('app.color.surface_hi'))
              .borderRadius(T.R_PILL)
              .height(48)
              .layoutWeight(1)
              .onClick(() => {
                this.doProbe();
              });

            Button(this.busy ? '登录中…' : '登录')
              .fontSize(T.fs(T.F_H2))
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.hero_fg'))
              .backgroundColor($r('app.color.primary'))
              .borderRadius(T.R_PILL)
              .height(48)
              .layoutWeight(1.4)
              .enabled(!this.busy)
              .onClick(() => {
                this.doLogin();
              });
          }
          .width('100%')
          .margin({ top: 24 });

          // 第一次用的人卡在「路由器上还得先装东西」，入口放这里才有用
          Text('使用帮助：怎么装 Agent、怎么连上 →')
            .fontSize(T.fs(T.F_SUB))
            .fontColor($r('app.color.primary'))
            .width('100%')
            .textAlign(TextAlign.Center)
            .margin({ top: 16 })
            .onClick(() => {
              router.pushUrl({ url: 'pages/HelpPage' });
            });

          // 演示入口：没有路由器的人（评审、朋友、想先看看的人）不用卡在登录页。
          // 数据是打包在 App 里的示例，只读，不联网
          Text('没有路由器？先看看演示 →')
            .fontSize(T.fs(T.F_SUB))
            .fontColor($r('app.color.text_secondary'))
            .width('100%')
            .textAlign(TextAlign.Center)
            .constraintSize({ minHeight: 44 })
            .margin({ top: 4 })
            .onClick(() => {
              this.openDemo();
            });
        }
        .padding(20)
        .backgroundColor($r('app.color.surface'))
        .borderRadius(T.R_CARD)
        .border({ width: 0.7, color: $r('app.color.glass_stroke') });
      }
      .width('100%')
      .padding({ left: T.PAD, right: T.PAD });

      Blank();

      Text('与手机端共用同一个 Agent · 口令一致')
        .fontSize(T.fs(T.F_TINY))
        .fontColor($r('app.color.text_tertiary'))
        .margin({ bottom: 28 });
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.app_bg'));
  }
}
