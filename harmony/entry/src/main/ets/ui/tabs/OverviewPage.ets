import { common } from '@kit.AbilityKit';
import { router } from '@kit.ArkUI';
import { Api, ApiResult } from '../../api/Api';
import { Demo } from '../../core/Demo';
import { J } from '../../core/Json';
import { UI, UIState } from '../../core/UIState';
import { Fmt } from '../../util/Fmt';
import { Bp } from '../Breakpoint';
import { Pal, T } from '../Theme';
import { Card, CardHeader, CardTitle, GlyphIcon, Hairline, HeroStat, Kv, Pill } from '../Comp';
import { Glyph } from '../comp/Icons';
import { TrendChart } from '../comp/TrendChart';
import { PortTile } from '../comp/PortTile';

interface PortVM {
  name: string;
  role: string;
  up: boolean;
  speedMbps: number;
  speedText: string;
  rx: number;
  tx: number;
  rxText: string;
  txText: string;
  rxTotal: number;
  txTotal: number;
  mac: string;
  hist: number[];
}

/**
 * 概览页。手机单列、平板双列。
 *
 * 双列不是「把手机版拉宽」，而是重新分组：
 *   左列放「现在怎么样」—— 结论卡 + 实时流量曲线
 *   右列放「里面装了什么」—— 负载三环 + 网口 + 机器
 * 这样平板横屏时第一屏能同时看到曲线和三环，不用上下滚。
 *
 * 所有卡片都抽成 @Builder，两种布局共用同一份实现 ——
 * 否则改一个数字要改两处，迟早两边长得不一样。
 */
@ComponentV2
export struct OverviewPage {
  @Local hostname: string = '';
  @Local model: string = '';
  @Local kernel: string = '';
  @Local osVersion: string = '';
  @Local uptime: string = '';
  @Local cpuPct: number = 0;
  @Local memPct: number = 0;
  @Local diskPct: number = 0;
  @Local cpuText: string = '—';
  @Local memText: string = '—';
  @Local diskText: string = '—';
  @Local temp: string = '';
  @Local tempWarm: boolean = false;
  @Local load1: string = '—';
  /** 进程 运行中 / 总数 —— 不是线程数，别按线程理解 */
  @Local procs: string = '—';
  @Local rxNow: string = '—';
  @Local txNow: string = '—';
  @Local rxTotal: string = '—';
  /** 峰值：图表右上角那个数，和安卓一样按窗口内最大速率算 */
  @Local peakText: string = '—';
  @Local txTotal: string = '—';
  @Local wanUp: boolean = false;
  @Local wanProto: string = '';
  @Local onlineCount: number = 0;
  /** 设备数至少成功取到过一次；false 时才显示「—」，而不是把 0 台当成未知 */
  @Local devicesKnown: boolean = false;
  @Local wanIp: string = '—';
  @Local wanGw: string = '—';
  @Local wanDns: string = '—';
  @Local wanUpSec: number = 0;
  @Local memDetail: string = '';
  @Local diskDetail: string = '';
  @Local ports: PortVM[] = [];
  @Local downHist: number[] = [];
  @Local upHist: number[] = [];
  @Local loaded: boolean = false;
  @Local verdict: string = '';
  /** 最近一次 overview 取数失败：界面上的数字是缓存，要如实告诉用户 */
  @Local stale: boolean = false;
  @Local winW: number = 360;
  /** 测速组件状态：absent / stopped / ready / unknown */
  @Local spState: string = 'unknown';
  @Local spPing: number = 0;
  @Local spDown: number = 0;
  @Local spUp: number = 0;
  /** 取不到数时显示的一行诊断信息（正常有数时不显示） */
  @Local spDiag: string = '';
  /** 轮询退避：失败后间隔翻倍（最多 60 秒），成功立刻复位 */
  private pollDelay: number = 5000;
  private nextPollAt: number = 0;
  /** 下拉刷新：Refresh 组件要求绑一个布尔，松手后由代码收回去 */
  @Local pulling: boolean = false;
  /** 网口详情弹层：点某个口看累计收发与 MAC */
  @Local showPort: boolean = false;
  @Local portIdx: number = -1;

  @Local ui: UIState = UI;
  @Local tab: number = UI.tab;

  private timer: number = -1;
  private liveTimer: number = -1;
  /** 运行时长的走秒器：5 秒轮询只校准基准，中间靠它一秒一跳 */
  private upTimer: number = -1;
  private upBase: number = 0;
  private upAt: number = 0;

  aboutToAppear(): void {
    this.winW = this.ui.winW;
    this.refreshAll(true);
    if (this.tab === 0) {
      this.startPoll();
    }
  }

  aboutToDisappear(): void {
    this.stopPoll();
  }

  @Monitor('ui.winW')
  onWidth(): void {
    this.winW = this.ui.winW;
  }

  @Monitor('ui.tab')
  onTab(): void {
    this.tab = this.ui.tab;
    if (this.tab === 0) {
      this.startPoll();
      this.refreshAll(false);
    } else {
      this.stopPoll();
    }
  }

