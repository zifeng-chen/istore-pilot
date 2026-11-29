import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// 设置。结构与安卓端 `ui/SettingsFragment` 对齐：
/// 连接 → 网络 → 外观 → 系统维护 → 安全 → 关于。
///
/// 这一版改掉的问题：
///  - 原来没有「连的是哪台、通不通」的结论卡，一进来先看到一堆按钮
///  - 「网络」整块缺失，WAN 地址只能在概览里看
///  - 没有主题切换，深色只能跟着系统走
///  - 没有修改密码的入口
///  - 底部有个「退出登录」—— 这个 App 只连一台自己家的路由器，
///    退出没有任何意义（令牌过期会自动回登录页），所以整块移除
struct SettingsView: View {
    @EnvironmentObject private var app: AppState
    /// 外观模式：和 App 结构体读同一个键，改完立刻生效（不用重启）
    @AppStorage("istore.theme") private var theme: Int = 0
    @Environment(\.tabIndex) private var tabIndex
    @EnvironmentObject private var chrome: TabChrome

    @State private var d: J = Api.cached("/api/v1/overview") ?? [:]
    @State private var net: J = Api.cached("/api/v1/network") ?? [:]
    @State private var uploads: [J] = []
    @State private var ping: J = [:]
    @State private var busy = ""
    @State private var tlsOn = Tls.enabled
    @State private var tlsMsg = ""
    @State private var popup: Popup?
    @State private var copyAddr: AddrCopy?
    @State private var showPwd = false
    @State private var showRootPwd = false
    @State private var showImporter = false
    @State private var goHardware = false
    @State private var goWan = false
    @State private var goBackups = false
    /// 待确认的电源动作：nil 表示没有弹窗
    @State private var confirmPower: String? = nil
    /// 待确认的安装包：装包 = 用 root 跑对方的代码，先问一句
    @State private var confirmInstall: String? = nil

