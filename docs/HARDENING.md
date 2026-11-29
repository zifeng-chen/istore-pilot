# Agent 加固说明

## 1. 链路加密（可选，默认关闭）

Agent 默认走 HTTP:8443。令牌与登录口令在链路上是明文，**同网段抓包即可复用令牌**
（有效期 7 天）。内网自用可以接受；一旦通过公网/反代暴露，必须加密。

## 两种用户，两条路

| | 小白 | 老鸟 |
|---|---|---|
| 要做什么 | 点一下开关 | 上传自己的证书（Let's Encrypt 等） |
| 证书 | 路由器自己签 | 自己的域名证书 |
| 客户端校验 | 记住指纹（pinning） | 走系统信任链，**不需要 pinning** |
| 适合 | 家里用 IP 直连 | 有域名、要做公网访问 |

### 路径 A：一键加密（`mode: auto`）

下面那段「开关」就是这条路，证书由路由器生成，App 记住指纹。

### 路径 B：自己的域名证书（`mode: custom`）

```sh
# 上传证书与私钥（PEM），顺便记下域名
POST /api/v1/tls/cert
{
  "cert": "-----BEGIN CERTIFICATE-----...",
  "key":  "-----BEGIN PRIVATE KEY-----...",
  "domain": "router.example.com"
}
# → {"ok":true, "subject":"CN = router.example.com",
#    "not_after":"Feb 27 04:42:01 2027 GMT", "names":["router.example.com"], ...}

# 用它
POST /api/v1/tls {"enabled": true, "mode": "custom"}
```

上传时会做三项检查，不通过直接拒绝：

1. 证书必须是 **PEM** 且含 `BEGIN CERTIFICATE`
2. 私钥必须**不加密码**（无密码短语，否则开机起不来）
3. 证书与私钥必须**成对**（用 `ssl.load_cert_chain` 真加载一次）

返回里带 `subject` / `not_after` / `names`，界面可以直接显示「装的是哪张、什么时候过期」。
`names` 用来判断你填的域名是否被这张证书覆盖。

### 开关（路径 A，不用改配置文件）

加密是**双端口**的，HTTP 永远在，加密单独一个端口，互不影响：

```
8443  HTTP   始终可用（老客户端、首次配对都靠它）
8444  HTTPS  由开关控制，随时可开可关
```

接口：

```sh
GET  /api/v1/tls                 # 看状态
POST /api/v1/tls {"enabled":true}   # 开
POST /api/v1/tls {"enabled":false}  # 关
```

返回里的 `fingerprint` 是证书 SHA-256 指纹，客户端记住它做 pinning。
这样「加密」是用户自己选的一个开关，而不是安装时必须过的门槛。

### 开启方式（不用自己准备任何东西）

配一句就行，agent 会自己签证书：

```json
{ "tls": { "enabled": true } }
```

首次启动时按这个顺序找工具生成（都不需要用户操作）：

| 顺序 | 工具 | 覆盖率 | 备注 |
|---|---|---|---|
| 1 | `openssl` | iStoreOS 自带 | 能写 SAN（IP 地址），最完整 |
| 2 | `px5g` | 跟着 uhttpd 装，能跑 LuCI 就有 | 只能写 CN，没有 SAN |
| 3 | 都没有 | 极少 | **退回 HTTP**，`/ping` 里 `tls_backend` 为空串，明确告知是明文 |

证书存 `/etc/istore-agent/tls/{cert,key}.pem`，有效期 10 年，SAN 覆盖本机全部 IPv4。
`/api/v1/ping` 返回 `tls_backend` 与 `cert_fp`（SHA-256 指纹），App 用它做 pinning 提示。

### 手动准备证书（可选，想用自己的证书时）

```sh
mkdir -p /etc/istore-agent/tls
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -keyout /etc/istore-agent/tls/key.pem \
  -out    /etc/istore-agent/tls/cert.pem \
  -subj "/CN=istore-agent"
```

2. 写进配置 `/etc/istore-agent/config.json`：

```json
{ "tls": { "enabled": true,
           "cert": "/etc/istore-agent/tls/cert.pem",
           "key":  "/etc/istore-agent/tls/key.pem" } }
```

3. 重启：`/etc/init.d/istore-agent restart`

### 开启后客户端要跟着改

- 手机端 base URL 改成 `https://…:8443`
- 自签证书：Android 需要在 `network_security_config` 里加 trust-anchor；
  iOS 需要 ATS 例外，否则请求直接失败

**所以默认不开** —— 开了而客户端没改，表现是「全部接口连不上」，很容易误判成故障。

### 判断当前状态

```sh
curl -s http://<路由器>:8443/api/v1/ping
# {"ok":true, ..., "tls": false}
```

`tls:false` 表示当前链路是明文。

## 2. 面向公网时的最小要求

- 只通过反向代理暴露，且反代必须是 **HTTPS**
- Agent 绑定 LAN 地址（`bind` 不要是 `0.0.0.0`）
- 口令用强口令；`auth.token_ttl` 建议从 7 天改成 1 天
- 改口令后调用一次 `rotate_key()`（Agent 内部已自动做），旧令牌立刻失效

## 3. 日志

| 文件 | 上限 | 轮转 |
|---|---|---|
| `/etc/istore-agent/data/access.log` | 512 KB | 超限滚成 `.1`，只留一代 |
| AGH `querylog.json` | 无 | 由 AdGuard Home 自己按天数清理（默认 90 天） |

AGH 若长期不清，`querylog.json` 会到 GB 级（实测见过 2.6 GB）。不影响解析速度，
但持续写闪存。清理：AdGuard Home → 设置 → 常规 → 查询日志保留时间调成 7 天。
