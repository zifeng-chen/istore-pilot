package com.izifeng.www.istorepilot;

import android.os.Bundle;
import android.text.Editable;
import android.text.TextWatcher;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import androidx.annotation.Nullable;

import com.izifeng.www.istorepilot.api.Api;
import com.izifeng.www.istorepilot.api.Cb;
import com.izifeng.www.istorepilot.util.Theme;
import com.izifeng.www.istorepilot.util.Ui;

import org.json.JSONArray;
import org.json.JSONObject;

import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Set;

/**
 * 选择要过滤的应用。
 *
 * 清单和勾选状态都来自路由器（OAF 的 ubus 接口），App 只做「挑 + 存」。
 * 560 个应用按分组建，一次全建好再过滤 —— 用搜索时只切可见性，
 * 不重建视图，输入才跟手。
 */
public class AppFilterAppsActivity extends android.app.Activity {

    private final List<Row> rows = new ArrayList<>();
    private final Set<Integer> selected = new LinkedHashSet<>();
    private LinearLayout listBox;
    private TextView tvCount;
    private TextView tvSave;
    private EditText search;
    private String keyword = "";
    private boolean dirty = false;

    private static final class Row {
        LinearLayout line;
        int id;
        String name;
    }

    /** 图标缓存：560 个图标约 3MB，够用且不会把内存顶爆 */
    private static final android.util.LruCache<String, android.graphics.Bitmap> ICONS =
            new android.util.LruCache<>(160);
    private static final java.util.concurrent.ExecutorService IO =
            java.util.concurrent.Executors.newFixedThreadPool(4);

    @Override
    protected void onCreate(@Nullable Bundle savedInstanceState) {
        Theme.apply(this);
        super.onCreate(savedInstanceState);
        setContentView(buildUi());
        load();
    }

