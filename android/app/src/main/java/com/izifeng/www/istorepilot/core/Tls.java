package com.izifeng.www.istorepilot.core;

import android.content.Context;

import java.io.ByteArrayInputStream;
import java.net.URL;
import java.security.MessageDigest;
import java.security.cert.CertificateFactory;
import java.security.cert.X509Certificate;

import javax.net.ssl.HttpsURLConnection;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLSocketFactory;
import javax.net.ssl.TrustManager;
import javax.net.ssl.X509TrustManager;

/**
 * 加密连接的选择与证书校验。
 *
 * 路由器用的是自己签的证书（用户不需要装任何证书），所以默认的 TLS 校验必然失败。
 * 这里改成「指纹锁定」：只信任证书 SHA-256 与记住的指纹一致的那一张。
 *
 * 为什么不干脆「全部信任」：那样任何人都能中间人，加密就成了摆设。
 * 指纹是首次开启加密时从 /api/v1/tls 拿到的，之后每次连接都比对。
 */
public final class Tls {

    private static final String PREF = "istore_tls";
    private static final String K_ON = "on";
    private static final String K_FP = "fp";
    private static final String K_PORT = "port";

    private Tls() {
    }

    private static android.content.SharedPreferences sp(Context c) {
        return c.getApplicationContext().getSharedPreferences(PREF, Context.MODE_PRIVATE);
    }

    public static boolean enabled(Context c) {
        return sp(c).getBoolean(K_ON, false) && !fingerprint(c).isEmpty();
    }

    public static String fingerprint(Context c) {
        String v = sp(c).getString(K_FP, "");
        return v == null ? "" : v;
    }

    public static int port(Context c) {
        return sp(c).getInt(K_PORT, 8444);
    }

    public static void save(Context c, String fp, int port) {
        sp(c).edit().putBoolean(K_ON, true).putString(K_FP, fp).putInt(K_PORT, port).apply();
    }

    public static void off(Context c) {
        sp(c).edit().putBoolean(K_ON, false).apply();
    }

    /** 把 http://host:8443 换成 https://host:8444；已是 https 就只换端口 */
    public static String encryptBase(Context c, String base) {
        String b = base.trim();
        String host;
        if (b.startsWith("https://")) {
            host = b.substring(8);
        } else if (b.startsWith("http://")) {
            host = b.substring(7);
        } else {
            host = b;
        }
        int slash = host.indexOf('/');
        if (slash >= 0) {
            host = host.substring(0, slash);
        }
        int colon = host.lastIndexOf(':');
        if (colon > 0 && host.indexOf(']') < colon) {
            host = host.substring(0, colon);
        }
        return "https://" + host + ":" + port(c);
    }

    private static SSLSocketFactory factory(Context c) throws Exception {
        final String want = fingerprint(c);
        TrustManager tm = new X509TrustManager() {
            @Override
            public void checkClientTrusted(X509Certificate[] chain, String authType) {
            }

            @Override
            public void checkServerTrusted(X509Certificate[] chain, String authType)
                    throws java.security.cert.CertificateException {
                if (chain == null || chain.length == 0) {
                    throw new java.security.cert.CertificateException("服务端没有给证书");
                }
                // noqa: 这三个方法是 X509TrustManager 的接口实现，只由 JSSE 调用
                if (!want.equalsIgnoreCase(sha256(chain[0]))) {
                    throw new java.security.cert.CertificateException(
                            "证书指纹不匹配，可能有中间人；如果是路由器重装过，请重新开启加密连接");
                }
            }

            @Override
            public X509Certificate[] getAcceptedIssuers() {
                return new X509Certificate[0];
            }
        };
        SSLContext ctx = SSLContext.getInstance("TLS");
        ctx.init(null, new TrustManager[]{tm}, new java.security.SecureRandom());
        return ctx.getSocketFactory();
    }

    /** 给 HttpsURLConnection 套上指纹校验。主机名不校验：路由器用的是 IP，证书 SAN 里没有域名 */
    public static void apply(Context c, HttpsURLConnection conn) throws Exception {
        conn.setSSLSocketFactory(factory(c));
        conn.setHostnameVerifier((hostname, session) -> true);
    }

    public static String sha256(X509Certificate cert) {
        try {
            byte[] d = MessageDigest.getInstance("SHA-256").digest(cert.getEncoded());
            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < d.length; i++) {
                if (i > 0) {
                    sb.append(':');
                }
                sb.append(String.format("%02X", d[i]));
            }
            return sb.toString();
        } catch (Exception e) {
            return "";
        }
    }

}