  private startPoll(): void {
    this.stopPoll();
    // 概览 5 秒、流量 3 秒：流量要够密曲线才有意义，系统指标没必要那么勤
    this.timer = setInterval(() => {
      // 退避期间什么都不做：定时器照跑，但请求不发
      if (Date.now() < this.nextPollAt) {
        return;
      }
      this.refreshAll(false);
    }, 5000);
    this.liveTimer = setInterval(() => {
      this.refreshTraffic(true);
    }, 3000);
    this.upTimer = setInterval(() => {
      this.tickUptime();
    }, 1000);
  }

  /** 运行时长按秒跳，轮询来的基准值 5 秒才更新一次 */
  private tickUptime(): void {
    if (this.upBase <= 0) {
      return;
    }
    this.uptime = Fmt.uptime(this.upBase + Math.floor((Date.now() - this.upAt) / 1000));
  }

  private stopPoll(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
    if (this.liveTimer >= 0) {
      clearInterval(this.liveTimer);
      this.liveTimer = -1;
    }
    if (this.upTimer >= 0) {
      clearInterval(this.upTimer);
      this.upTimer = -1;
    }
  }

  private ctx(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  /** 下拉一次：等接口回来再收起转圈，中途不能提前松手，否则看着像没刷新 */
  private async pull(): Promise<void> {
    this.pulling = true;
    await this.refreshAll(false);
    await this.refreshTraffic(false);
    this.pulling = false;
  }

  private rail(): boolean {
    return Bp.rail(this.winW);
  }

  /** 测速状态：只是一次本地 socket 探测，5 秒一次不会有负担 */
  /** 从测速页返回：立刻重取一次，不用等 5 秒轮询 */
  @Monitor('ui.backTick')
  onBackTick(): void {
    this.refreshSpeed(this.ctx());
  }

  private async refreshSpeed(ctx: Context): Promise<void> {
    const t: string = Date.now().toString();
    let diag: string = '';

    // 先读历史：历史列表在测速页是能正常渲染的，说明这条路一定通
    const h: ApiResult = await Api.getFresh(ctx, '/api/v1/speedtest/history?t=' + Date.now().toString());
    if (h.ok) {
      const rows: J[] = h.data.arr('rows');
      diag += 'h' + rows.length.toString();
      if (rows.length > 0) {
        this.spPing = rows[0].num('ping', 0);
        this.spDown = rows[0].num('down', 0);
        this.spUp = rows[0].num('up', 0);
      }
    } else {
      diag += 'h!' + h.code.toString();
    }

    const r: ApiResult = await Api.getFresh(ctx, '/api/v1/speedtest/status?t=' + Date.now().toString());
    if (r.ok) {
      this.spState = r.data.str('state', 'unknown');
      diag += ' s' + this.spState;
    } else {
      diag += ' s!' + r.code.toString();
    }
    const dd: Date = new Date();
    this.spDiag = diag + ' ' + dd.getHours().toString().padStart(2, '0')
      + ':' + dd.getMinutes().toString().padStart(2, '0');
  }

  private async refreshAll(withCache: boolean): Promise<void> {
    const ctx = this.ctx();
    this.refreshSpeed(ctx);
    if (withCache) {
      const c: ApiResult = await Api.peek(ctx, '/api/v1/overview');
      if (c.ok) {
        this.applyOverview(c.data);
      }
      const ct: ApiResult = await Api.peek(ctx, '/api/v1/traffic');
      if (ct.ok) {
        this.applyTraffic(ct.data);
      }
    }
    const r: ApiResult = await Api.get(ctx, '/api/v1/overview');
    if (r.ok) {
      this.applyOverview(r.data);
      this.stale = false;
      // 成功即复位：避免一次抖动把轮询永久拖慢
      this.pollDelay = 5000;
      this.nextPollAt = 0;
    } else {
      this.pollDelay = Math.min(this.pollDelay * 2, 60000);
      this.nextPollAt = Date.now() + this.pollDelay;
      // 断网/路由器挂了时，下面这些数字全是上一次的快照 —— 顶部必须说清楚，
      // 否则用户看到「运行正常 + 3 天在线」会以为是真的。
      // 注意 verdict 只在 applyOverview 里算，失败分支必须自己重算一次，
      // 否则状态行永远停在初始的「正在读取…」
      this.stale = true;
      this.verdict = this.buildVerdict();
    }
    await this.refreshTraffic(false);

    // 在线设备数：概览接口里没有，单独问一次（安卓 hero 的第三栏也是这么来的）。
    // 失败时**保留上一次的值** —— 之前只在成功时赋值，网络一抖就永远是初始的 0，
    // 界面上就是一条永远的「—」。
    const dv: ApiResult = await Api.get(ctx, '/api/v1/devices');
    if (dv.ok) {
      this.onlineCount = dv.data.obj('summary').num('online', 0);
      this.devicesKnown = true;
    }
    this.loaded = true;
  }

  private async refreshTraffic(append: boolean): Promise<void> {
    const r: ApiResult = await Api.get(this.ctx(), '/api/v1/traffic');
    if (!r.ok) {
      return;
    }
    this.applyTraffic(r.data);
    if (append) {
      this.pushPoint(this.lastRx, this.lastTx);
    }
  }

  private lastRx: number = 0;
  private lastTx: number = 0;

  private applyTraffic(j: J): void {
    const wan: J = j.obj('wan');
    this.lastRx = wan.num('rx_bps', 0);
    this.lastTx = wan.num('tx_bps', 0);
    this.rxNow = Fmt.bps(this.lastRx);
    this.txNow = Fmt.bps(this.lastTx);
    this.rxTotal = Fmt.bytes(wan.num('rx_total', 0));
    this.txTotal = Fmt.bytes(wan.num('tx_total', 0));

    // /traffic 里的 ports 是实时的，用它刷新每口的当前速率；
    // 累计值和 mac 沿用 overview 里那份（两边字段一致，重算也没差）
    const list: J[] = j.arr('ports');
    for (let i = 0; i < list.length; i++) {
      const p: J = list[i];
      this.updatePort(p);
    }
  }

  private pushPoint(rx: number, tx: number): void {
    let d: number[] = this.downHist.slice();
    d.push(rx);
    while (d.length > 40) {
      d.shift();
    }
    this.downHist = d;

    let u: number[] = this.upHist.slice();
    u.push(tx);
    while (u.length > 40) {
      u.shift();
    }
    this.upHist = u;

    // 峰值跟着窗口走：取两条线的最大值，和趋势图自己的量程口径一致
    let peak: number = 0;
    for (let i = 0; i < d.length; i++) {
      peak = Math.max(peak, d[i]);
    }
    for (let i = 0; i < u.length; i++) {
      peak = Math.max(peak, u[i]);
    }
    this.peakText = Fmt.bps(peak);
  }

  /** 按名字更新单个网口：不存在就补一条，趋势线保留最近 32 个点 */
  private updatePort(p: J): void {
    const name: string = p.str('name', '');
    if (name.length === 0) {
      return;
    }
    const rows: PortVM[] = this.ports.slice();
    let idx: number = -1;
    for (let i = 0; i < rows.length; i++) {
      if (rows[i].name === name) {
        idx = i;
        break;
      }
    }
    const rx: number = p.num('rx_bps', 0);
    const tx: number = p.num('tx_bps', 0);
    const hist: number[] = idx >= 0 ? rows[idx].hist.slice() : [];
    hist.push(rx + tx);
    while (hist.length > 32) {
      hist.shift();
    }
    const vm: PortVM = {
      name: name,
      role: p.str('role', ''),
      up: p.bool('up', false),
      speedMbps: p.num('speed_mbps', 0),
      speedText: Fmt.speed(p.num('speed_mbps', 0)),
      rx: rx,
      tx: tx,
      rxText: Fmt.shortBps(rx),
      txText: Fmt.shortBps(tx),
      rxTotal: p.num('rx_total', 0),
      txTotal: p.num('tx_total', 0),
      mac: p.str('mac', ''),
      hist: hist
    };
    if (idx >= 0) {
      rows[idx] = vm;
    } else {
      rows.push(vm);
    }
    // WAN 排最前，其余按接口名 —— 每次重排，插拔网卡后顺序也稳定
    rows.sort((a: PortVM, b: PortVM) => {
      const wa: number = a.role === 'wan' ? 0 : 1;
      const wb: number = b.role === 'wan' ? 0 : 1;
      if (wa !== wb) {
        return wa - wb;
      }
      return a.name < b.name ? -1 : (a.name > b.name ? 1 : 0);
    });
    this.ports = rows;
  }

  private applyOverview(j: J): void {
    const board: J = j.obj('board');
    const cpu: J = j.obj('cpu');
    const mem: J = j.obj('memory');
    const load: J = j.obj('load');
    const net: J = j.obj('network');
    const wan: J = net.obj('wan');

    this.hostname = board.str('hostname', 'iStoreOS');
    this.model = cpu.str('model', board.str('model', ''));
    this.kernel = board.str('kernel', '');
    this.osVersion = board.str('version', '');
    this.upBase = j.num('uptime', 0);
    this.upAt = Date.now();
    this.uptime = Fmt.uptime(this.upBase);
    this.load1 = load.num('load1', 0).toFixed(2);
    const run: number = load.num('procs_running', 0);
    const all: number = load.num('procs_total', 0);
    this.procs = all > 0 ? ('进程 ' + run.toString() + ' / ' + all.toString()) : '进程 —';

    this.cpuPct = cpu.num('percent', 0) / 100;
    this.cpuText = cpu.num('percent', 0).toFixed(0) + '%';

    this.memPct = mem.num('percent', 0) / 100;
    this.memText = mem.num('percent', 0).toFixed(0) + '%';
    this.memDetail = Fmt.bytes(mem.num('used', 0)) + ' / ' + Fmt.bytes(mem.num('total', 0));

    // 磁盘取容量最大的那个挂载点：overlay 只有 2G，跟装了多少东西没多少关系
    const disks: J[] = j.arr('storage');
    let bestPct: number = 0;
    let bestTotal: number = -1;
    let bestFree: number = 0;
    for (let i = 0; i < disks.length; i++) {
      const total: number = disks[i].num('total', 0);
      if (total > bestTotal) {
        bestTotal = total;
        bestPct = disks[i].num('percent', 0);
        bestFree = disks[i].num('free', 0);
      }
    }
    this.diskPct = bestPct / 100;
    this.diskText = bestPct.toFixed(0) + '%';
    this.diskDetail = Fmt.bytes(bestFree) + ' 可用';

    // 温度优先取 CPU 封装温度，acpitz 那路是主板环境温度，参考价值低
    const temps: J[] = j.arr('temperature');
    let celsius: number = 0;
    for (let i = 0; i < temps.length; i++) {
      const label: string = temps[i].str('label', '');
      if (label.indexOf('pkg') >= 0 || label.indexOf('core') >= 0) {
        celsius = temps[i].num('celsius', 0);
        break;
      }
    }
    if (celsius <= 0 && temps.length > 0) {
      celsius = temps[0].num('celsius', 0);
    }
    this.temp = Fmt.temp(celsius);
    this.tempWarm = celsius >= 65;

    this.wanUp = wan.bool('up', false);
    this.wanProto = wan.str('proto', '').toUpperCase();
    // wan.ipv4 是数组，直接 str() 会得到 [object Object]；用服务端拼好的文本
    this.wanIp = wan.str('ipv4_text', '—');
    this.wanGw = wan.str('gateway', '—');
    const dnsList: string[] = wan.strs('dns');
    this.wanDns = dnsList.length === 0 ? '自动' : dnsList.join('  ');
    this.wanUpSec = wan.num('uptime', 0);

    const list: J[] = net.arr('ports');
    for (let i = 0; i < list.length; i++) {
      this.updatePort(list[i]);
    }

    this.verdict = this.buildVerdict();
  }

  /** 一句话结论：先说好不好，再说为什么 */
  private buildVerdict(): string {
    if (this.stale) {
      return '连不上路由器 · 显示的是缓存';
    }
    if (!this.wanUp) {
      return '外网没有连上';
    }
    if (this.cpuPct >= 0.85) {
      return 'CPU 占用偏高';
    }
    if (this.memPct >= 0.9) {
      return '内存快用满了';
    }
    if (this.tempWarm) {
      return '温度有点高';
    }
    return '路由器运行正常';
  }

  private onlinePorts(): number {
    let n: number = 0;
    for (let i = 0; i < this.ports.length; i++) {
      if (this.ports[i].up) {
        n++;
      }
    }
    return n;
  }

  /** 网口两列排布时按行切：ArkTS 里嵌套 ForEach 做算术比 Grid 定高更稳 */
  private portRows(): number[] {
    const n: number = this.ports.length;
    const cols: number = 2;
    const rows: number[] = [];
    for (let i = 0; i < Math.ceil(n / cols); i++) {
      rows.push(i);
    }
    return rows;
  }

  private portIndex(row: number, col: number): number {
    return row * 2 + col;
  }

  build() {
    Column() {
      // 大标题固定在滚动区外：跟着列表一起滚走的话，划到下面就没有「这是哪一页」了
      Text('概览')
        .fontSize(T.fs(T.F_TITLE))
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
        .width('100%')
        .padding({
          left: this.rail() ? T.PAD_WIDE : T.PAD,
          right: this.rail() ? T.PAD_WIDE : T.PAD,
          top: 8,
          bottom: 10
        });

      Refresh({ refreshing: $$this.pulling }) {
        Scroll() {
          Column() {
            if (this.rail()) {
              Row({ space: Bp.gap(this.winW) }) {
                Column() {
                  this.heroCard();
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start);

                Column() {
                  this.ringCard();
                  this.wanCard();
                  this.portCard();
                  this.speedCard();
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start);
              }
              .width('100%')
              .alignItems(VerticalAlign.Top);
            } else {
              Column() {
                this.heroCard();
                this.ringCard();
                this.wanCard();
                this.portCard();
                this.speedCard();
              }
              .width('100%');
            }

            Row().width('100%').height(24);
          }
          .width('100%')
          .alignItems(HorizontalAlign.Center)
          .padding({
            left: this.rail() ? T.PAD_WIDE : T.PAD,
            right: this.rail() ? T.PAD_WIDE : T.PAD,
            top: 2
          });
        }
        .width('100%')
        .height('100%')
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
        .align(Alignment.Top);
      }
      .layoutWeight(1)
      .width('100%')
      .onRefreshing(() => {
        this.pull();
      });
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.app_bg'))
    .bindSheet($$this.showPort, this.portSheet(), {
      height: 420,
      dragBar: true,
      showClose: false,
      backgroundColor: $r('app.color.app_bg'),
      onDisappear: () => {
        this.showPort = false;
      }
    });
  }

  /** 单个网口的详情：当前速率 + 累计收发 + MAC */
  @Builder
  portSheet() {
    Column() {
      Row() {
        Column() {
          Text(this.portIdx >= 0 && this.portIdx < this.ports.length
            ? this.ports[this.portIdx].name : '网口')
            .fontSize(T.fs(T.F_H1))
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'));
          Text(this.portIndexText())
            .fontSize(T.fs(T.F_TINY))
            .fontColor($r('app.color.text_secondary'))
            .margin({ top: 3 });
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1);

        Stack() {
          Stack() {
            GlyphIcon({ kind: Glyph.CLOSE, color: Pal.textSecondary(), side: 14, lineWidth: 2.1 });
          }
          .width(30)
          .height(30)
          .borderRadius(T.R_XS)
          .backgroundColor($r('app.color.surface_hi'));
        }
        .width(44)
        .height(44)
        .accessibilityText('关闭')
        .onClick(() => {
          this.showPort = false;
        });
      }
      .width('100%')
      .alignItems(VerticalAlign.Center);

      if (this.portIdx >= 0 && this.portIdx < this.ports.length) {
        Column() {
          Kv({ label: '状态', value: this.ports[this.portIdx].up ? '已连接' : '未连接' });
          Hairline({ indent: 0 });
          Kv({ label: '协商速率', value: this.ports[this.portIdx].up
            ? this.ports[this.portIdx].speedText : '—' });
          Hairline({ indent: 0 });
          Kv({ label: '当前下行', value: '↓ ' + this.ports[this.portIdx].rxText });
          Hairline({ indent: 0 });
          Kv({ label: '当前上行', value: '↑ ' + this.ports[this.portIdx].txText });
          Hairline({ indent: 0 });
          Kv({ label: '累计下行', value: Fmt.bytes(this.ports[this.portIdx].rxTotal) });
          Hairline({ indent: 0 });
          Kv({ label: '累计上行', value: Fmt.bytes(this.ports[this.portIdx].txTotal) });
          Hairline({ indent: 0 });
          Kv({ label: 'MAC', value: Fmt.orDash(this.ports[this.portIdx].mac) });
        }
        .width('100%')
        .padding({ top: 14 });
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 18, right: 18, top: 8 });
  }

  private portIndexText(): string {
    if (this.portIdx < 0 || this.portIdx >= this.ports.length) {
      return '';
    }
    const role: string = this.ports[this.portIdx].role;
    const roleText: string = role === 'wan' ? 'WAN 口' : (role === 'lan' ? 'LAN 口' : '物理网口');
    return roleText + ' · 第 ' + (this.portIdx + 1).toString() + ' / '
      + this.ports.length.toString() + ' 个';
  }

  // ================================================================ 卡片

  @Builder
  heroCard() {
    Column() {
      // 顶部一行：状态点 + 一句话结论 + 系统版本胶囊（与安卓 Ui.gradient 那段一一对应）
      Row() {
        Row()
          .width(7)
          .height(7)
          .borderRadius(4)
          .backgroundColor(this.stale ? Pal.warn() : $r('app.color.hero_fg'))
          .margin({ right: 7 });
        Text(this.verdict.length > 0 ? this.verdict : '正在读取…')
          .fontSize(T.fs(T.F_SUB))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.hero_fg'))
          .maxLines(1);
        Blank();
        // 演示模式下这里换成「演示数据」：审核员第一眼就知道不是真机，
        // 也不会去追「为什么版本号和我的路由器不一样」
        Text(Demo.isOn() ? '演示数据' : 'iStoreOS ' + Fmt.orDash(this.osVersion))
          .fontSize(T.fs(T.F_TINY))
          .fontColor($r('app.color.hero_fg'))
          .padding({ left: 8, right: 8, top: 3, bottom: 3 })
          .borderRadius(T.R_PILL)
          .backgroundColor(Pal.heroStroke());
      }
      .width('100%')
      .alignItems(VerticalAlign.Center);

      // 大字是主机名 —— 安卓那边也是「机器叫什么」，结论在上一行
      // Column 默认 alignItems 是 Center，不写 width/textAlign 就会整行居中 ——
      // 截图里主机名和内核那行就是飘在中间的
      Text(this.hostname)
        .fontSize(T.fs(T.F_HERO))
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.hero_fg'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Start)
        .width('100%')
        .margin({ top: 12 });

      Text('内核 ' + Fmt.orDash(this.kernel) + ' · 在线 ' + this.uptime)
        .fontSize(T.fs(T.F_SUB))
        .fontColor($r('app.color.hero_fg_soft'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Start)
        .width('100%')
        .margin({ top: 5 });

      // 0.7 的分隔线：渐变底上不能用 divider 色，得用 on-primary 的透明版
      Row()
        .width('100%')
        .height(1)
        .backgroundColor(Pal.heroStroke())
        .margin({ top: 14, bottom: 12 });

      // 三段直接内联、各读一次状态：@Builder 按值传参不会跟着刷新，
      // 之前把数值当参数传进去，界面上永远停在「—」
      Row() {
        Column() {
          Text('当前下行')
            .fontSize(T.fs(T.F_TINY))
            .fontColor($r('app.color.hero_fg_soft'))
            .maxLines(1)
            .width('100%')
            .textAlign(TextAlign.Start);
          Text(this.rxNow)
            .fontSize(T.fs(T.F_H1))
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.hero_fg'))
            .fontFeature("\"tnum\" on")
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .textAlign(TextAlign.Start)
            .margin({ top: 5 });
        }
        .width('33.3%')
        .alignItems(HorizontalAlign.Start)

        Column() {
          Text('当前上行')
            .fontSize(T.fs(T.F_TINY))
            .fontColor($r('app.color.hero_fg_soft'))
            .maxLines(1)
            .width('100%')
            .textAlign(TextAlign.Center);
          Text(this.txNow)
            .fontSize(T.fs(T.F_H1))
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.hero_fg'))
            .fontFeature("\"tnum\" on")
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .textAlign(TextAlign.Center)
            .margin({ top: 5 });
        }
        .width('33.4%')
        .alignItems(HorizontalAlign.Center)

        Column() {
          Text('在线设备')
            .fontSize(T.fs(T.F_TINY))
            .fontColor($r('app.color.hero_fg_soft'))
            .maxLines(1)
            .width('100%')
            .textAlign(TextAlign.End);
          Text(this.devicesKnown ? this.onlineCount.toString() : '—')
            .fontSize(T.fs(T.F_H1))
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.hero_fg'))
            .fontFeature("\"tnum\" on")
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .textAlign(TextAlign.End)
            .margin({ top: 5 });
        }
        .width('33.3%')
        .alignItems(HorizontalAlign.End)
      }
      .width('100%');

      // 趋势图并进 hero（与安卓一致）：网快不快是同一件事，
      // 拆成下面另一张卡看得来回对照
      Column() {
        Row() {
          Text('流量趋势 · 最近 2 分钟')
            .fontSize(T.fs(T.F_TINY))
            .fontColor($r('app.color.hero_fg_soft'))
            .layoutWeight(1);
          Text('峰值 ' + this.peakText)
            .fontSize(T.fs(T.F_TINY))
            .fontColor($r('app.color.hero_fg_soft'));
        }
        .width('100%');

        TrendChart({
          down: this.downHist,
          up: this.upHist,
          chartHeight: Bp.chartH(this.winW, 82)
        })
          .margin({ top: 8 });

        // 图例：颜色必须和曲线一致，否则等于没有
        Row({ space: 12 }) {
          this.heroLegend('下载', Pal.primaryBright());
          this.heroLegend('上传', Pal.warn());
        }
        .width('100%')
        .margin({ top: 8 });
      }
      .width('100%')
      .margin({ top: 14 });
    }
    .width('100%')
    .padding({ left: T.PAD_WIDE, right: T.PAD_WIDE, top: 18, bottom: 18 })
    .borderRadius(T.R_CARD)
    .linearGradient({
      angle: 135,
      colors: [[Pal.heroFrom(), 0.0], [Pal.heroTo(), 1.0]]
    })
    .border({ width: 0.7, color: $r('app.color.hero_stroke') })
    .margin({ bottom: this.rail() ? Bp.gap(this.winW) : T.GAP });
  }

  /** hero 里的小图例：一个色点 + 文字 */
  @Builder
  heroLegend(label: string, color: string) {
    Row({ space: 6 }) {
      Row()
        .width(8)
        .height(8)
        .borderRadius(4)
        .backgroundColor(color);
      Text(label)
        .fontSize(T.fs(T.F_TINY))
        .fontColor($r('app.color.hero_fg_soft'));
    }
    .alignItems(VerticalAlign.Center);
  }

  @Builder
  ringCard() {
    Card({ gapTop: 0, gapBottom: this.rail() ? Bp.gap(this.winW) : T.GAP }) {
      CardTitle({ glyph: Glyph.SYSTEM_LOAD, title: '系统负载', sub: 'CPU · 内存 · 磁盘' }) {
        Text('负载 ' + this.load1)
          .fontSize(T.fs(T.F_TINY))
          .fontColor($r('app.color.text_secondary'));
      }
      MeterRow({
        label: 'CPU',
        ratio: this.cpuPct,
        value: this.cpuText,
        detail: this.procs
          + (this.temp.length > 0 && this.temp !== '—' ? ' · ' + this.temp : '')
      })
      MeterRow({ label: '内存', ratio: this.memPct, value: this.memText, detail: this.memDetail })
      MeterRow({ label: '磁盘', ratio: this.diskPct, value: this.diskText, detail: this.diskDetail })
    }
  }

  /** 宽带连接：四项关键信息 + 网络设置入口（安卓概览里也是独立一张） */
  @Builder
  speedCard() {
    Card({ gapTop: 0, gapBottom: this.rail() ? Bp.gap(this.winW) : T.GAP }) {
      CardTitle({ glyph: Glyph.DOWNLOAD_SPEED, title: '网络测速',
        sub: this.spState === 'absent' ? '未安装测速组件'
          : (this.spDown > 0 ? '最近一次 · ' + this.spPing.toFixed(0) + ' ms'
            : 'FastNet · 还没测过') }) {
        Pill({
          text: this.spState === 'absent' ? '未安装' : '可用',
          tone: this.spState === 'absent' ? Pal.textSecondary() : Pal.ok()
        });
      }

      Row({ space: 8 }) {
        Column({ space: 1 }) {
          Text('下行')
            .fontSize(T.fs(T.F_TINY))
            .fontColor($r('app.color.text_secondary'));
          Row() {
            Text(this.spDown > 0 ? this.spDown.toFixed(1) : '—')
              .fontSize(T.fs(T.F_H2))
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'));
            Text('Mbps')
              .fontSize(T.fs(T.F_TINY))
              .fontColor($r('app.color.text_secondary'))
              .margin({ left: 3, bottom: 2 });
          }
          .alignItems(VerticalAlign.Bottom);
        }
        .width('33.4%')
        .alignItems(HorizontalAlign.Center);

        Column({ space: 1 }) {
          Text('上行')
            .fontSize(T.fs(T.F_TINY))
            .fontColor($r('app.color.text_secondary'));
          Row() {
            Text(this.spUp > 0 ? this.spUp.toFixed(1) : '—')
              .fontSize(T.fs(T.F_H2))
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'));
            Text('Mbps')
              .fontSize(T.fs(T.F_TINY))
              .fontColor($r('app.color.text_secondary'))
              .margin({ left: 3, bottom: 2 });
          }
          .alignItems(VerticalAlign.Bottom);
        }
        .width('33.4%')
        .alignItems(HorizontalAlign.Center);

        Column({ space: 1 }) {
          Text('延迟')
            .fontSize(T.fs(T.F_TINY))
            .fontColor($r('app.color.text_secondary'));
          Row() {
            Text(this.spPing > 0 ? this.spPing.toFixed(0) : '—')
              .fontSize(T.fs(T.F_H2))
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'));
            Text('ms')
              .fontSize(T.fs(T.F_TINY))
              .fontColor($r('app.color.text_secondary'))
              .margin({ left: 3, bottom: 2 });
          }
          .alignItems(VerticalAlign.Bottom);
        }
        .width('33.4%')
        .alignItems(HorizontalAlign.Center);
      }
      .width('100%')
      .padding({ left: 12, right: 12, top: 12, bottom: 12 })
      .backgroundColor($r('app.color.surface_hi'))
      .borderRadius(10)
      .margin({ top: 12, bottom: 14 });

      Hairline({ indent: 0 });

      if (this.spDown <= 0 && this.spDiag.length > 0) {
        Text('诊断 ' + this.spDiag)
          .fontSize(T.fs(T.F_TINY))
          .fontColor($r('app.color.text_tertiary'))
          .width('100%')
          .margin({ top: 6 });
      }

      Row() {
        GlyphIcon({ kind: Glyph.DOWNLOAD_SPEED, color: Pal.primary(), side: 16, lineWidth: 1.9 });
        Column() {
          Text(this.spState === 'absent' ? '安装测速组件' : '打开测速')
            .fontSize(T.fs(T.F_BODY))
            .fontColor($r('app.color.text_primary'));
          Text(this.spState === 'absent' ? '约 8 MB，装完即可测' : '测速与历史记录')
            .fontSize(T.fs(T.F_TINY))
            .fontColor($r('app.color.text_secondary'))
            .margin({ top: 2 });
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        .margin({ left: 10 });
        GlyphIcon({ kind: Glyph.CHEVRON, color: Pal.textTertiary(), side: 14, lineWidth: 1.8 });
      }
      .width('100%')
      .padding({ top: 13, bottom: 5 })
      .alignItems(VerticalAlign.Center)
      .onClick(() => {
        router.pushUrl({ url: 'pages/SpeedPage' });
      });
    }
  }

  @Builder
  wanCard() {
    Card({ gapTop: 0, gapBottom: this.rail() ? Bp.gap(this.winW) : T.GAP }) {
      CardTitle({ glyph: Glyph.BROADBAND, title: '宽带连接', sub: this.wanUp ? '已拨通' : '未连接' }) {
        Pill({
          text: this.wanProto.length > 0 ? this.wanProto : '配置',
          tone: this.wanUp ? Pal.ok() : Pal.textSecondary()
        });
      }

      Column({ space: 9 }) {
        Kv({ label: 'WAN 地址', value: this.wanIp, valueSize: 0, accent: false });
        Kv({ label: '网关', value: this.wanGw, valueSize: 0, accent: false });
        Kv({ label: 'DNS', value: this.wanDns, valueSize: 0, accent: false });
        Kv({
          label: '拨号时长',
          value: this.wanUpSec > 0 ? Fmt.uptime(this.wanUpSec) : '—',
          valueSize: 0,
          accent: false
        });
      }
      .width('100%')
      .margin({ top: 12 });

      Hairline({ indent: 0 });

      Row() {
        GlyphIcon({ kind: Glyph.NETWORK_SETTINGS, color: Pal.primary(), side: 16, lineWidth: 1.9 });
        Column() {
          Text('网络设置')
            .fontSize(T.fs(T.F_BODY))
            .fontColor($r('app.color.text_primary'));
          Text('WAN / LAN / 无线 / 端口转发')
            .fontSize(T.fs(T.F_TINY))
            .fontColor($r('app.color.text_secondary'))
            .margin({ top: 2 });
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        .margin({ left: 10 });
        GlyphIcon({ kind: Glyph.CHEVRON, color: Pal.textTertiary(), side: 15, lineWidth: 1.9 });
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .padding({ top: 12, bottom: 4 })
      .onClick(() => {
        router.pushUrl({ url: 'pages/NetSettingsPage' });
      });
    }
  }

  @Builder
  portCard() {
    Card({ gapTop: 0, gapBottom: this.rail() ? Bp.gap(this.winW) : T.GAP }) {
      CardTitle({
        glyph: Glyph.ETHERNET_PORT,
        title: '网口',
        // 口数按路由器实际有的物理口来（不写死 4 口），点开某口能看累计收发与 MAC
        sub: this.ports.length > 0
          ? '共 ' + this.ports.length + ' 个物理网口 · 点开看累计收发'
          : '没读到物理网口'
      }) {
        Pill({
          text: this.ports.length === 0
            ? '—'
            : this.onlinePorts().toString() + '/' + this.ports.length.toString() + ' 在线',
          tone: this.onlinePorts() > 0 ? Pal.primary() : Pal.textSecondary()
        });
      }

      if (this.ports.length === 0) {
        Text('没有检测到物理网口')
          .fontSize(T.fs(T.F_SUB))
          .fontColor($r('app.color.text_secondary'))
          .margin({ top: 12, bottom: 6 });
      } else {
        ForEach(this.portRows(), (row: number) => {
          Row({ space: 9 }) {
            ForEach([0, 1], (col: number) => {
              if (this.portIndex(row, col) < this.ports.length) {
                Row() {
                  PortTile({
                    name: this.ports[this.portIndex(row, col)].name,
                    role: this.ports[this.portIndex(row, col)].role,
                    up: this.ports[this.portIndex(row, col)].up,
                    speedText: this.ports[this.portIndex(row, col)].speedText,
                    rxText: this.ports[this.portIndex(row, col)].rxText,
                    txText: this.ports[this.portIndex(row, col)].txText,
                    totalText: Fmt.bytes(this.ports[this.portIndex(row, col)].rxTotal),
                    hist: this.ports[this.portIndex(row, col)].hist,
                    sparkH: this.rail() ? 32 : 26,
                    onTap: () => {
                      this.portIdx = this.portIndex(row, col);
                      this.showPort = true;
                    }
                  });
                }
                .layoutWeight(1)
                .alignItems(VerticalAlign.Top);
              } else {
                // 单数个口时补一个透明占位，最后一张卡才不会横跨两列
                Row().layoutWeight(1);
              }
            }, (col: number) => row.toString() + '-' + col.toString());
          }
          .width('100%')
          .alignItems(VerticalAlign.Top)
          .margin({ top: 9 });
        }, (row: number) => row.toString());
      }
    }
  }

  /** 机器信息不再单独占一张卡：型号/系统/内核在顶部 hero 里已经有一行了，
   *  再摆一张只读卡只是把页面拉长 */

}

/** 系统负载的一行：标签 + 说明 + 百分比 + 进度条。同上是 @Component，不是 @Builder。 */
@ComponentV2
struct MeterRow {
  @Param label: string = '';
  @Param ratio: number = 0;
  @Param value: string = '';
  @Param detail: string = '';

  private pctWidth(): string {
    const v: number = Math.max(0, Math.min(1, this.ratio));
    return (v * 100).toFixed(0) + '%';
  }

  build() {
    Column() {
      Row() {
        Text(this.label)
          .fontSize(T.fs(T.F_BODY))
          .fontColor($r('app.color.text_primary'));
        if (this.detail.length > 0) {
          Text(this.detail)
            .fontSize(T.fs(T.F_TINY))
            .fontColor($r('app.color.text_secondary'))
            .margin({ left: 8 });
        }
        Blank();
        Text(this.value)
          .fontSize(T.fs(T.F_BODY))
          .fontColor($r('app.color.text_primary'));
      }
      .width('100%')
      .alignItems(VerticalAlign.Center);

      Stack({ alignContent: Alignment.Start }) {
        Row()
          .width('100%')
          .height(6)
          .borderRadius(3)
          .backgroundColor($r('app.color.track'));
        Row()
          .width(this.pctWidth())
          .height(6)
          .borderRadius(3)
          .backgroundColor($r('app.color.primary'));
      }
      .width('100%')
      .margin({ top: 6 });
    }
    .width('100%')
    .margin({ top: 14 });
  }
}
