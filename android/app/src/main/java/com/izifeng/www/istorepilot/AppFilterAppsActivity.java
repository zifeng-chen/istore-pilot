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
        CheckBox box;
        int id;
        String name;
    }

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

    private void addRow(final int id, final String name) {
        CheckBox cb = new CheckBox(this);
        cb.setText(name);
        cb.setTextSize(14f);
        cb.setTag(name.toLowerCase(java.util.Locale.US));
        cb.setChecked(selected.contains(id));
        cb.setButtonTintList(android.content.res.ColorStateList.valueOf(
                Ui.color(this, R.color.primary)));
        cb.setPadding(0, Ui.dp(this, 6), 0, Ui.dp(this, 6));
        cb.setOnCheckedChangeListener((b, checked) -> {
            if (checked) {
                selected.add(id);
            } else {
                selected.remove(id);
            }
            dirty = true;
            updateCount();
        });
        Row r = new Row();
        r.box = cb;
        r.id = id;
        r.name = name;
        rows.add(r);
        listBox.addView(cb, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
    }

    /** 搜索只切可见性，不重建 —— 560 行重建一次要掉帧 */
    private void applyFilter() {
        for (int i = 0; i < listBox.getChildCount(); i++) {
            View v = listBox.getChildAt(i);
            if (v instanceof CheckBox) {
                CheckBox cb = (CheckBox) v;
                Object tag = cb.getTag();
                String nm = tag instanceof String ? (String) tag : "";
                cb.setVisibility(keyword.isEmpty() || nm.contains(keyword)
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
