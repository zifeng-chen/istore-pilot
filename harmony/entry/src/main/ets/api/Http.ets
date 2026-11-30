import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Tls } from '../core/Tls';

export interface HttpResult {
  ok: boolean;
  code: number;
  body: string;
  error: string;
}

/** 二进制结果（应用图标） */
export interface HttpBlob {
  ok: boolean;
  data: ArrayBuffer | null;
  error: string;
}

/**
 * 极简 HTTP 客户端。
 *
 * 只用系统自带的 @kit.NetworkKit，不引 axios —— 请求形态很单一（GET/POST + Bearer），
 * 引一个第三方库只会多一层要跟着升级的依赖。
 *
 * 超时设得比 Android 端短一点：路由器就在局域网里，6 秒还没响应基本就是挂了，
 * 让用户等着转圈不如早点报错。
 */
export class Http {
  /** 开了加密就把 http://host:8443 换成 https://host:8444 */
  private static fixBase(base: string): string {
    return Tls.enabled() ? Tls.encryptBase(base) : base;
  }

  /** 鸿蒙只能用 caPath 指定信任的证书文件，等价于 pinning */
  private static withTls(options: http.HttpRequestOptions): http.HttpRequestOptions {
    const ca: string = Tls.ca();
    if (ca.length > 0) {
      options.caPath = ca;
    }
    return options;
  }
  private static readonly CONNECT_TIMEOUT: number = 6000;
  private static readonly READ_TIMEOUT: number = 12000;

