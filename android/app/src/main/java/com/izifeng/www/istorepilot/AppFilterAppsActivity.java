package com.izifeng.www.istorepilot;

import android.graphics.Bitmap;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.os.Bundle;
import android.text.Editable;
import android.text.TextWatcher;
import android.util.LruCache;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.widget.Toast;

import androidx.annotation.NonNull;
import androidx.annotation.Nullable;
import androidx.recyclerview.widget.GridLayoutManager;
import androidx.recyclerview.widget.RecyclerView;

import com.izifeng.www.istorepilot.api.Api;
import com.izifeng.www.istorepilot.api.Cb;
import com.izifeng.www.istorepilot.core.Session;
import com.izifeng.www.istorepilot.core.Tls;
import com.izifeng.www.istorepilot.util.Theme;
import com.izifeng.www.istorepilot.util.Ui;

import org.json.JSONArray;
import org.json.JSONObject;

import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * 选择要过滤的应用：五列格子。
 *
 * 560 个应用一次建成一个 LinearLayout 会卡一两秒，所以用 RecyclerView 按需渲染。
 * 分类标题用 spanSize 占满整行，换来「分组 + 格子」的混合列表。
 *
 * 勾选态只画右上角角标：560 个空心圈会变成一片噪点，反而看不出选了哪些。
 */
public class AppFilterAppsActivity extends android.app.Activity {

    private static final int COLS = 5;

    /** 列表项：要么是分类标题，要么是一个应用 */
    private static final class Cell {
        String category;
        int count;
        int id;
        String name;
        boolean header;
    }

    private final List<Cell> all = new ArrayList<>();
    private final Set<Integer> selected = new LinkedHashSet<>();
    private Adapter adapter;
    private TextView tvCount;
    private TextView tvSave;
    private TextView tvEmpty;
    private String keyword = "";
    private boolean dirty = false;
    /** 展开的分类。默认空 = 全部折叠，560 个格子一次铺开会把人吓到 */
    private final Set<String> expanded = new LinkedHashSet<>();

    private static final LruCache<String, Bitmap> ICONS = new LruCache<>(200);
    private static final ExecutorService IO = Executors.newFixedThreadPool(4);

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

        LinearLayout body = Ui.column(this);
        body.setBackgroundColor(Ui.color(this, R.color.app_bg));
        body.setPadding(Ui.dp(this, 16), Ui.dp(this, 8), Ui.dp(this, 16), 0);

