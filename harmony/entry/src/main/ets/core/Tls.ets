import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';

const PREF_NAME: string = 'istore_tls';
const KEY_ON: string = 'on';
const KEY_FP: string = 'fp';
const KEY_PORT: string = 'port';
const CA_NAME: string = 'router-ca.pem';

/**
 * 加密连接（HTTPS）。
 *
 * 和 Android 端的 Tls.java 是一套思路：路由器用自签证书，客户端只信任
 * 拿到的那一张，别的一律拒绝。
 *
 * 差别在实现：鸿蒙的 http 模块没有「握手时比对指纹」的钩子，只能用
 * `caPath` 指定信任的证书文件。所以流程是「把 PEM 存到沙箱 → caPath 指过去」，
 * 信任范围就只有这一张证书，效果等价于 pinning。
 */
export class Tls {
  private static pref: preferences.Preferences | null = null;
  private static enabledFlag: boolean = false;
  private static fingerprint: string = '';
  private static tlsPort: number = 8444;
  private static caPath: string = '';

  static async init(ctx: common.Context): Promise<void> {
    if (Tls.pref !== null) {
      return;
    }
    const p = await preferences.getPreferences(ctx, PREF_NAME);
    Tls.pref = p;
    Tls.enabledFlag = (await p.get(KEY_ON, false)) as boolean;
    Tls.fingerprint = (await p.get(KEY_FP, '')) as string;
    Tls.tlsPort = (await p.get(KEY_PORT, 8444)) as number;
    const path: string = ctx.filesDir + '/' + CA_NAME;
    Tls.caPath = fileIo.accessSync(path) ? path : '';
    // 证书文件丢了就当没开 —— 否则所有请求都会因为 caPath 不存在而失败
    if (Tls.enabledFlag && Tls.caPath.length === 0) {
      Tls.enabledFlag = false;
    }
  }

  static enabled(): boolean {
    return Tls.enabledFlag;
  }

  static port(): number {
    return Tls.tlsPort;
  }

  static fp(): string {
    return Tls.fingerprint;
  }

  /** 供 http 请求用：没开加密时返回空串 */
  static ca(): string {
    return Tls.enabledFlag ? Tls.caPath : '';
  }

  /** 把 http://host:8443 换成 https://host:8444；已是 https 只换端口 */
  static encryptBase(base: string): string {
    let b: string = base.trim();
    let host: string = b;
    if (b.startsWith('https://')) {
      host = b.substring(8);
    } else if (b.startsWith('http://')) {
      host = b.substring(7);
    }
    const slash: number = host.indexOf('/');
    if (slash >= 0) {
      host = host.substring(0, slash);
    }
    const colon: number = host.lastIndexOf(':');
    if (colon > 0 && host.indexOf(']') < colon) {
      host = host.substring(0, colon);
    }
    return 'https://' + host + ':' + Tls.tlsPort.toString();
  }

  /** 落盘证书并打开开关 */
  static async save(ctx: common.Context, pem: string, fp: string, port: number): Promise<boolean> {
    if (pem.length === 0) {
      return false;
    }
    const path: string = ctx.filesDir + '/' + CA_NAME;
    try {
      const f = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE |
        fileIo.OpenMode.TRUNC);
      fileIo.writeSync(f.fd, pem);
      fileIo.closeSync(f);
    } catch (e) {
      return false;
    }
    Tls.caPath = path;
    Tls.enabledFlag = true;
    Tls.fingerprint = fp;
    Tls.tlsPort = port > 0 ? port : 8444;
    await Tls.flush();
    return true;
  }

  static async off(): Promise<void> {
    Tls.enabledFlag = false;
    await Tls.flush();
  }

  private static async flush(): Promise<void> {
    if (Tls.pref === null) {
      return;
    }
    await Tls.pref.put(KEY_ON, Tls.enabledFlag);
    await Tls.pref.put(KEY_FP, Tls.fingerprint);
    await Tls.pref.put(KEY_PORT, Tls.tlsPort);
    await Tls.pref.flush();
  }
}