    private View buildUi() {
        com.google.android.material.appbar.MaterialToolbar bar =
                new com.google.android.material.appbar.MaterialToolbar(this);
        bar.setTitle("选择应用");
        bar.setNavigationIcon(R.drawable.ic_back);
        bar.setNavigationIconTint(Ui.color(this, R.color.text_primary));
        bar.setNavigationOnClickListener(v -> finish());
        bar.setBackgroundColor(Ui.color(this, R.color.app_bg));

        LinearLayout root = Ui.column(this);
        root.setBackgroundColor(Ui.color(this, R.color.app_bg));
        root.setPadding(Ui.dp(this, 16), Ui.dp(this, 8), Ui.dp(this, 16), 0);

        search = new EditText(this);
        search.setHint("搜索应用");
        search.setSingleLine(true);
        search.setTextSize(14f);
        search.setBackground(null);
        search.setPadding(Ui.dp(this, 12), Ui.dp(this, 11), Ui.dp(this, 12), Ui.dp(this, 11));
        android.graphics.drawable.GradientDrawable bg = new android.graphics.drawable.GradientDrawable();
        bg.setCornerRadius(Ui.dp(this, 10));
        bg.setColor(Ui.color(this, R.color.surface));
        search.setBackground(bg);
        search.addTextChangedListener(new TextWatcher() {
            @Override
            public void beforeTextChanged(CharSequence s, int a, int b, int c) {
            }

            @Override
            public void onTextChanged(CharSequence s, int a, int b, int c) {
                keyword = s.toString().trim().toLowerCase(java.util.Locale.US);
                applyFilter();
            }

            @Override
            public void afterTextChanged(Editable s) {
            }
        });
        root.addView(search, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        ScrollView sc = new ScrollView(this);
        sc.setClipToPadding(false);
        listBox = Ui.column(this);
        listBox.setPadding(0, Ui.dp(this, 8), 0, Ui.dp(this, 16));
        sc.addView(listBox);

        TextView loading = Ui.text(this, "读取中…", 13f, R.color.text_tertiary);
        loading.setGravity(Gravity.CENTER);
        loading.setPadding(0, Ui.dp(this, 28), 0, 0);
        listBox.addView(loading);

        // 底部保存条：只有改了才亮，避免「什么都没改也点保存」
        LinearLayout foot = Ui.row(this);
        foot.setGravity(Gravity.CENTER_VERTICAL);
        foot.setPadding(Ui.dp(this, 16), Ui.dp(this, 10), Ui.dp(this, 16), Ui.dp(this, 14));
        tvCount = Ui.text(this, "已选 0 个", 12.5f, R.color.text_secondary);
        foot.addView(tvCount, new LinearLayout.LayoutParams(0,
                ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        tvSave = Ui.filled(this, "保存", R.color.primary, R.color.on_primary);
        tvSave.setGravity(Gravity.CENTER);
        tvSave.setPadding(Ui.dp(this, 26), Ui.dp(this, 11), Ui.dp(this, 26), Ui.dp(this, 11));
        tvSave.setAlpha(0.45f);
        tvSave.setOnClickListener(v -> save());
        foot.addView(tvSave);

        LinearLayout page = Ui.column(this);
        page.setBackgroundColor(Ui.color(this, R.color.app_bg));
        page.addView(bar, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        page.addView(root, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        page.addView(sc, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f));
        page.addView(foot, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        return page;
    }

    private void load() {
        Api.getFresh(this, "/api/v1/appfilter/apps", new Cb() {
            @Override
            public void onData(JSONObject body, boolean fromCache) {
                if (isFinishing()) {
                    return;
                }
                render(body);
            }

            @Override
            public void onError(String message) {
                if (!isFinishing()) {
                    listBox.removeAllViews();
                    listBox.addView(Ui.text(AppFilterAppsActivity.this,
                            "读取失败：" + message, 13f, R.color.danger));
                }
            }
        });
    }

    private void render(JSONObject body) {
        listBox.removeAllViews();
        rows.clear();
        selected.clear();

        JSONArray sel = body.optJSONArray("selected");
        if (sel != null) {
            for (int i = 0; i < sel.length(); i++) {
                selected.add(sel.optInt(i));
            }
        }

        JSONArray cats = body.optJSONArray("categories");
        if (cats == null || cats.length() == 0) {
            listBox.addView(Ui.text(this, "这台路由器没有可用的应用清单", 13f, R.color.text_tertiary));
            updateCount();
            return;
        }

        for (int i = 0; i < cats.length(); i++) {
            JSONObject cat = cats.optJSONObject(i);
            if (cat == null) {
                continue;
            }
            TextView head = Ui.text(this, cat.optString("name", "") + " · "
                    + cat.optJSONArray("apps").length() + " 个", 11.5f, R.color.text_tertiary);
            head.setPadding(Ui.dp(this, 4), Ui.dp(this, 14), 0, Ui.dp(this, 4));
            head.setTag("head:" + cat.optString("name", ""));
            listBox.addView(head);

            JSONArray apps = cat.optJSONArray("apps");
            if (apps == null) {
                continue;
            }
            for (int k = 0; k < apps.length(); k++) {
                JSONObject app = apps.optJSONObject(k);
                if (app == null) {
                    continue;
                }
                addRow(app.optInt("id"), app.optString("name"));
            }
        }
        updateCount();
    }

    /**
     * 一行应用：左侧 40dp 圆角图标，中间名称，右侧勾选圈。
     *
     * 不用 CheckBox：系统方框又小又贴左边，560 行堆起来像一张 Excel 表。
     * 整行可点，命中区域更大，也更容易看清「选了没」。
     */
    private void addRow(final int id, final String name) {
        LinearLayout line = Ui.row(this);
        line.setGravity(Gravity.CENTER_VERTICAL);
        line.setPadding(Ui.dp(this, 4), Ui.dp(this, 7), Ui.dp(this, 4), Ui.dp(this, 7));
        line.setTag(name.toLowerCase(java.util.Locale.US));

        android.widget.ImageView icon = new android.widget.ImageView(this);
        icon.setScaleType(android.widget.ImageView.ScaleType.CENTER_CROP);
        android.graphics.drawable.GradientDrawable tile = new android.graphics.drawable.GradientDrawable();
        tile.setCornerRadius(Ui.dp(this, 10));
        tile.setColor(Ui.color(this, R.color.track));
        icon.setBackground(tile);
        icon.setClipToOutline(true);
        LinearLayout.LayoutParams ilp = new LinearLayout.LayoutParams(
                Ui.dp(this, 36), Ui.dp(this, 36));
        ilp.rightMargin = Ui.dp(this, 12);
        line.addView(icon, ilp);
        loadIcon(id, icon);

        TextView label = Ui.text(this, name, 14.5f, R.color.text_primary);
        label.setMaxLines(1);
        label.setEllipsize(android.text.TextUtils.TruncateAt.END);
        line.addView(label, new LinearLayout.LayoutParams(0,
                ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        final TextView tick = Ui.text(this, selected.contains(id) ? "✓" : "○",
                15f, selected.contains(id) ? R.color.primary : R.color.text_tertiary);
        tick.setPadding(Ui.dp(this, 10), 0, Ui.dp(this, 2), 0);
        line.addView(tick);

        line.setOnClickListener(v -> {
            if (selected.contains(id)) {
                selected.remove(id);
                tick.setText("○");
                tick.setTextColor(Ui.color(this, R.color.text_tertiary));
            } else {
                selected.add(id);
                tick.setText("✓");
                tick.setTextColor(Ui.color(this, R.color.primary));
            }
            dirty = true;
            updateCount();
        });

        Row r = new Row();
        r.id = id;
        r.name = name;
        r.line = line;
        rows.add(r);
        listBox.addView(line, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
    }

    /** 图标来自路由器（LuCI 的 app_icons），带内存缓存，避免滚动时反复请求 */
    private void loadIcon(final int id, final android.widget.ImageView view) {
        final String key = String.valueOf(id);
        android.graphics.Bitmap hit = ICONS.get(key);
        if (hit != null) {
            view.setImageBitmap(hit);
            return;
        }
        IO.execute(() -> {
            android.graphics.Bitmap bmp = fetchIcon(id);
            if (bmp == null) {
                return;
            }
            ICONS.put(key, bmp);
            runOnUiThread(() -> view.setImageBitmap(bmp));
        });
    }

    private android.graphics.Bitmap fetchIcon(int id) {
        java.net.HttpURLConnection conn = null;
        try {
            String base = com.izifeng.www.istorepilot.core.Session.base(this);
            if (com.izifeng.www.istorepilot.core.Tls.enabled(this)) {
                base = com.izifeng.www.istorepilot.core.Tls.encryptBase(this, base);
            }
            java.net.URL url = new java.net.URL(base + "/api/v1/appfilter/icon?id=" + id);
            conn = (java.net.HttpURLConnection) url.openConnection();
            if (conn instanceof javax.net.ssl.HttpsURLConnection) {
                com.izifeng.www.istorepilot.core.Tls.apply(this,
                        (javax.net.ssl.HttpsURLConnection) conn);
            }
            conn.setConnectTimeout(5000);
            conn.setReadTimeout(8000);
            conn.setRequestProperty("Authorization",
                    "Bearer " + com.izifeng.www.istorepilot.core.Session.token(this));
            if (conn.getResponseCode() != 200) {
                return null;
            }
            return android.graphics.BitmapFactory.decodeStream(conn.getInputStream());
        } catch (Exception e) {
            return null;
        } finally {
            if (conn != null) {
                conn.disconnect();
            }
        }
    }

    /** 搜索只切可见性，不重建 —— 560 行重建一次要掉帧 */
    private void applyFilter() {
        for (int i = 0; i < listBox.getChildCount(); i++) {
            View v = listBox.getChildAt(i);
            Object tag = v.getTag();
            if (tag instanceof String) {
                String nm = (String) tag;
                v.setVisibility(keyword.isEmpty() || nm.contains(keyword)
                        ? View.VISIBLE : View.GONE);
            }
        }
    }

    private void updateCount() {
        tvCount.setText("已选 " + selected.size() + " 个");
        tvSave.setAlpha(dirty ? 1f : 0.45f);
    }

    private void save() {
        if (!dirty) {
            finish();
            return;
        }
        tvSave.setAlpha(0.5f);
        tvSave.setEnabled(false);
        JSONObject body = new JSONObject();
        JSONArray arr = new JSONArray();
        for (Integer id : selected) {
            arr.put(id);
        }
        try {
            body.put("apps", arr);
        } catch (Exception e) {
            tvSave.setEnabled(true);
            return;
        }
        Api.post(this, "/api/v1/appfilter/apps", body, new Cb() {
            @Override
            public void onData(JSONObject d, boolean fromCache) {
                if (isFinishing()) {
                    return;
                }
                tvSave.setEnabled(true);
                if (d.optBoolean("ok")) {
                    dirty = false;
                    Toast.makeText(AppFilterAppsActivity.this,
                            "已保存 " + selected.size() + " 个应用", Toast.LENGTH_SHORT).show();
                    finish();
                } else {
                    tvSave.setAlpha(1f);
                    Toast.makeText(AppFilterAppsActivity.this,
                            d.optString("error", "保存失败"), Toast.LENGTH_SHORT).show();
                }
            }

            @Override
            public void onError(String message) {
                if (!isFinishing()) {
                    tvSave.setEnabled(true);
                    tvSave.setAlpha(1f);
                    Toast.makeText(AppFilterAppsActivity.this, "保存失败：" + message,
                            Toast.LENGTH_SHORT).show();
                }
            }
        });
    }
}