        EditText search = new EditText(this);
        search.setHint("搜索应用");
        search.setSingleLine(true);
        search.setTextSize(14f);
        search.setPadding(Ui.dp(this, 12), Ui.dp(this, 11), Ui.dp(this, 12), Ui.dp(this, 11));
        GradientDrawable bg = new GradientDrawable();
        bg.setCornerRadius(Ui.dp(this, 10));
        bg.setColor(Ui.color(this, R.color.surface));
        search.setBackground(bg);
        search.addTextChangedListener(new TextWatcher() {
            @Override
            public void beforeTextChanged(CharSequence s, int a, int b, int c) {
            }

            @Override
            public void onTextChanged(CharSequence s, int a, int b, int c) {
                keyword = s.toString().trim().toLowerCase(Locale.US);
                rebuild();
            }

            @Override
            public void afterTextChanged(Editable s) {
            }
        });
        body.addView(search, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        RecyclerView rv = new RecyclerView(this);
        rv.setClipToPadding(false);
        GridLayoutManager glm = new GridLayoutManager(this, COLS);
        glm.setSpanSizeLookup(new GridLayoutManager.SpanSizeLookup() {
            @Override
            public int getSpanSize(int position) {
                // 分类标题占满整行，应用各占一格
                if (adapter == null || position >= adapter.getItemCount()) {
                    return 1;
                }
                return adapter.at(position).header ? COLS : 1;
            }
        });
        rv.setLayoutManager(glm);
        rv.setPadding(Ui.dp(this, 16), Ui.dp(this, 6), Ui.dp(this, 16), Ui.dp(this, 16));
        adapter = new Adapter();
        rv.setAdapter(adapter);

        tvEmpty = Ui.text(this, "读取中…", 13f, R.color.text_tertiary);
        tvEmpty.setGravity(Gravity.CENTER);
        tvEmpty.setPadding(0, Ui.dp(this, 28), 0, 0);

        FrameLayout listWrap = new FrameLayout(this);
        listWrap.addView(rv, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        listWrap.addView(tvEmpty, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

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
        page.addView(body, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        page.addView(listWrap, new LinearLayout.LayoutParams(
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
                parse(body);
            }

            @Override
            public void onError(String message) {
                if (!isFinishing()) {
                    tvEmpty.setText("读取失败：" + message);
                }
            }
        });
    }

    private void parse(JSONObject body) {
        JSONArray sel = body.optJSONArray("selected");
        if (sel != null) {
            for (int i = 0; i < sel.length(); i++) {
                selected.add(sel.optInt(i));
            }
        }
        all.clear();
        JSONArray cats = body.optJSONArray("categories");
        for (int i = 0; cats != null && i < cats.length(); i++) {
            JSONObject cat = cats.optJSONObject(i);
            if (cat == null) {
                continue;
            }
            JSONArray apps = cat.optJSONArray("apps");
            if (apps == null || apps.length() == 0) {
                continue;
            }
            Cell head = new Cell();
            head.header = true;
            head.category = cat.optString("name", "");
            head.count = apps.length();
            all.add(head);

            for (int k = 0; k < apps.length(); k++) {
                JSONObject app = apps.optJSONObject(k);
                if (app == null) {
                    continue;
                }
                Cell c = new Cell();
                c.id = app.optInt("id");
                c.name = app.optString("name", "");
                c.category = head.category;
                all.add(c);
            }
        }
        if (all.isEmpty()) {
            tvEmpty.setText("这台路由器没有可用的应用清单");
            tvEmpty.setVisibility(View.VISIBLE);
        } else {
            tvEmpty.setVisibility(View.GONE);
        }
        rebuild();
    }

    /**
     * 按折叠状态 + 关键词重建可见项。
     *
     * 分类标题永远显示（它本身就是折叠开关），应用项要两个条件同时满足：
     * 分组已展开、且（没搜索 或 名字命中）。
     */
    private void rebuild() {
        if (adapter == null) {
            return;
        }
        List<Cell> shown = new ArrayList<>();
        for (Cell c : all) {
            if (c.header) {
                shown.add(c);
                continue;
            }
            boolean open = keyword.isEmpty() ? expanded.contains(c.category) : true;
            boolean match = keyword.isEmpty()
                    || c.name.toLowerCase(Locale.US).contains(keyword);
            if (open && match) {
                shown.add(c);
            }
        }
        // 搜索无结果时贴心地不给一堆空标题
        if (!keyword.isEmpty()) {
            List<Cell> onlyHeads = new ArrayList<>();
            List<Cell> keep = new ArrayList<>();
            Cell last = null;
            boolean has = false;
            for (Cell c : shown) {
                if (c.header) {
                    if (last != null && has) {
                        keep.addAll(onlyHeads);
                    }
                    onlyHeads.clear();
                    onlyHeads.add(c);
                    last = c;
                    has = false;
                    continue;
                }
                has = true;
                onlyHeads.add(c);
            }
            if (has) {
                keep.addAll(onlyHeads);
            }
            shown = keep;
        }
        tvEmpty.setText("没有匹配的应用");
        tvEmpty.setVisibility(shown.isEmpty() ? View.VISIBLE : View.GONE);
        adapter.submit(shown);
        updateCount();
    }

    private void updateCount() {
        tvCount.setText("已选 " + selected.size() + " 个");
        tvSave.setAlpha(dirty ? 1f : 0.45f);
    }

    // ---------------------------------------------------------------- 适配器

    private final class Adapter extends RecyclerView.Adapter<RecyclerView.ViewHolder> {

        private final List<Cell> items = new ArrayList<>();

        void submit(List<Cell> list) {
            items.clear();
            items.addAll(list);
            notifyDataSetChanged();
        }

        Cell at(int pos) {
            return items.get(pos);
        }

        @Override
        public int getItemViewType(int position) {
            return items.get(position).header ? 0 : 1;
        }

        @NonNull
        @Override
        public RecyclerView.ViewHolder onCreateViewHolder(@NonNull ViewGroup parent, int viewType) {
            if (viewType == 0) {
                return new HeadHolder(headView());
            }
            return new AppHolder(cellView());
        }

        @Override
        public void onBindViewHolder(@NonNull RecyclerView.ViewHolder holder, int position) {
            Cell c = items.get(position);
            if (holder instanceof HeadHolder) {
                HeadHolder h = (HeadHolder) holder;
                int picked = 0;
                for (int i = position + 1; i < items.size() && !items.get(i).header; i++) {
                    if (selected.contains(items.get(i).id)) {
                        picked++;
                    }
                }
                boolean open = expanded.contains(c.category) || !keyword.isEmpty();
                h.tile.setText(c.category.isEmpty() ? "·" : c.category.substring(0, 1));
                h.itemView.setBackground(capsule(open));
                h.arrow.setKind(open
                        ? com.izifeng.www.istorepilot.widget.Glyph.CHEVRON_DOWN
                        : com.izifeng.www.istorepilot.widget.Glyph.CHEVRON_RIGHT);
                h.title.setText(c.category + " · " + c.count + " 个");
                h.picked.setText(picked > 0 ? "已选 " + picked : "");

                boolean allOn = picked == c.count;
                h.all.setText(allOn ? "取消" : "全选");
                h.all.setVisibility(c.count > 0 ? View.VISIBLE : View.GONE);

                h.itemView.setOnClickListener(v -> {
                    if (expanded.contains(c.category)) {
                        expanded.remove(c.category);
                    } else {
                        expanded.add(c.category);
                    }
                    rebuild();
                });
                h.all.setOnClickListener(v -> {
                    // 该分类下所有应用的 id 都在 all 里，扫一遍即可
                    for (Cell x : all) {
                        if (!x.header && c.category.equals(x.category)) {
                            if (allOn) {
                                selected.remove(x.id);
                            } else {
                                selected.add(x.id);
                            }
                        }
                    }
                    dirty = true;
                    expanded.add(c.category);
                    rebuild();
                });
                return;
            }
            ((AppHolder) holder).bind(c);
        }

        @Override
        public int getItemCount() {
            return items.size();
        }
    }

    private static final class HeadHolder extends RecyclerView.ViewHolder {
        final TextView tile;
        final TextView title;
        final TextView picked;
        final TextView all;
        final com.izifeng.www.istorepilot.widget.Glyph arrow;

        HeadHolder(View v) {
            super(v);
            LinearLayout row = (LinearLayout) v;
            tile = (TextView) row.getChildAt(0);
            title = (TextView) row.getChildAt(1);
            picked = (TextView) row.getChildAt(2);
            all = (TextView) row.getChildAt(3);
            arrow = (com.izifeng.www.istorepilot.widget.Glyph) row.getChildAt(4);
        }
    }

    private final class AppHolder extends RecyclerView.ViewHolder {
        private final ImageView icon;
        private final TextView badge;
        private final TextView name;

        AppHolder(View v) {
            super(v);
            FrameLayout box = (FrameLayout) v;
            icon = (ImageView) box.getChildAt(0);
            badge = (TextView) box.getChildAt(1);
            name = (TextView) box.getChildAt(2);
        }

        void bind(final Cell c) {
            name.setText(c.name);
            paintBadge(badge, selected.contains(c.id));
            icon.setTag(c.id);
            itemView.setOnClickListener(v -> {
                int pos = getBindingAdapterPosition();
                if (pos == RecyclerView.NO_POSITION) {
                    return;
                }
                if (selected.contains(c.id)) {
                    selected.remove(c.id);
                } else {
                    selected.add(c.id);
                }
                dirty = true;
                paintBadge(badge, selected.contains(c.id));
                int head = headerIndex(pos);
                if (head >= 0) {
                    adapter.notifyItemChanged(head);
                }
                updateCount();
            });

            Bitmap hit = ICONS.get(String.valueOf(c.id));
            if (hit != null) {
                icon.setImageBitmap(hit);
                return;
            }
            icon.setImageDrawable(null);
            loadIcon(c.id, icon);
        }
    }

    /** 从当前项往上找它所属的分类标题 */
    /** 已选：绿底白勾；未选：灰色描边空圈。两者都在图标内部，不越界 */
    private void paintBadge(TextView b, boolean on) {
        GradientDrawable dot = new GradientDrawable();
        dot.setShape(GradientDrawable.OVAL);
        if (on) {
            dot.setColor(Ui.color(this, R.color.primary));
            dot.setStroke(Ui.dp(this, 1.5f), Ui.color(this, R.color.on_primary));
            b.setText("✓");
            b.setTextColor(Ui.color(this, R.color.on_primary));
        } else {
            // 半透明黑底 + 白描边：浅色图标上靠底看得见，深色图标上靠边看得见
            dot.setColor(0x33000000);
            dot.setStroke(Ui.dp(this, 1.5f), 0xCCFFFFFF);
            b.setText("");
        }
        b.setBackground(dot);
    }

    private int headerIndex(int pos) {
        for (int i = pos - 1; i >= 0; i--) {
            if (adapter.at(i).header) {
                return i;
            }
        }
        return -1;
    }

    private void loadIcon(final int id, final ImageView view) {
        IO.execute(() -> {
            Bitmap bmp = fetchIcon(id);
            if (bmp == null) {
                return;
            }
            ICONS.put(String.valueOf(id), bmp);
            runOnUiThread(() -> {
                Object tag = view.getTag();
                if (tag instanceof Integer && (Integer) tag == id) {
                    view.setImageBitmap(bmp);
                }
            });
        });
    }

    private Bitmap fetchIcon(int id) {
        java.net.HttpURLConnection conn = null;
        try {
            String base = Session.base(this);
            if (Tls.enabled(this)) {
                base = Tls.encryptBase(this, base);
            }
            java.net.URL url = new java.net.URL(base + "/api/v1/appfilter/icon?id=" + id);
            conn = (java.net.HttpURLConnection) url.openConnection();
            if (conn instanceof javax.net.ssl.HttpsURLConnection) {
                Tls.apply(this, (javax.net.ssl.HttpsURLConnection) conn);
            }
            conn.setConnectTimeout(5000);
            conn.setReadTimeout(8000);
            conn.setRequestProperty("Authorization", "Bearer " + Session.token(this));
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

    // ---------------------------------------------------------------- 单元格

    /**
     * 分类行：浅色胶囊（方案 A）+ 左侧分类首字色块（方案 B）。
     *
     * 胶囊让整行看起来是「可点的按钮」；首字方块给每类一个视觉锚点；
     * 展开时胶囊换成主色淡底 + 描边，不用看箭头也知道哪组是开着的。
     */
    private View headView() {
        LinearLayout cap = Ui.row(this);
        cap.setGravity(Gravity.CENTER_VERTICAL);
        cap.setMinimumHeight(Ui.dp(this, 48));
        cap.setPadding(Ui.dp(this, 10), Ui.dp(this, 6), Ui.dp(this, 10), Ui.dp(this, 6));
        RecyclerView.LayoutParams lp = new RecyclerView.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.setMargins(0, Ui.dp(this, 4), 0, Ui.dp(this, 4));
        cap.setLayoutParams(lp);

        // 首字色块：26dp 圆角 8dp，主色 12% 底
        TextView tile = Ui.text(this, "", 11.5f, R.color.primary);
        tile.setGravity(Gravity.CENTER);
        GradientDrawable tb = new GradientDrawable();
        tb.setCornerRadius(Ui.dp(this, 8));
        tb.setColor(soft(R.color.primary, 0.12f));
        tile.setBackground(tb);
        LinearLayout.LayoutParams tlp = new LinearLayout.LayoutParams(
                Ui.dp(this, 26), Ui.dp(this, 26));
        tlp.rightMargin = Ui.dp(this, 10);
        cap.addView(tile, tlp);

        TextView title = Ui.text(this, "", 13f, R.color.text_primary);
        title.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        title.setIncludeFontPadding(false);
        cap.addView(title, new LinearLayout.LayoutParams(0,
                ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        TextView picked = Ui.text(this, "", 11f, R.color.primary);
        picked.setPadding(0, 0, Ui.dp(this, 8), 0);
        cap.addView(picked);

        // 「全选」48dp 高的热区，文字仍 12sp
        TextView all = Ui.text(this, "", 12f, R.color.primary);
        all.setGravity(Gravity.CENTER);
        all.setIncludeFontPadding(false);
        all.setPadding(Ui.dp(this, 10), 0, Ui.dp(this, 10), 0);
        all.setMinWidth(Ui.dp(this, 52));
        all.setMinHeight(Ui.dp(this, 48));
        cap.addView(all);

        com.izifeng.www.istorepilot.widget.Glyph arrow =
                new com.izifeng.www.istorepilot.widget.Glyph(this);
        arrow.setKind(com.izifeng.www.istorepilot.widget.Glyph.CHEVRON_RIGHT);
        arrow.setColor(Ui.color(this, R.color.text_tertiary));
        LinearLayout.LayoutParams alp = new LinearLayout.LayoutParams(
                Ui.dp(this, 16), Ui.dp(this, 16));
        alp.leftMargin = Ui.dp(this, 4);
        cap.addView(arrow, alp);
        return cap;
    }

    /** 胶囊底：折叠时浅灰，展开时主色淡底 + 1px 描边 */
    /** 取主题色加透明度，返回可直接给 Drawable 的 argb */
    private int soft(int colorRes, float alpha) {
        int base = Ui.color(this, colorRes);
        return android.graphics.Color.argb((int) (alpha * 255),
                android.graphics.Color.red(base), android.graphics.Color.green(base),
                android.graphics.Color.blue(base));
    }

    private GradientDrawable capsule(boolean open) {
        GradientDrawable bg = new GradientDrawable();
        bg.setCornerRadius(Ui.dp(this, 14));
        if (open) {
            bg.setColor(soft(R.color.primary, 0.07f));
            bg.setStroke(Math.max(1, Ui.dp(this, 1)), soft(R.color.primary, 0.35f));
        } else {
            bg.setColor(Ui.color(this, R.color.surface));
        }
        return bg;
    }

    private View cellView() {
        FrameLayout box = new FrameLayout(this);
        box.setLayoutParams(new RecyclerView.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        box.setPadding(0, Ui.dp(this, 8), 0, Ui.dp(this, 8));
        box.setClickable(true);
        box.setBackground(ripple());

        ImageView icon = new ImageView(this);
        icon.setScaleType(ImageView.ScaleType.CENTER_CROP);
        GradientDrawable tile = new GradientDrawable();
        tile.setCornerRadius(Ui.dp(this, 12));
        tile.setColor(Ui.color(this, R.color.track));
        icon.setBackground(tile);
        icon.setClipToOutline(true);
        FrameLayout.LayoutParams ilp = new FrameLayout.LayoutParams(
                Ui.dp(this, 44), Ui.dp(this, 44));
        ilp.gravity = Gravity.TOP | Gravity.CENTER_HORIZONTAL;
        ilp.topMargin = Ui.dp(this, 2);
        box.addView(icon, ilp);

        // 角标压在图标内部右上角，不越出图标边界；
        // 未选是灰色空圈，已选是绿底白勾 —— 两者都有标记，不用靠"有没有"来判断
        TextView badge = Ui.text(this, "", 9f, R.color.on_primary);
        badge.setGravity(Gravity.CENTER);
        badge.setVisibility(View.VISIBLE);
        FrameLayout.LayoutParams blp = new FrameLayout.LayoutParams(
                Ui.dp(this, 15), Ui.dp(this, 15));
        blp.gravity = Gravity.TOP | Gravity.END;
        // 往里收一点：贴边太外会压到图标圆角，视觉上像挂在外框上
        blp.topMargin = Ui.dp(this, 1);
        blp.rightMargin = Ui.dp(this, 10);
        box.addView(badge, blp);

        TextView name = Ui.text(this, "", 10.5f, R.color.text_primary);
        name.setGravity(Gravity.CENTER);
        name.setMaxLines(1);
        name.setEllipsize(android.text.TextUtils.TruncateAt.END);
        name.setTypeface(Typeface.create("sans-serif", Typeface.NORMAL));
        FrameLayout.LayoutParams nlp = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        nlp.gravity = Gravity.TOP;
        nlp.topMargin = Ui.dp(this, 50);
        box.addView(name, nlp);
        return box;
    }

    private android.graphics.drawable.Drawable ripple() {
        GradientDrawable bg = new GradientDrawable();
        bg.setCornerRadius(Ui.dp(this, 12));
        bg.setColor(android.graphics.Color.TRANSPARENT);
        return new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(
                        Ui.color(this, R.color.ripple)), bg, null);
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
