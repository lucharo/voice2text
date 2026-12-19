/* Dictation leaderboard: v2t's setups beside the apps Voice Arena publishes (data: dictation-leaderboard.json,
   written by utils/asr_grid/leaderboard.py site). A sortable table with bars, then two Pareto charts. */
(() => {
  "use strict";
  const SVG = "http://www.w3.org/2000/svg";
  const el = (tag, cls, text) => {
    const node = document.createElement(tag);
    if (cls) node.className = cls;
    if (text !== undefined) node.textContent = text;
    return node;
  };
  const svg = (tag, attrs = {}, text) => {
    const node = document.createElementNS(SVG, tag);
    for (const [k, v] of Object.entries(attrs)) node.setAttribute(k, v);
    if (text !== undefined) node.textContent = text;
    return node;
  };
  const KIND = { asr: "speech model alone", hybrid: "speech model + cleanup", clean: "speech model in its clean mode", app: "" };
  const group = (row) => (row.who === "ours" ? "ours" : row.open ? "open" : "closed");
  const GROUP = { ours: "v2t setup, open source", open: "App, open source", closed: "App, closed source" };
  const TAG = { ours: "v2t", open: "App · open source", closed: "App · closed source" };
  const short = (name) => name.replace("Parakeet v3 Core ML (v2t default)", "Parakeet v3 (v2t default)")
    .replace("Cohere Transcribe 2", "Cohere 2").replace(" + Qwen3.5 0.8B cleanup", " + cleanup").replace(", clean mode", ", clean");

  // marker shapes: a circle for open source, a solid square for closed; v2t's own circles are filled, open apps' hollow
  function marker(row, x, y, r = 5.5) {
    const closed = group(row) === "closed";
    const side = r * 1.7;
    const shape = closed
      ? svg("rect", { x: x - side / 2, y: y - side / 2, width: side, height: side })
      : svg("circle", { cx: x, cy: y, r });
    shape.setAttribute("class", `lb-mark lb-mark--${group(row)}`);
    return shape;
  }

  function table(data, root) {
    const state = { show: "all", sort: "zer" };
    const wrap = el("div", "lb-table-wrap");
    const controls = el("div", "lb-controls");
    controls.setAttribute("role", "group");
    controls.setAttribute("aria-label", "Show");
    const filters = [["all", "All"], ["ours", "v2t setups"], ["apps", "Apps"]];
    const scroll = el("div", "lb-scroll");
    const render = (focus) => {
      for (const b of controls.querySelectorAll("button")) b.setAttribute("aria-pressed", String(b.value === state.show));
      const rows = data.rows.filter((r) => state.show === "all" || (state.show === "ours") === (r.who === "ours"));
      const key = { zer: (r) => -r.zer, edits: (r) => r.edits, wait: (r) => (r.wait_s ?? Infinity) }[state.sort];
      rows.sort((a, b) => key(a) - key(b) || a.edits - b.edits);
      const maxEdits = Math.max(...data.rows.map((r) => r.edits));
      const t = el("table", "lb-table");
      const head = el("tr");
      const cols = [["", null], ["Setup", null], ["Drafts needing no edit", "zer"], ["Characters edited", "edits"], ["Wait", "wait"]];
      for (const [label, sortKey] of cols) {
        const th = el("th");
        th.scope = "col";
        if (sortKey) {
          const b = el("button", "lb-sort", label + (state.sort === sortKey ? (sortKey === "zer" ? " ↓" : " ↑") : ""));
          b.type = "button";
          b.dataset.sort = sortKey;
          b.addEventListener("click", () => { state.sort = sortKey; render(sortKey); });
          th.setAttribute("aria-sort", state.sort === sortKey ? (sortKey === "zer" ? "descending" : "ascending") : "none");
          th.append(b);
        } else th.textContent = label;
        head.append(th);
      }
      const thead = el("thead");
      thead.append(head);
      const body = el("tbody");
      rows.forEach((r, i) => {
        const tr = el("tr", `lb-row lb-row--${group(r)}${r.name.includes("v2t default") ? " lb-row--default" : ""}`);
        tr.append(el("td", "lb-rank", String(i + 1)));
        const name = el("td", "lb-name");
        const icon = svg("svg", { width: 14, height: 14, viewBox: "0 0 14 14", "aria-hidden": "true" });
        icon.append(marker(r, 7, 7, 4.6));
        const title = el("span", "lb-title", r.name);
        const tag = el("span", "lb-tag", r.who === "ours" ? `${TAG.ours} · ${KIND[r.kind]}` : TAG[group(r)]);
        if (r.code && r.who !== "ours") {
          const a = el("a", "lb-tag", `${TAG[group(r)]} ↗`);
          a.href = r.code;
          a.rel = "noopener";
          tag.replaceWith(a);
          name.append(icon, title, a);
        } else name.append(icon, title, tag);
        const zer = el("td", "lb-bar-cell");
        const track = el("div", "lb-track");
        const ci = el("div", "lb-ci");
        ci.style.left = `${r.zer_ci[0]}%`;
        ci.style.width = `${r.zer_ci[1] - r.zer_ci[0]}%`;
        const fill = el("div", "lb-fill");
        fill.style.width = `${r.zer}%`;
        track.append(fill, ci);
        track.title = `95% interval ${r.zer_ci[0].toFixed(1)} to ${r.zer_ci[1].toFixed(1)}%`;
        zer.append(track, el("span", "lb-num", `${r.zer.toFixed(1)}%`));
        const edits = el("td", "lb-bar-cell lb-bar-cell--edits");
        const etrack = el("div", "lb-track");
        const efill = el("div", "lb-fill lb-fill--edits");
        efill.style.width = `${(100 * r.edits) / maxEdits}%`;
        etrack.append(efill);
        edits.append(etrack, el("span", "lb-num", `${r.edits.toFixed(2)}%`));
        const wait = el("td", "lb-wait");
        wait.append(el("span", "lb-num", r.wait_s == null ? "–" : `${r.wait_s.toFixed(2)} s`));
        tr.append(name, zer, edits, wait);
        body.append(tr);
      });
      t.append(el("caption", "bench-sr-only", "Dictation leaderboard"), thead, body);
      scroll.replaceChildren(t);
      if (focus) scroll.querySelector(`[data-sort="${focus}"]`)?.focus({ preventScroll: true });
    };
    for (const [value, label] of filters) {
      const b = el("button", "bench-tab", label);
      b.type = "button";
      b.value = value;
      b.addEventListener("click", () => { state.show = value; render(); });
      controls.append(b);
    }
    render();
    const meta = el("p", "lb-meta", `Judges: for v2t's setups, ${data.judge}; for the apps, ${data.apps_judge}. ` +
      (data.same_edits_judge ? "Characters edited has the same judge on both sides." : "Characters edited was judged differently on the two sides."));
    wrap.append(controls, scroll, meta);
    root.append(wrap);
  }

  // lower-left (or upper-left) Pareto front of rows on (x, y), for one group of rows
  function front(rows, better) {
    const out = [];
    let best = better === "high" ? -Infinity : Infinity;
    for (const r of [...rows].sort((a, b) => a.x - b.x || (better === "high" ? b.y - a.y : a.y - b.y))) {
      if (better === "high" ? r.y > best : r.y < best) { out.push(r); best = r.y; }
    }
    return out;
  }

  function pareto(data, opts) {
    const W = 980, H = 470, m = { l: 64, r: 24, t: 18, b: 56 };
    const rows = data.rows.filter((r) => r.wait_s != null).map((r) => ({ ...r, x: r.wait_s, y: r[opts.field] }));
    const xs = rows.map((r) => r.x);
    const lx0 = Math.log10(Math.min(...xs) / 1.4), lx1 = Math.log10(Math.max(...xs) * 1.4);
    const X = (v) => m.l + ((Math.log10(v) - lx0) / (lx1 - lx0)) * (W - m.l - m.r);
    const [y0, y1] = opts.range;
    const Y = (v) => H - m.b - ((v - y0) / (y1 - y0)) * (H - m.t - m.b);
    const figure = el("figure", "lb-chart");
    const s = svg("svg", { viewBox: `0 0 ${W} ${H}`, role: "img", "aria-label": opts.title });
    for (const t of opts.yticks) {
      s.append(svg("line", { x1: m.l, x2: W - m.r, y1: Y(t), y2: Y(t), class: "lb-grid" }),
        svg("text", { x: m.l - 8, y: Y(t) + 4, "text-anchor": "end", class: "lb-axis" }, opts.ytick(t)));
    }
    for (const t of [0.1, 0.2, 0.3, 0.5, 1, 2]) {
      if (Math.log10(t) < lx0 || Math.log10(t) > lx1) continue;
      s.append(svg("line", { x1: X(t), x2: X(t), y1: H - m.b, y2: H - m.b + 5, class: "lb-tick" }),
        svg("text", { x: X(t), y: H - m.b + 19, "text-anchor": "middle", class: "lb-axis" }, `${t} s`));
    }
    s.append(svg("line", { x1: m.l, x2: W - m.r, y1: H - m.b, y2: H - m.b, class: "lb-tick" }),
      svg("text", { x: (m.l + W - m.r) / 2, y: H - 10, "text-anchor": "middle", class: "lb-axis lb-axis--title" }, "Wait after you stop speaking, median (log scale)"),
      svg("text", { x: 14, y: (m.t + H - m.b) / 2, "text-anchor": "middle", transform: `rotate(-90 14 ${(m.t + H - m.b) / 2})`, class: "lb-axis lb-axis--title" }, opts.ylabel));
    // one front per kind of source: solid for open source, dashed for closed
    for (const [g, cls] of [["open", "lb-front"], ["closed", "lb-front lb-front--closed"]]) {
      const f = front(rows.filter((r) => (g === "open") === (group(r) !== "closed")), opts.better);
      if (f.length > 1) s.append(svg("polyline", { points: f.map((r) => `${X(r.x)},${Y(r.y)}`).join(" "), class: cls }));
      for (const r of f) r.onFront = true;
    }
    // every marker counts as taken, so no name covers a point
    const placed = rows.map((r) => ({ x0: X(r.x) - 7, x1: X(r.x) + 7, y0: Y(r.y) - 7, y1: Y(r.y) + 7 }));
    for (const r of [...rows].sort((a, b) => Number(!!b.onFront) - Number(!!a.onFront))) {
      const g = svg("g", { class: "lb-point", tabindex: "0" });
      g.append(svg("title", {}, `${r.name}: ${opts.ytick(r.y)} at ${r.x.toFixed(2)} s`), marker(r, X(r.x), Y(r.y), r.onFront ? 6.5 : 5));
      s.append(g);
      // a name beside each point, wherever it clears the names already placed
      const label = short(r.name);
      const w = label.length * 7, h = 16;
      for (const [dx, dy, anchor] of [[9, 4, "start"], [-9, 4, "end"], [9, -10, "start"], [-9, -10, "end"], [9, 17, "start"], [-9, 17, "end"]]) {
        const x0 = anchor === "start" ? X(r.x) + dx : X(r.x) + dx - w;
        const box = { x0, x1: x0 + w, y0: Y(r.y) + dy - 11, y1: Y(r.y) + dy - 11 + h };
        const inside = box.x0 > m.l && box.x1 < W - m.r && box.y0 > m.t && box.y1 < H - m.b;
        const clear = placed.every((b) => box.x1 < b.x0 || box.x0 > b.x1 || box.y1 < b.y0 || box.y0 > b.y1);
        if (inside && clear) {
          placed.push(box);
          s.append(svg("text", { x: X(r.x) + dx, y: Y(r.y) + dy, "text-anchor": anchor, class: `lb-label${r.onFront ? " lb-label--front" : ""}` }, label));
          break;
        }
      }
    }
    const scrollBox = el("div", "lb-chart-scroll");
    scrollBox.append(s);
    figure.append(el("h3", "lb-chart-title", opts.title), el("p", "bench-direction", opts.direction), scrollBox);
    return figure;
  }

  function legend() {
    const box = el("div", "lb-legend");
    for (const g of ["ours", "open", "closed"]) {
      const item = el("span", "lb-legend-item");
      const icon = svg("svg", { width: 16, height: 16, viewBox: "0 0 16 16", "aria-hidden": "true" });
      icon.append(marker({ who: g === "ours" ? "ours" : "app", open: g !== "closed" }, 8, 8, 5));
      item.append(icon, el("span", "", GROUP[g]));
      box.append(item);
    }
    for (const [cls, label] of [["", "best trade-offs, open source"], [" lb-front--closed", "best trade-offs, closed source"]]) {
      const item = el("span", "lb-legend-item");
      const icon = svg("svg", { width: 26, height: 10, viewBox: "0 0 26 10", "aria-hidden": "true" });
      icon.append(svg("line", { x1: 1, x2: 25, y1: 5, y2: 5, class: `lb-front${cls}` }));
      item.append(icon, el("span", "", label));
      box.append(item);
    }
    return box;
  }

  async function initialize() {
    for (const root of document.querySelectorAll("[data-v2t-leaderboard]")) {
      if (root.dataset.bound) continue;
      root.dataset.bound = "true";
      try {
        const response = await fetch(new URL(root.dataset.source, document.baseURI));
        if (!response.ok) throw new Error(`HTTP ${response.status}`);
        const data = await response.json();
        root.replaceChildren();
        if (root.dataset.view === "pareto") {
          const grid = el("div", "lb-charts");
          grid.append(
            pareto(data, { field: "zer", title: "Drafts needing no edit against wait", direction: "Higher and further left is better",
              ylabel: "Drafts needing no edit", range: [0, 100], yticks: [0, 20, 40, 60, 80, 100], ytick: (v) => `${Math.round(v)}%`, better: "high" }),
            pareto(data, { field: "edits", title: "Characters edited against wait", direction: "Lower and further left is better",
              ylabel: "Characters edited", range: [0, 3], yticks: [0, 0.5, 1, 1.5, 2, 2.5, 3], ytick: (v) => `${v.toFixed(1)}%`, better: "low" }));
          root.append(legend(), grid);
        } else table(data, root);
        root.dataset.ready = "true";
      } catch (error) {
        root.replaceChildren(el("p", "bench-loading", "The leaderboard could not be loaded. Reload the page or download the data below."));
        console.error("V2T leaderboard:", error.message);
      }
    }
  }
  if (typeof document$ !== "undefined") document$.subscribe(initialize);
  else if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", initialize);
  else initialize();
})();