    private var appVersion: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
        return "\(v) (\(b))"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    scrollTopProbe()
                    hero
                    // 宽屏两栏：左边「这台机器连得怎么样、是什么」（连接/网络/设备/外观），
                    // 右边「能对它做什么」（维护/上传/电源/安全/关于）。
                    // 十张卡竖着排的时候，改个密码要滑七八屏
                    DuoColumns {
                        networkCard
                        deviceCard
                    } right: {
                        maintainCard
                        uploadCard
                        powerCard
                        appFilterCard
                        securityCard
                        aboutCard
                    }
                    Color.clear.barBottomGap()
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
            }
            .scrollIndicators(.hidden)
            .background(C.appBg)
            .navigationTitle("设置")
            .pageTitle("设置")
            .task { await load() }
            .refreshable { await load() }
            .navigationDestination(isPresented: $goHardware) { HardwareView() }
            .navigationDestination(isPresented: $goWan) { WanView() }
            .navigationDestination(isPresented: $goBackups) { BackupsView() }
            .onAppear { chrome.set(tabIndex, goHardware || goWan || goBackups) }
            .onChange(of: goHardware) { v in chrome.set(tabIndex, v || goWan || goBackups) }
            .onChange(of: goWan) { v in chrome.set(tabIndex, v || goHardware || goBackups) }
            .onChange(of: goBackups) { v in chrome.set(tabIndex, v || goHardware || goWan) }
            .alert(item: $popup) { p in
                Alert(title: Text(p.title), message: Text(p.body),
                      dismissButton: .default(Text("好")))
            }
            // 长地址点开看全的，顺手能复制
            .alert(item: $copyAddr) { a in
                Alert(title: Text(a.title), message: Text(a.value),
                      primaryButton: .default(Text("复制")) {
                          UIPasteboard.general.string = a.value
                          popup = Popup(title: "已复制", body: "")
                      },
                      secondaryButton: .cancel(Text("关闭")))
            }
            // 电源动作一律二次确认：先把「会断多久、怎么恢复」写清楚，
            // 再让用户点确定。关机额外多一次确认，因为它不可远程恢复
            .confirmationDialog(powerTitle, isPresented: Binding(
                get: { confirmPower != nil },
                set: { if !$0 { confirmPower = nil } }
            ), titleVisibility: .visible) {
                Button(confirmPower == "restart_network" ? "重启网络" : "确定", role: .destructive) {
                    if let a = confirmPower { power(a) }
                    confirmPower = nil
                }
                Button("取消", role: .cancel) { confirmPower = nil }
            } message: {
                Text(powerBody)
            }
            // 装包确认：写清楚「会以管理员权限执行」，类型不明的直接不给装
            .confirmationDialog(confirmInstall ?? "安装", isPresented: Binding(
                get: { confirmInstall != nil },
                set: { if !$0 { confirmInstall = nil } }
            ), titleVisibility: .visible) {
                Button(installVerb, role: .destructive) {
                    if let n = confirmInstall { install(n, confirm: installKind(n)) }
                    confirmInstall = nil
                }
                Button("取消", role: .cancel) { confirmInstall = nil }
            } message: {
                Text("这个文件会以管理员权限\(installVerb)在路由器上。只装你自己上传的包。")
            }
            .sheet(isPresented: $showPwd) {
                PasswordSheet(title: "修改 App 登录密码",
                              note: "只管这个 App 的登录，不影响路由器后台。",
                              path: "/api/v1/password", needsCurrent: true) { popup = $0 }
            }
            .sheet(isPresented: $showRootPwd) {
                PasswordSheet(title: "修改路由器密码",
                              note: "root 账号密码，同时影响 iStoreOS 后台和 SSH。",
                              path: "/api/v1/system/root_password", needsCurrent: true) { popup = $0 }
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [.data],
                          allowsMultipleSelection: false) { result in
                if case let .success(urls) = result, let url = urls.first {
                    upload(url)
                }
            }
        }
    }

    // MARK: - Hero

    private var hero: some View {
        let b = d.obj("board") ?? [:]

        return Hero {
            // 单列：状态 → 主机名 → 地址 → 三项读数。
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(ok ? C.heroOn : C.heroFgSoft)
                        .frame(width: 7, height: 7)
                    Text(ok ? "已连接" : "连不上")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(C.heroFg)
                }

                Text(b.str("hostname").isEmpty ? bareBase : b.str("hostname"))
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(C.heroFg)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.top, 10)

                Text(bareBase)
                    .font(F.num(11.5, .regular))
                    .foregroundStyle(C.heroFgSoft)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.top, 4)

                HStack(spacing: 0) {
                    heroStat("响应", pingMs)
                    heroStat("时长", wanUptime)
                    heroStat("凭证", tokenLeft)
                }
                .padding(.top, 16)
            }
            .padding(.vertical, 6)
        }
    }

    private var ok: Bool { !ping.str("version").isEmpty }

    /// 拨号连接时长（从网络卡挪到顶部卡片）
    private var wanUptime: String {
        let up = net.obj("wan")?.dbl("uptime") ?? 0
        return up > 0 ? F.dur(up) : "—"
    }

    /// hero 底部的一格读数：上面小标签，下面数值，均分一行
    private func heroStat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(C.heroFgSoft)
            Text(value)
                .font(F.num(15, .medium))
                .foregroundStyle(C.heroFg)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var themeIcon: String {
        switch theme {
        case 1: return "sun.max.fill"
        case 2: return "moon.fill"
        default: return "circle.lefthalf.filled"
        }
    }

    /// 操作卡片：退出 / 清缓存 / 主题，收在页面底部
    /// 主题行：Menu 形式，展开选深浅色
    private var themeRow: some View {
        Menu {
            ForEach(Array(Appearance.modes.enumerated()), id: \.offset) { i, m in
                Button {
                    theme = m
                } label: {
                    Text((theme == m ? "✓ " : "") + Appearance.names[i])
                }
            }
        } label: {
            HStack(spacing: 12) {
                iconTile(themeIcon, danger: false)
                VStack(alignment: .leading, spacing: 2) {
                    Text("主题").font(F.body).foregroundStyle(C.textPrimary)
                    Text("跟随系统或固定深浅色")
                        .font(.system(size: 11)).foregroundStyle(C.textSecondary).lineLimit(1)
                }
                Spacer(minLength: 6)
                Text(Appearance.name(theme))
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(C.textSecondary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(C.textTertiary)
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
    }

    /// 只留 host:port，给离线时当标题用
    private var bareBase: String {
        Session.base.replacingOccurrences(of: "http://", with: "")
            .replacingOccurrences(of: "https://", with: "")
    }

    private var pingMs: String {
        // ping 里没有耗时字段，用「有没有拿到版本」区分通断，
        // 具体毫秒由 Api 那层的 URLSession 时延决定，这里给个定性结论更诚实
        ping.str("version").isEmpty ? "—" : "正常"
    }

    private var tokenLeft: String {
        let left = Session.expiresAt - Date().timeIntervalSince1970
        // 右上角那一列很窄，长了必截断，这里用短写（F.shortDur 会给出「6 天 5 小时」）
        return left > 0 ? F.shortDur(left) : "已过期"
    }

    private var hotTemp: String {
        let t = d.objs("temperature").map { $0.dbl("celsius") }.max() ?? 0
        return t > 0 ? F.temp(t) : "—"
    }

    // MARK: - 网络

    private var networkCard: some View {
        let wan = net.obj("wan") ?? [:]
        let lan = net.obj("lan") ?? [:]
        let v4 = wan.objs("ipv4").first?.str("address") ?? ""
        let v6 = wan.objs("ipv6").first { !$0.str("address").lowercased().hasPrefix("fe80") }?
            .str("address") ?? ""

        return Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHead(icon: "network", title: "网络", sub: "外网与内网网关")

                plainRow(icon: "internet-status",
                         title: "外网状态",
                         note: wan.str("proto").uppercased() + "　·　" + wan.str("device"),
                         value: wan.bool("up") ? "已连接" : "未连接",
                         valueColor: wan.bool("up") ? C.primary : C.danger)
                Hairline(inset: 62)
                plainRow(icon: "ipv4", title: "IPv4", note: "运营商分配 · 点开看完整",
                         value: Mask.addr(v4),
                         onTap: { showAddress("外网 IPv4", v4) })
                Hairline(inset: 62)
                plainRow(icon: "ipv6", title: "IPv6", note: "外网入口 · 点开看完整",
                         value: v6.isEmpty ? "—" : Mask.addr(v6),
                         onTap: { showAddress("外网 IPv6", v6) })
                Hairline(inset: 62)
                plainRow(icon: "lan-gateway", title: "内网网关", note: "设备默认走这个地址",
                         value: Mask.addr(lan.objs("ipv4").first?.str("address") ?? "—"),
                         onTap: { showAddress("内网网关", lan.objs("ipv4").first?.str("address") ?? "") })
                Hairline(inset: 62)
                plainRow(icon: "security", title: "加密连接",
                         note: tlsOn ? "已开启 · HTTPS \(Tls.port)" : "走 HTTPS，App 会记住路由器证书",
                         value: tlsOn ? "已开启" : "已关闭",
                         onTap: { toggleTls() })

                Hairline(inset: 62)
                row(icon: "network-settings", title: "宽带详情与配置",
                    note: "改接入方式、账号密码、静态 IP") {
                    goWan = true
                }
            }
        }
    }

    // MARK: - 设备信息

    /// 处理器的副标题：核心数 + 主频。型号占右边那列，规格写这儿。
    private func cpuBrief() -> String {
        let cpu = d.obj("cpu") ?? [:]
        var parts = ["\(cpu.int("cores")) 核"]
        let mhz = cpu.int("max_mhz")
        if mhz > 0 {
            parts.append(String(format: "%.1f GHz", Double(mhz) / 1000))
        }
        return parts.joined(separator: " · ")
    }

    /// 原来在概览页叫「机器信息」。它是「查资料」型内容，一个月看一次，
    /// 放在打开就要看的概览里每次占掉三分之一屏，搬到设置更合适。
    private var deviceCard: some View {
        let cpu = d.obj("cpu") ?? [:]
        let mem = d.obj("memory") ?? [:]
        let store = d.obj("storage") ?? [:]
        let mod = mem.objs("modules").first ?? [:]

        return Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHead(icon: "device-info", title: "设备信息", sub: "处理器、内存与系统盘")

                // 主机名已在上面的 hero 大标题里，这里不再重复。
                // 「型号」和「系统版本」也删了：x86 软路由的 board.model 常年是
                // Default string，这一行只会显示「—」；内核版本概览页已经有了
                plainRow(icon: "processor", title: "处理器",
                         note: cpuBrief(),
                         value: cpu.str("model").replacingOccurrences(of: "(R)", with: "")
                            .replacingOccurrences(of: "(TM)", with: ""))
                Hairline(inset: 62)
                plainRow(icon: "memory", title: "内存",
                         note: mod.str("type").isEmpty ? "已安装容量" : "\(mod.str("type")) \(mod.int("speed"))",
                         value: F.bytes(mem.dbl("total")))
                Hairline(inset: 62)
                plainRow(icon: "system-disk", title: "系统盘",
                         note: store.str("mount").isEmpty ? "" : store.str("mount"),
                         value: F.bytes(store.dbl("total")))

                Button {
                    goHardware = true
                } label: {
                    HStack {
                        Text("查看全部硬件").font(F.body).foregroundStyle(C.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(C.textTertiary)
                    }
                    .padding(.top, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 系统维护

    private var maintainCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHead(icon: "package", title: "系统维护", sub: "备份、固件与软件包")

                row(icon: "backup", title: "配置备份",
                    note: "动网络之前先存一份，随时能退回来") {
                    goBackups = true
                }
                Hairline(inset: 62)
                row(icon: "system-update", title: "检查固件更新",
                    note: "走系统 OTA 通道", busy: busy == "fw") {
                    checkFirmware()
                }
                Hairline(inset: 62)
                row(icon: "package-update", title: "检查软件包更新",
                    note: "opkg 可升级列表", busy: busy == "pkg") {
                    checkPackages()
                }
                Hairline(inset: 62)
                row(icon: "upgrade-progress", title: "升级进度",
                    note: "正在进行的 opkg 任务", busy: busy == "progress") {
                    showProgress()
                }
                Hairline(inset: 62)
                row(icon: "upload", title: "上传安装包",
                    note: ".ipk / .run，传到 router 的 /tmp", busy: busy == "up") {
                    showImporter = true
                }

                Text("「系统更新」和「软件包更新」是两条互不相干的链路，"
                     + "固件不动软件包，软件包也不动固件。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(C.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 10)
            }
        }
    }

    // MARK: - 上传列表

    @ViewBuilder
    private var uploadCard: some View {
        if !uploads.isEmpty {
            Card {
                VStack(alignment: .leading, spacing: 8) {
                    CardHead(icon: "package", title: "已上传的包", sub: "点查看或删除") {
                    Text("\(uploads.count) 个")
                        .font(F.caption)
                        .foregroundStyle(C.textSecondary)
                }
                    ForEach(Array(uploads.enumerated()), id: \.offset) { _, u in
                        HStack(spacing: 9) {
                            LineIcon(name: "config-file", size: 16, color: C.textSecondary)
                                .font(.system(size: 12))
                                .foregroundStyle(C.textSecondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(u.str("name"))
                                    .font(F.num(12, .medium))
                                    .foregroundStyle(C.textPrimary)
                                    .lineLimit(1)
                                Text(F.bytes(u.dbl("size")))
                                    .font(.system(size: 10))
                                    .foregroundStyle(C.textSecondary)
                            }
                            Spacer()
                            Button("安装") { confirmInstall = u.str("name") }
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(C.primary)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
    }

    // MARK: - 安全


    // MARK: - 电源

    /// 从概览搬过来。重启/关机是低频且不可撤销的动作，
    /// 混在概览的指标里容易被误触，而且它们本来就属于「设置」。
    private var powerCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHead(icon: "power", title: "电源控制", sub: "重启与关机都会短暂断网")

                row(icon: "restart-network", title: "重启网络服务",
                    note: "只重拨 WAN，通常 10 秒内恢复") {
                    confirmPower = "restart_network"
                }
                Hairline(inset: 62)
                row(icon: "restart-router", title: "重启路由器",
                    note: "所有设备断网约 1 分钟", danger: true) {
                    confirmPower = "reboot"
                }
                Hairline(inset: 62)
                row(icon: "shutdown", title: "关闭路由器",
                    note: "关机后只能到设备跟前手动开机", danger: true) {
                    confirmPower = "poweroff"
                }
            }
        }
    }

    /// 应用过滤（OAF）：手机端只是备用入口，完整管理在路由器后台
    @State private var afEnabled = false
    @State private var afVersion = ""
    @State private var showFeaturePicker = false

    private var appFilterCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHead(icon: "security", title: "应用过滤", sub: "按应用识别与拦截")

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("开启应用过滤")
                            .font(F.body)
                            .foregroundStyle(Color("text_primary"))
                        Text("会关闭硬件加速，大流量降速")
                            .font(F.tiny)
                            .foregroundStyle(Color("text_tertiary"))
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { afEnabled },
                        set: { v in toggleAppFilter(v) }
                    ))
                    .labelsHidden()
                    .tint(Color("primary"))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                Hairline(inset: 62)

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("特征库")
                            .font(F.body)
                            .foregroundStyle(Color("text_primary"))
                        Text(afVersion.isEmpty ? "—" : afVersion)
                            .font(F.tiny)
                            .foregroundStyle(Color("text_tertiary"))
                    }
                    Spacer()
                    Button("升级") { showFeaturePicker = true }
                        .font(F.caption)
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .background(Color("accent_soft"))
                        .foregroundStyle(Color("primary"))
                        .clipShape(Capsule())
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                Text("特征库是会员私有授权，不随 App 分发；完整的应用开关请到路由器后台管理。")
                    .font(F.tiny)
                    .foregroundStyle(Color("text_secondary"))
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
            }
        }
        .fileImporter(isPresented: $showFeaturePicker,
                      allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                uploadFeature(url)
            }
        }
        .task { await loadAppFilter() }
    }

    private func loadAppFilter() async {
        guard let d = try? await Api.get("/api/v1/appfilter", cache: false) else { return }
        afEnabled = d.bool("enabled")
        if let f = d.obj("feature") {
            let v = f.str("version")
            let rules = f.int("rules")
            afVersion = v.isEmpty ? "" : "\(v) · \(rules) 条"
        }
    }

    private func toggleAppFilter(_ on: Bool) {
        Task {
            _ = try? await Api.post("/api/v1/appfilter/toggle", ["enable": on])
            await loadAppFilter()
        }
    }

    private func uploadFeature(_ url: URL) {
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return }
        Task {
            do {
                let r = try await Api.upload(data: data, filename: url.lastPathComponent,
                                             path: "/api/v1/appfilter/upgrade")
                let after = r.str("after")
                popup = Popup(title: "特征库已更新", body: after.isEmpty ? "" : after)
                await loadAppFilter()
            } catch {
                popup = Popup(title: "上传失败", body: error.localizedDescription)
            }
        }
    }

    private var securityCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHead(icon: "security", title: "安全", sub: "两个密码，别记混")
                row(icon: "app-password", title: "修改 App 登录密码",
                    note: "只管这个 App") {
                    showPwd = true
                }
                Hairline(inset: 62)
                row(icon: "router-password", title: "修改路由器密码",
                    note: "root 账号，影响后台与 SSH", danger: true) {
                    showRootPwd = true
                }
                Text("App 登录密码是给这个客户端用的；路由器密码是 root 账号，"
                     + "同时影响 iStoreOS 后台和 SSH 登录。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(C.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 10)
            }
        }
    }

    // MARK: - 关于

    /// 关于 + 操作合成一张卡（与鸿蒙 0.3.3 起一致）：
    /// 上半是「这是什么 App」，下半是真正要点的三行。
    /// 分成两张时「关于」只有图标和三行字，自己占一张卡很空。
    private var aboutCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 13) {
                    Image("AppIconLarge")
                        .resizable()
                        .frame(width: 52, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("iStore Pilot")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(C.textPrimary)
                        Text("版本 \(appVersion)")
                            .font(F.tiny)
                            .foregroundStyle(C.textSecondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.bottom, 10)

                Text("iStoreOS 路由器的手机管理端。看状态、管设备、切节点、拦广告，都能在手机上完成。")
                    .font(F.tiny)
                    .foregroundStyle(C.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 8)

                Hairline(inset: 0)
                themeRow
                Hairline(inset: 62)
                row(icon: "clear-cache", title: "清缓存",
                    note: "只清手机上的快照，不动路由器") {
                    SnapCache.shared.clear()
                    popup = Popup(title: "已清除", body: "下次进入各页面会重新从路由器读取。")
                }
                Hairline(inset: 62)
                row(icon: "logout", title: "退出登录",
                    note: "清除凭证并返回登录页") {
                    Api.onAuthFail?()
                    app.signOut()
                }
            }
        }
    }

    // MARK: - 行

    /// 带图标、可点、右值 + 箭头
    private func row(icon: String, title: String, note: String,
                     value: String = "", busy: Bool = false, danger: Bool = false,
                     act: @escaping () -> Void) -> some View {
        Button(action: act) {
            HStack(spacing: 12) {
                iconTile(icon, danger: danger)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(F.body)
                        .foregroundStyle(danger ? C.danger : C.textPrimary)
                        .lineLimit(1)
                    if !note.isEmpty {
                        Text(note)
                            .font(.system(size: 11))
                            .foregroundStyle(C.textSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                if busy {
                    ProgressView().scaleEffect(0.7)
                } else {
                    if !value.isEmpty {
                        Text(value)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(C.textSecondary)
                            .lineLimit(1)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(C.textTertiary)
                }
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!busy && !self.busy.isEmpty)
    }

    /// 只读行：右侧是值，没有箭头

    private var powerTitle: String {
        switch confirmPower ?? "" {
        case "restart_network": return "重启网络服务？"
        case "reboot": return "重启路由器？"
        case "poweroff": return "关闭路由器？"
        default: return ""
        }
    }

    private var powerBody: String {
        switch confirmPower ?? "" {
        case "restart_network":
            return "只重启 network 服务：WAN 重新拨号，局域网设备不掉线，但正在进行的下载和视频会断一下。如果只是外网连不上，先试这个。"
        case "reboot":
            return "整机重启：所有有线设备都会断开约 1 分钟，代理、拦截、拨号要等开机后重新起来。重启期间 App 会显示「连不上」。"
        case "poweroff":
            return "关机后：全网立即断网；无法远程唤醒（这台机器没有 WoL）；必须到设备跟前按电源键才能恢复。只是想省电的话，建议用「重启」。"
        default:
            return ""
        }
    }

    private func power(_ action: String) {
        Task {
            _ = try? await Api.post("/api/v1/power",
                                    ["action": action, "confirm": action])
            await MainActor.run {
                popup = Popup(title: action == "poweroff" ? "正在关机" : "正在重启",
                              body: action == "restart_network"
                              ? "网络服务正在重启，十几秒后恢复。"
                              : "路由器马上会断开，大约 1 分钟后自动恢复。")
            }
        }
    }

    /// 加密连接开关：和 Android / 鸿蒙 同一套流程。
    /// 打开时先让路由器起 HTTPS，再取证书存指纹，最后用 https 探活；
    /// 探活不通立刻回滚 —— 否则用户会遇到「点一下，之后再也连不上」。
    private func toggleTls() {
        let want = !tlsOn
        Task {
            do {
                _ = try await Api.post("/api/v1/tls", ["enabled": want])
                if !want {
                    Tls.off()
                    await MainActor.run { tlsOn = false }
                    return
                }
                let c = try await Api.get("/api/v1/tls/cert", cache: false)
                let pem = c.str("pem")
                let fp = c.str("fingerprint")
                guard !pem.isEmpty, !fp.isEmpty else {
                    await MainActor.run { tlsMsg = "路由器没能生成证书" }
                    return
                }
                Tls.save(fingerprint: fp, port: c.int("port"))
                do {
                    _ = try await Api.get("/api/v1/ping", cache: false)
                    await MainActor.run { tlsOn = true }
                } catch {
                    Tls.off()
                    await MainActor.run {
                        tlsOn = false
                        tlsMsg = "HTTPS 连不通，已退回明文"
                    }
                }
            } catch {
                await MainActor.run { tlsMsg = error.localizedDescription }
            }
        }
    }

    private func plainRow(icon: String, title: String, note: String,
                          value: String, valueColor: Color? = nil,
                          onTap: (() -> Void)? = nil) -> some View {
        HStack(spacing: 12) {
            iconTile(icon, danger: false)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(F.body)
                    .foregroundStyle(C.textPrimary)
                    .lineLimit(1)
                if !note.isEmpty {
                    Text(note)
                        .font(.system(size: 11))
                        .foregroundStyle(C.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            Text(value.isEmpty ? "—" : value)
                .font(F.num(13, .medium))
                .foregroundStyle(valueColor ?? C.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .truncationMode(.middle)
        }
        .contentShape(Rectangle())
        .onTapGesture { onTap?() }
        .padding(.vertical, 10)
    }

    private func iconTile(_ icon: String, danger: Bool) -> some View {
        LineIcon(name: icon, size: 18, color: danger ? C.danger : C.primary)
            .frame(width: 32, height: 32)
            .background((danger ? C.danger : C.primary).opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - 载入与动作

    private func load() async {
        if let o = try? await Api.get("/api/v1/overview") { d = o }
        if let n = try? await Api.get("/api/v1/network") { net = n }
        if let p = try? await Api.ping(base: Session.base) { ping = p }
        if let u = try? await Api.get("/api/v1/system/uploads") {
            uploads = u.objs("files")
        }
    }

    /// 长地址点开看全的，顺手能复制
    private func showAddress(_ title: String, _ value: String) {
        if value.isEmpty || value == "—" {
            popup = Popup(title: title + "还没读到", body: "")
        } else {
            copyAddr = AddrCopy(title: title, value: value)
        }
    }

    private func checkFirmware() {
        busy = "fw"
        Task {
            defer { Task { @MainActor in busy = "" } }
            do {
                let j = try await Api.get("/api/v1/system/firmware", cache: false)
                await MainActor.run {
                    busy = ""
                    if j.str("state") == "error" || j.bool("ok") == false {
                        popup = Popup(title: "检查失败", body: j.str("error", "没能拿到固件信息"))
                    } else if j.bool("has_update") {
                        popup = Popup(title: "发现新固件",
                                      body: "当前：\(j.str("current"))\n最新：\(j.str("latest"))\n\n\(j.str("note", ""))")  // style-ok
                    } else {
                        popup = Popup(title: "已是最新固件",
                                      body: "当前版本 \(j.str("current")) 就是官方最新版。")
                    }
                }
            } catch {
                await MainActor.run {
                    busy = ""
                    popup = Popup(title: "检查失败", body: error.localizedDescription)
                }
            }
        }
    }

    private func checkPackages() {
        busy = "pkg"
        Task {
            do {
                let j = try await Api.post("/api/v1/system/update", ["action": "check"], slow: true)
                let list = j.objs("upgradable")
                await MainActor.run {
                    busy = ""
                    if list.isEmpty {
                        popup = Popup(title: "软件包都是最新的", body: "没有可升级的包。")
                    } else {
                        let names = list.prefix(6)
                            .map { "\($0.str("name"))  \($0.str("current"))→\($0.str("available"))" }
                        popup = Popup(title: "\(list.count) 个软件包可升级",
                                      body: names.joined(separator: "\n"))
                    }
                }
            } catch {
                await MainActor.run {
                    busy = ""
                    popup = Popup(title: "检查失败", body: error.localizedDescription)
                }
            }
        }
    }

    private func showProgress() {
        busy = "progress"
        Task {
            let j = try? await Api.get("/api/v1/system/update", cache: false)
            await MainActor.run {
                busy = ""
                guard let j else {
                    popup = Popup(title: "读取失败", body: "连不上路由器")
                    return
                }
                let running = j.bool("running")
                let log = j.str("log")
                popup = Popup(title: running ? "正在升级" : "没有进行中的升级",
                              body: log.isEmpty ? "opkg 当前空闲。" : String(log.suffix(1200)))
            }
        }
    }

    /// 文件类型 → 后端要求的确认串（后端按真实类型再核一遍）
    private func installKind(_ name: String) -> String {
        let low = name.lowercased()
        if low.hasSuffix(".run") { return "run" }
        if low.hasSuffix(".ipk") { return "ipk" }
        if low.hasSuffix(".apk") { return "apk" }
        return ""
    }

    private var installVerb: String { "安装" }

    private func install(_ name: String, confirm: String) {
        busy = "install"
        Task {
            let j = try? await Api.post("/api/v1/system/install",
                                        ["name": name, "confirm": confirm], slow: true)
            await MainActor.run {
                busy = ""
                if let j, j.str("need_confirm") != "" {
                    // 后端认为还得再确认一次：把弹窗重新拉起来
                    confirmInstall = name
                } else if let j, j.bool("ok") || j["ok"] == nil {
                    popup = Popup(title: "安装完成", body: name)
                } else {
                    popup = Popup(title: "安装失败", body: j?.str("error", "未知错误") ?? "未知错误")
                }
            }
            await load()
        }
    }

    private func upload(_ url: URL) {
        busy = "up"
        Task {
            let got = url.startAccessingSecurityScopedResource()
            defer { if got { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                let j = try await Api.upload(data: data, filename: url.lastPathComponent)
                await MainActor.run {
                    busy = ""
                    popup = Popup(title: "上传完成",
                                  body: j.str("error", "\(url.lastPathComponent) 已传到路由器"))
                }
                await load()
            } catch {
                await MainActor.run {
                    busy = ""
                    popup = Popup(title: "上传失败", body: error.localizedDescription)
                }
            }
        }
    }
}

// MARK: - 改密码

/// 两个密码共用一张表单：字段一样、接口不同（/password 和 /system/root_password）
struct PasswordSheet: View {
    let title: String
    let note: String
    let path: String
    let needsCurrent: Bool
    var done: (Popup) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var current = ""
    @State private var next = ""
    @State private var confirm = ""
    @State private var busy = false
    @State private var err = ""

    private var ready: Bool {
        next.count >= 8 && next == confirm && (!needsCurrent || !current.isEmpty)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(note)
                        .font(F.caption)
                        .foregroundStyle(C.textSecondary)

                    Card {
                        VStack(spacing: 0) {
                            if needsCurrent {
                                field("当前密码", $current, "路由器现在的密码", secret: true)
                                Hairline(inset: 0)
                            }
                            field("新密码", $next, "至少 8 位", secret: true)
                            Hairline(inset: 0)
                            field("确认新密码", $confirm, "再输一遍", secret: true)
                        }
                    }

                    if next.count > 0 && next.count < 8 {
                        Text("新密码至少 8 位").font(F.tiny).foregroundStyle(C.danger)
                    } else if !confirm.isEmpty && next != confirm {
                        Text("两次输入不一致").font(F.tiny).foregroundStyle(C.danger)
                    }
                    if !err.isEmpty {
                        Text(err).font(F.tiny).foregroundStyle(C.danger)
                    }

                    Button {
                        submit()
                    } label: {
                        HStack(spacing: 7) {
                            if busy { ProgressView().tint(C.onPrimary).scaleEffect(0.75) }
                            Text(busy ? "提交中…" : "保存")
                                .font(.system(size: 15, weight: .medium))
                        }
                        .foregroundStyle(C.onPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(ready ? C.primary : C.textTertiary)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(!ready || busy)

                    Color.clear.frame(height: 12)
                }
                .padding(16)
            }
            .background(C.appBg)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }

    private func field(_ label: String, _ v: Binding<String>, _ hint: String,
                       secret: Bool) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(F.body)
                .foregroundStyle(C.textPrimary)
                .frame(width: 96, alignment: .leading)
            Group {
                if secret {
                    SecureField(hint, text: v)
                } else {
                    TextField(hint, text: v)
                }
            }
            .font(F.num(14, .medium))
            .multilineTextAlignment(.trailing)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
        }
        .padding(.vertical, 12)
    }

    private func submit() {
        busy = true
        err = ""
        var payload: J = ["new": next]
        if needsCurrent { payload["current"] = current }
        Task {
            do {
                let j = try await Api.post(path, payload)
                await MainActor.run {
                    busy = false
                    if j.bool("ok") {
                        dismiss()
                        done(Popup(title: "已修改", body: "下次登录请用新密码。"))
                    } else {
                        err = j.str("error", "修改失败")
                    }
                }
            } catch {
                await MainActor.run {
                    busy = false
                    err = error.localizedDescription
                }
            }
        }
    }
}

/// 可复制的地址弹窗：长地址在行里只能看一半，点开看全 + 复制
struct AddrCopy: Identifiable {
    let title: String
    let value: String
    var id: String { title + value }
}