  /**
   * 二进制上传（特征库这类 2~3 MB 的文件）。
   *
   * 不走 send 的原因：它把 body 当字符串发，二进制只能 base64，体积涨 33%，
   * 路由器那点内存经不起。这里直接把 ArrayBuffer 塞进 extraData，
   * 文件名放 X-Filename 头 —— 和后端 `/api/v1/appfilter/upgrade` 对齐。
   */
  static async sendRaw(base: string, token: string, path: string,
    filename: string, data: ArrayBuffer): Promise<HttpResult> {
    const url: string = Http.join(Http.fixBase(base), path);
    if (url.length === 0) {
      return { ok: false, code: -1, body: '', error: '服务器地址为空' };
    }
    const req = http.createHttp();
    try {
      const headers: Record<string, string> = {
        'Content-Type': 'application/octet-stream',
        'X-Filename': encodeURIComponent(filename)
      };
      if (token.length > 0) {
        headers['Authorization'] = 'Bearer ' + token;
      }
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.POST,
        header: headers,
        connectTimeout: Http.CONNECT_TIMEOUT,
        readTimeout: 60000,
        expectDataType: http.HttpDataType.STRING,
        extraData: data
      };
      const res = await req.request(url, Http.withTls(options));
      const text: string = typeof res.result === 'string'
        ? res.result as string
        : JSON.stringify(res.result);
      const code: number = res.responseCode;
      return { ok: code >= 200 && code < 300, code: code, body: text, error: '' };
    } catch (e) {
      const err = e as BusinessError;
      return { ok: false, code: -1, body: '', error: err.message ?? '网络异常' };
    } finally {
      req.destroy();
    }
  }

  /**
   * 拉二进制（应用图标 PNG）。
   *
   * 鸿蒙的 Image 组件不能给网络请求挂 Authorization 头，只能自己取字节再转
   * PixelMap —— 走的就是这个方法，不用 send() 是因为它按字符串解码会把 PNG 弄坏。
   */
  static async getBytes(base: string, token: string, path: string): Promise<HttpBlob> {
    const url: string = Http.join(Http.fixBase(base), path);
    if (url.length === 0) {
      return { ok: false, data: null, error: '服务器地址为空' };
    }
    const req = http.createHttp();
    try {
      const headers: Record<string, string> = {};
      if (token.length > 0) {
        headers['Authorization'] = 'Bearer ' + token;
      }
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        header: headers,
        connectTimeout: Http.CONNECT_TIMEOUT,
        readTimeout: Http.READ_TIMEOUT,
        expectDataType: http.HttpDataType.ARRAY_BUFFER
      };
      const res = await req.request(url, Http.withTls(options));
      const code: number = res.responseCode;
      const buf = res.result as ArrayBuffer;
      const ok: boolean = code >= 200 && code < 300 && buf !== null && buf !== undefined;
      return {
        ok: ok,
        data: ok ? buf : null,
        error: ok ? '' : ('HTTP ' + code)
      };
    } catch (e) {
      const err = e as BusinessError;
      const raw: string = err.message === undefined ? '' : err.message;
      return { ok: false, data: null, error: Http.zhError(raw) };
    } finally {
      req.destroy();
    }
  }

  static async send(base: string, token: string, method: string, path: string,
    body: string): Promise<HttpResult> {
    const url: string = Http.join(Http.fixBase(base), path);
    if (url.length === 0) {
      return {
        ok: false, code: -1, body: '', error: '服务器地址为空'
      };
    }

    const req = http.createHttp();
    try {
      const headers: Record<string, string> = {
        'Content-Type': 'application/json',
        'Accept': 'application/json'
      };
      if (token.length > 0) {
        headers['Authorization'] = 'Bearer ' + token;
      }

      const options: http.HttpRequestOptions = {
        method: method === 'POST' ? http.RequestMethod.POST : http.RequestMethod.GET,
        header: headers,
        connectTimeout: Http.CONNECT_TIMEOUT,
        readTimeout: Http.READ_TIMEOUT,
        expectDataType: http.HttpDataType.STRING
      };
      if (method === 'POST' && body.length > 0) {
        options.extraData = body;
      }

      const res = await req.request(url, Http.withTls(options));
      let text: string = '';
      if (typeof res.result === 'string') {
        text = res.result as string;
      } else if (res.result !== null && res.result !== undefined) {
        text = JSON.stringify(res.result);
      }
      const code: number = res.responseCode;
      return {
        ok: code >= 200 && code < 300,
        code: code,
        body: text,
        error: ''
      };
    } catch (e) {
      const err = e as BusinessError;
      const raw: string = err.message === undefined ? '' : err.message;
      return {
        ok: false, code: -1, body: '', error: Http.zhError(raw)
      };
    } finally {
      req.destroy();
    }
  }

  /**
   * 系统抛的是英文错误（`Failed to connect to the server`、`Timeout was reached`…），
   * 直接甩到界面上，整页中文里夹一句英文很难看，用户也读不出该做什么。
   * 这里只做「能对应上就换成人话」，认不出来的保留原文，免得丢掉排查线索。
   */
  private static zhError(raw: string): string {
    const s: string = raw.toLowerCase();
    if (s.length === 0) {
      return '网络请求失败';
    }
    if (s.includes('timeout') || s.includes('timed out')) {
      return '请求超时，路由器没响应';
    }
    if (s.includes('connect') || s.includes('unreachable') || s.includes('refused')) {
      return '连不上路由器，检查地址与局域网';
    }
    if (s.includes('401') || s.includes('unauthorized')) {
      return '凭证已失效，请重新登录';
    }
    if (s.includes('cleartext') || s.includes('permission')) {
      return '被系统拦截：检查网络权限配置';
    }
    return raw;
  }

  /**
   * 上传安装包：裸流 + X-Filename 头，跟 Agent 的 `/api/v1/system/upload` 对齐。
   *
   * 不能复用 send()：它的 Content-Type 写死 application/json，readTimeout 只有
   * 12 秒 —— 85MB 的 PassWall 包传不完就被掐了。
   */
  static async upload(base: string, token: string, path: string,
    filename: string, data: ArrayBuffer): Promise<HttpResult> {
    const url: string = Http.join(Http.fixBase(base), path);
    if (url.length === 0) {
      return { ok: false, code: -1, body: '', error: '服务器地址为空' };
    }

    const req = http.createHttp();
    try {
      const headers: Record<string, string> = {
        'Content-Type': 'application/octet-stream',
        'X-Filename': encodeURIComponent(filename)
      };
      if (token.length > 0) {
        headers['Authorization'] = 'Bearer ' + token;
      }
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.POST,
        header: headers,
        connectTimeout: 15000,
        // 局域网里 85MB 通常十几秒；给 10 分钟兜住慢速 WiFi
        readTimeout: 600000,
        expectDataType: http.HttpDataType.STRING,
        extraData: data
      };
      const res = await req.request(url, Http.withTls(options));
      let text: string = '';
      if (typeof res.result === 'string') {
        text = res.result as string;
      }
      const code: number = res.responseCode;
      return { ok: code >= 200 && code < 300, code: code, body: text, error: '' };
    } catch (e) {
      const err = e as BusinessError;
      const raw: string = err.message === undefined ? '' : err.message;
      return { ok: false, code: -1, body: '', error: Http.zhError(raw) };
    } finally {
      req.destroy();
    }
  }

  /** base 可能带也可能不带尾斜杠，统一收一次 */
  private static join(base: string, path: string): string {
    if (base.length === 0) {
      return '';
    }
    let b: string = base;
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    if (!b.startsWith('http://') && !b.startsWith('https://')) {
      b = 'http://' + b;
    }
    // 没写端口补 8443：http://192.168.100.1 会打到 80（LuCI），不是 Agent。
    // 和 iOS `Session.normalize` / 安卓 `Session.normalize` 同一套规则
    const afterScheme: string = b.substring(b.indexOf('://') + 3);
    if (afterScheme.indexOf(':') < 0 && afterScheme.indexOf('/') < 0) {
      b = b + ':8443';
    }
    if (!path.startsWith('/')) {
      return b + '/' + path;
    }
    return b + path;
  }
}
