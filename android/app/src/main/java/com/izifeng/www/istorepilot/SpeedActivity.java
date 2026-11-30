package com.izifeng.www.istorepilot;

import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import androidx.annotation.Nullable;

import com.izifeng.www.istorepilot.api.Api;
import com.izifeng.www.istorepilot.api.Cb;
import com.izifeng.www.istorepilot.core.BaseActivity;
import com.izifeng.www.istorepilot.util.Theme;
import com.izifeng.www.istorepilot.util.Ui;

import org.json.JSONArray;
import org.json.JSONObject;

/**
 * 网络测速。
 *
 * 测速不是 App 自己实现的：路由器上的 FastNet 提供 SSE，agent 把它转成
 * 「后台任务 + 状态落盘」，这里只轮询展示。所以本页没有测速逻辑，
 * 只有三件事：取状态、画进度、选节点。
 *
 * 布局按鸿蒙版对齐：一张卡里放「节点 + 进度条 + 三个数值 + 按钮」，
 * 点开始不会再多冒出一张卡。
 */
public class SpeedActivity extends BaseActivity {

    private static final long POLL_MS = 1000L;

    private final Handler ticker = new Handler(Looper.getMainLooper());

    private TextView tvNode;
    /** 节点基础名：自动选择 / 某个节点短名，服务器名另拼在后面 */
    private String nodeLabel = "自动选择";
    private TextView tvPing;
    private TextView tvDown;
    private TextView tvUp;
    private TextView tvHint;
    private TextView btnStart;
    private LinearLayout bars;
    private TextView[] stateLabels;
    private LinearLayout histBox;

    private JSONArray servers = new JSONArray();
    private String serverId = "";
    /** 当前选中的节点在列表里的下标，0 = 自动选择 */
    private int serverSel = 0;
    private boolean running;
    /** 头部副标题：最近一次测速时间 */
    private TextView tvSub;
    private int elapsed;

    @Override
    protected void onCreate(@Nullable Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        setContentView(buildUi());
        loadServers();
        loadHistory();
        refresh();
    }

    @Override
    protected void onDestroy() {
        ticker.removeCallbacksAndMessages(null);
        super.onDestroy();
    }

    // ---------------------------------------------------------------- 界面

    private View buildUi() {
        // 和其它二级页（网络 / 硬件）保持一致：MaterialToolbar + 卡片内 16dp 行距。
        // 之前这里是手搓的「‹ + 大标题」，卡片又是直接 addView，内容贴着圆角边，
        // 单独看还行，和 App 其它页面放一起就显得不是一套东西。
        com.google.android.material.appbar.MaterialToolbar toolbar =
                new com.google.android.material.appbar.MaterialToolbar(this);
        toolbar.setTitle("网络测速");
        toolbar.setNavigationIcon(R.drawable.ic_back);
        toolbar.setNavigationIconTint(Ui.color(this, R.color.text_primary));
        toolbar.setNavigationOnClickListener(v -> finish());
        toolbar.setBackgroundColor(Ui.color(this, R.color.app_bg));

        LinearLayout root = Ui.column(this);
        root.setBackgroundColor(Ui.color(this, R.color.app_bg));
        root.setPadding(Ui.dp(this, 16), Ui.dp(this, 10), Ui.dp(this, 16), Ui.dp(this, 28));

        // ---------------- 测速主卡 ----------------
        Ui.Card card = Ui.card(this);
        card.setPadding(0, Ui.dp(this, 16), 0, Ui.dp(this, 16));

        // 头部自己拼：Ui.header 拿不到副标题引用，而副标题要随最后一次测速时间变化
        LinearLayout head = Ui.row(this);
        head.setGravity(Gravity.CENTER_VERTICAL);
        head.setPadding(Ui.dp(this, 16), 0, Ui.dp(this, 16), 0);
        LinearLayout headLeft = Ui.column(this);
        TextView headTitle = Ui.text(this, "测速节点", 16f, R.color.text_primary);
        headTitle.setTypeface(android.graphics.Typeface.create("sans-serif-medium",
                android.graphics.Typeface.NORMAL));
        headTitle.setIncludeFontPadding(false);
        headLeft.addView(headTitle);
        tvSub = Ui.text(this, "还没有测过", 12.5f, R.color.text_secondary);
        tvSub.setPadding(0, Ui.dp(this, 4), 0, 0);
        headLeft.addView(tvSub);
        head.addView(headLeft, new LinearLayout.LayoutParams(0,
                ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        TextView pick = Ui.pill(this, "选择", R.color.primary);
        pick.setPadding(Ui.dp(this, 11), Ui.dp(this, 6), Ui.dp(this, 11), Ui.dp(this, 6));
        pick.setOnClickListener(v -> pickServer());
        head.addView(pick);
        card.addView(head);

        tvNode = Ui.value(this, nodeLabel);
        tvNode.setGravity(Gravity.START);
        LinearLayout nodeLine = Ui.row(this);
        nodeLine.setPadding(Ui.dp(this, 16), Ui.dp(this, 10), Ui.dp(this, 16), Ui.dp(this, 12));
        nodeLine.addView(tvNode, new LinearLayout.LayoutParams(0,
                ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        card.addView(nodeLine);

        card.addView(Ui.divider(this));

        // 三段进度条（只在测速时显示）
        bars = Ui.row(this);
        bars.setPadding(Ui.dp(this, 16), Ui.dp(this, 12), Ui.dp(this, 16), Ui.dp(this, 2));
        for (int i = 0; i < 3; i++) {
            LinearLayout holder = Ui.row(this);
            View bar = Ui.bar(this, 0f, R.color.primary);
            holder.addView(bar, new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, Ui.dp(this, 5)));
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0,
                    ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
            lp.rightMargin = i < 2 ? Ui.dp(this, 6) : 0;
            bars.addView(holder, lp);
        }
        card.addView(bars);

        // 三段状态字：和进度条一一对应，各自居中
        LinearLayout states = Ui.row(this);
        states.setPadding(Ui.dp(this, 16), Ui.dp(this, 6), Ui.dp(this, 16), 0);
        stateLabels = new TextView[3];
        for (int i = 0; i < 3; i++) {
            stateLabels[i] = Ui.text(this, "", 11, R.color.text_tertiary);
            stateLabels[i].setGravity(Gravity.CENTER);
            states.addView(stateLabels[i], weighted());
        }
        card.addView(states);

        // 三个数值：延迟 / 下行 / 上行
        LinearLayout vals = Ui.row(this);
        vals.setPadding(Ui.dp(this, 16), Ui.dp(this, 12), Ui.dp(this, 16), 0);
        tvPing = metric(vals, "延迟");
        tvDown = metric(vals, "下行");
        tvUp = metric(vals, "上行");
        card.addView(vals);

        tvHint = Ui.text(this, "还没有测过", 12, R.color.text_tertiary);
        tvHint.setPadding(Ui.dp(this, 16), Ui.dp(this, 8), Ui.dp(this, 16), 0);
        tvHint.setVisibility(View.GONE);
        card.addView(tvHint);

        btnStart = Ui.filled(this, "开始测速", R.color.primary, R.color.on_primary);
        btnStart.setGravity(Gravity.CENTER);
        btnStart.setPadding(0, Ui.dp(this, 13), 0, Ui.dp(this, 13));
        btnStart.setOnClickListener(v -> startTest());
        LinearLayout.LayoutParams btnLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        btnLp.leftMargin = Ui.dp(this, 16);
        btnLp.rightMargin = Ui.dp(this, 16);
        btnLp.topMargin = Ui.dp(this, 14);
        card.addView(btnStart, btnLp);
        root.addView(card);

        // ---------------- 历史卡（只有它滚动） ----------------
        Ui.Card hist = Ui.card(this);
        hist.setPadding(0, Ui.dp(this, 16), 0, 0);
        LinearLayout histHead = Ui.header(hist, "历史记录", "最近 8 次，单位 Mbps");
        histHead.setMinimumHeight(1);
        View histHeadLine = (LinearLayout) hist.getChildAt(hist.getChildCount() - 1);
        histHeadLine.setPadding(Ui.dp(this, 16), 0, Ui.dp(this, 16), 0);

        ScrollView histScroll = new ScrollView(this);
        histScroll.setClipToPadding(false);
        histScroll.setFillViewport(false);
        histBox = Ui.column(this);
        histBox.setPadding(0, Ui.dp(this, 2), 0, Ui.dp(this, 12));
        histScroll.addView(histBox);
        hist.addView(histScroll, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        // 主卡按内容排布，历史卡吃掉剩余高度 —— 这样测速按钮永远在屏内，
        // 只有历史列表会上下滚
        root.addView(hist, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f));

        LinearLayout page = Ui.column(this);
        page.setBackgroundColor(Ui.color(this, R.color.app_bg));
        page.addView(toolbar, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        page.addView(root, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f));
        return page;
    }

    /** 一列数值：标签在上、数字在下，整列水平居中，返回数字本身 */
    private TextView metric(LinearLayout parent, String label) {
        LinearLayout col = Ui.column(this);
        // 均分三块、整列居中：标签和数字都按列中线排，长短不同也只是在中线两侧
        col.setGravity(Gravity.CENTER_HORIZONTAL);
        TextView lab = Ui.text(this, label, 11, R.color.text_secondary);
        lab.setGravity(Gravity.CENTER);
        col.addView(lab);
        TextView num = Ui.num(this, "—", 24, R.color.text_primary);
        num.setGravity(Gravity.CENTER);
        col.addView(num);
        parent.addView(col, weighted());
        return num;
    }

    private LinearLayout.LayoutParams weighted() {
        return new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
    }

    // ---------------------------------------------------------------- 数据

    private void loadServers() {
        Api.getFresh(this, "/api/v1/speedtest/servers", new Cb() {
            @Override
            public void onData(JSONObject body, boolean fromCache) {
                servers = body.optJSONArray("servers");
                if (servers == null) {
                    servers = new JSONArray();
                }
            }
        });
    }

    private void refresh() {
        Api.getFresh(this, "/api/v1/speedtest/status", new Cb() {
            @Override
            public void onData(JSONObject body, boolean fromCache) {
                if (isFinishing()) {
                    return;
                }
                apply(body);
            }

            @Override
            public void onError(String message) {
                if (!isFinishing()) {
                    tvHint.setText("状态读取失败：" + message);
                }
            }
        });
    }

    private void apply(JSONObject b) {
        boolean wasRunning = running;
        running = b.optBoolean("running", false);
        String stage = b.optString("stage", "");
        double ping = b.optDouble("ping", 0);
        double down = b.optDouble("down", 0);
        double up = b.optDouble("up", 0);
        double liveDown = b.optDouble("liveDown", 0);
        double liveUp = b.optDouble("liveUp", 0);
        String server = b.optString("server", "");

        if (running && !wasRunning) {
            elapsed = b.optInt("elapsed", 0);
        }
        if (running) {
            elapsed += 0;
        }

        // 节点行显示「自动选择 · Shanghai」：服务器信息只在这里出现一次
        tvNode.setText(server.length() > 0 ? nodeLabel + " · " + server : nodeLabel);

        tvPing.setText(ping > 0 ? String.valueOf(Math.round(ping)) : "—");
        if ("download".equals(stage)) {
            tvDown.setText(String.format(java.util.Locale.US, "%.1f", liveDown));
            tvUp.setText("—");
        } else if ("upload".equals(stage)) {
            tvDown.setText(down > 0 ? String.format(java.util.Locale.US, "%.1f", down) : "—");
            tvUp.setText(String.format(java.util.Locale.US, "%.1f", liveUp));
        } else {
            tvDown.setText(down > 0 ? String.format(java.util.Locale.US, "%.1f", down) : "—");
            tvUp.setText(up > 0 ? String.format(java.util.Locale.US, "%.1f", up) : "—");
        }

        btnStart.setText(running ? "测速中… " + (elapsed + 1) + "s" : "开始测速");
        btnStart.setAlpha(running ? 0.55f : 1f);
        btnStart.setEnabled(!running);

        // 三态：待测（没有结果）/ 测速中 / 已完成。
        // 之前 running=false 时只改提示语、不重绘状态，结果「上行·测速中」一直挂着。
        boolean hasResult = down > 0 || up > 0 || ping > 0;
        int phase = running ? PHASE_RUN : (hasResult ? PHASE_DONE : PHASE_IDLE);
        paintBars(stage, phase);
        paintStates(stage, phase);

        if (running) {
            tvHint.setVisibility(View.VISIBLE);
            tvHint.setText(hint(stage));
            ticker.postDelayed(this::onTick, Api.pollDelay("/api/v1/speedtest/status", POLL_MS));
        } else {
            // 结束/空闲时这一行没有任何新信息（节点已经在上面那行写着），直接收起来
            tvHint.setVisibility(View.GONE);
            if (wasRunning) {
                loadHistory();
            }
        }
    }

    private void onTick() {
        if (!running) {
            return;
        }
        elapsed += 1;
        btnStart.setText("测速中… " + elapsed + "s");
        refresh();
    }

    private void paintStates(String stage, int phase) {
        if (stateLabels == null) {
            return;
        }
        String[] names = {"延迟", "下行", "上行"};
        int now = "speedtest".equals(stage) ? 0 : ("download".equals(stage) ? 1 : 2);
        for (int i = 0; i < 3; i++) {
            String txt;
            int color;
            if (phase == PHASE_IDLE) {
                txt = names[i] + " · 待测";
                color = R.color.text_tertiary;
            } else if (phase == PHASE_DONE) {
                txt = names[i] + " · 完成";
                color = R.color.text_tertiary;
            } else if (i < now) {
                txt = names[i] + " · 完成";
                color = R.color.text_tertiary;
            } else if (i == now) {
                txt = names[i] + " · 测速中";
                color = R.color.primary;
            } else {
                txt = names[i] + " · 等待";
                color = R.color.text_tertiary;
            }
            stateLabels[i].setText(txt);
            stateLabels[i].setTextColor(Ui.color(this, color));
        }
    }

    private static final int PHASE_IDLE = 0;
    private static final int PHASE_RUN = 1;
    private static final int PHASE_DONE = 2;

    private void paintBars(String stage, int phase) {
        if (phase == PHASE_IDLE) {
            // 待测：三条空轨道（灰色），让人知道这里会有三段
            for (int i = 0; i < bars.getChildCount(); i++) {
                LinearLayout holder = (LinearLayout) bars.getChildAt(i);
                holder.removeAllViews();
                holder.addView(Ui.bar(this, 0f, R.color.primary),
                        new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,
                                Ui.dp(this, 5)));
            }
            return;
        }
        if (phase == PHASE_DONE) {
            // 结束了就别再按 stage 推算：stage 会停在最后一段，
            // 按它算的话第三条永远是半截
            for (int i = 0; i < bars.getChildCount(); i++) {
                LinearLayout holder = (LinearLayout) bars.getChildAt(i);
                holder.removeAllViews();
                holder.addView(Ui.bar(this, 1f, R.color.primary),
                        new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,
                                Ui.dp(this, 5)));
            }
            return;
        }
        float[] pct = new float[3];
        if ("speedtest".equals(stage)) {
            pct[0] = Math.min(0.9f, elapsed * 0.18f);
        } else {
            pct[0] = 1f;
        }
        if ("download".equals(stage)) {
            pct[1] = Math.min(0.95f, Math.max(0f, (elapsed - 3) * 0.09f));
        } else if ("upload".equals(stage) || phase == PHASE_DONE) {
            pct[1] = 1f;
        }
        if ("upload".equals(stage)) {
            pct[2] = Math.min(0.95f, Math.max(0f, (elapsed - 12) * 0.09f));
        } else if (phase == PHASE_DONE) {
            pct[2] = 1f;
        }
        for (int i = 0; i < 3 && i < bars.getChildCount(); i++) {
            LinearLayout holder = (LinearLayout) bars.getChildAt(i);
            holder.removeAllViews();
            holder.addView(Ui.bar(this, pct[i], R.color.primary),
                    new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,
                            Ui.dp(this, 5)));
        }
    }

    private String hint(String stage) {
        if ("speedtest".equals(stage)) {
            return "正在测延迟 · " + elapsed + " 秒";
        }
        if ("download".equals(stage)) {
            return "正在测下行 · " + elapsed + " 秒";
        }
        if ("upload".equals(stage)) {
            return "正在测上行 · " + elapsed + " 秒";
        }
        return "准备中 · " + elapsed + " 秒";
    }

    private void startTest() {
        if (running) {
            return;
        }
        JSONObject body = new JSONObject();
        try {
            body.put("serverId", serverId);
        } catch (Exception ignored) {
            // serverId 只是个字符串，put 不会失败，忽略即可
        }
        elapsed = 0;
        Api.post(this, "/api/v1/speedtest/start", body, new Cb() {
            @Override
            public void onData(JSONObject b, boolean fromCache) {
                if (b.optBoolean("ok", false)) {
                    running = true;
                    bars.setVisibility(View.VISIBLE);
                    btnStart.setEnabled(false);
                    tvHint.setText("准备测速 · 0 秒");
                    ticker.postDelayed(SpeedActivity.this::onTick,
                            Api.pollDelay("/api/v1/speedtest/status", POLL_MS));
                } else {
                    Toast.makeText(SpeedActivity.this, b.optString("error", "启动失败"),
                            Toast.LENGTH_SHORT).show();
                }
            }

            @Override
            public void onError(String message) {
                Toast.makeText(SpeedActivity.this, message, Toast.LENGTH_SHORT).show();
            }
        });
    }

    private void loadHistory() {
        Api.getFresh(this, "/api/v1/speedtest/history", new Cb() {
            @Override
            public void onData(JSONObject body, boolean fromCache) {
                if (isFinishing()) {
                    return;
                }
                renderHistory(body.optJSONArray("rows"));
            }
        });
    }

    private void renderHistory(JSONArray rows) {
        histBox.removeAllViews();
        if (rows == null || rows.length() == 0) {
            histBox.addView(Ui.text(this, "还没有记录", 12, R.color.text_tertiary));
            if (tvSub != null) {
                tvSub.setText("还没有测过");
            }
            return;
        }
        JSONObject firstRow = rows.optJSONObject(0);
        // 结束后的数值只信 history[0]：status 的 up 有时是 0（状态文件先被写回），
        // 历史里才是真正跑出来的结果
        if (!running && firstRow != null) {
            double hp = firstRow.optDouble("ping", 0);
            double hd = firstRow.optDouble("down", 0);
            double hu = firstRow.optDouble("up", 0);
            if (hp > 0) {
                tvPing.setText(String.valueOf(Math.round(hp)));
            }
            if (hd > 0) {
                tvDown.setText(String.format(java.util.Locale.US, "%.1f", hd));
            }
            if (hu > 0) {
                tvUp.setText(String.format(java.util.Locale.US, "%.1f", hu));
            }
        }
        if (tvSub != null) {
            JSONObject first = firstRow;
            long t = first == null ? 0 : first.optLong("time", 0) * 1000L;
            tvSub.setText(t > 0
                    ? "最近一次 · " + android.text.format.DateFormat.format("MM-dd HH:mm", t)
                    : "最近一次");
        }
        // 表头：没有它就只能靠数字大小猜哪列是下行
        LinearLayout head = Ui.row(this);
        head.setGravity(Gravity.CENTER_VERTICAL);
        head.setPadding(Ui.dp(this, 16), 0, Ui.dp(this, 16), Ui.dp(this, 4));
        head.addView(Ui.text(this, "时间", 11, R.color.text_tertiary),
                new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        TextView hDown = Ui.text(this, "下行 ↓", 11, R.color.text_tertiary);
        hDown.setGravity(Gravity.END);
        head.addView(hDown, new LinearLayout.LayoutParams(Ui.dp(this, 74),
                ViewGroup.LayoutParams.WRAP_CONTENT));
        TextView hUp = Ui.text(this, "上行 ↑", 11, R.color.text_tertiary);
        hUp.setGravity(Gravity.END);
        head.addView(hUp, new LinearLayout.LayoutParams(Ui.dp(this, 74),
                ViewGroup.LayoutParams.WRAP_CONTENT));
        histBox.addView(head);

        for (int i = 0; i < rows.length() && i < 8; i++) {
            JSONObject r = rows.optJSONObject(i);
            if (r == null) {
                continue;
            }
            LinearLayout line = Ui.row(this);
            line.setGravity(Gravity.CENTER_VERTICAL);
            line.setPadding(Ui.dp(this, 16), Ui.dp(this, 9), Ui.dp(this, 16), Ui.dp(this, 9));
            TextView time = Ui.text(this, android.text.format.DateFormat.format(
                    "MM-dd HH:mm", r.optLong("time", 0) * 1000L), 12, R.color.text_secondary);
            line.addView(time, new LinearLayout.LayoutParams(0,
                    ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
            String down = String.format(java.util.Locale.US, "%.1f", r.optDouble("down", 0));
            String up = String.format(java.util.Locale.US, "%.1f", r.optDouble("up", 0));
            // 数值用等宽数字，列才对得齐；每列都带箭头，才不用回头翻表头
            TextView tvDownRow = Ui.num(this, down, 12.5f, R.color.text_primary);
            tvDownRow.setGravity(Gravity.END);
            line.addView(tvDownRow, new LinearLayout.LayoutParams(Ui.dp(this, 74),
                    ViewGroup.LayoutParams.WRAP_CONTENT));
            TextView tvUpRow = Ui.num(this, up, 12.5f, R.color.text_primary);
            tvUpRow.setGravity(Gravity.END);
            line.addView(tvUpRow, new LinearLayout.LayoutParams(Ui.dp(this, 74),
                    ViewGroup.LayoutParams.WRAP_CONTENT));
            if (i > 0) {
                histBox.addView(Ui.divider(this));
            }
            histBox.addView(line);
        }
    }

    private int selectedIndex() {
        return serverSel;
    }

    private void pickServer() {
        final java.util.List<String> names = new java.util.ArrayList<>();
        final java.util.List<String> ids = new java.util.ArrayList<>();
        names.add("自动选择");
        ids.add("");
        for (int i = 0; i < servers.length(); i++) {
            JSONObject s = servers.optJSONObject(i);
            if (s == null) {
                continue;
            }
            String name = s.optString("name", "");
            if (name.isEmpty()) {
                continue;
            }
            names.add(name + " · " + s.optString("isp", ""));
            ids.add(s.optString("id", ""));
        }
        // 原来用 AlertDialog.setItems：系统列表样式、行高很挤、和 App 其它弹层不是一个东西
        com.izifeng.www.istorepilot.widget.Sheet.choose(this, "选择测速节点",
                names.toArray(new String[0]), selectedIndex(), which -> {
                    serverId = ids.get(which);
                    serverSel = which;
                    nodeLabel = which == 0 ? "自动选择" : names.get(which).split(" · ")[0];
                    tvNode.setText(nodeLabel);
                });
    }
}
