/* AeroFlow website - single-page app (no build step).
   Pages: #home #board #network #weather #analytics #quality #ops
   Data:  /data/*  (analytics, read-only)   /api/*  (Part 2 REST API: login, roles, operations) */
(() => {
  "use strict";

  // ------------------------------------------------------------------ state & helpers
  const store = {
    get(k, d) { try { return sessionStorage.getItem(k) ?? d; } catch (e) { return d; } },
    set(k, v) { try { v == null ? sessionStorage.removeItem(k) : sessionStorage.setItem(k, v); } catch (e) { /* private mode */ } },
  };
  const S = { lang: store.get("lang", "en"), token: store.get("token", null), user: null,
              source: store.get("source", "BTS"), charts: [], timers: [], route: null };
  const $ = (sel, root = document) => root.querySelector(sel);
  const app = $("#app");
  const t = (k) => (I18N[S.lang] && I18N[S.lang][k]) || I18N.en[k] || k;
  const esc = (v) => String(v ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  const fmt = (v, d = 0) => (v == null || v === "" || Number.isNaN(Number(v))) ? "–"
    : Number(v).toLocaleString("en-US", { minimumFractionDigits: d, maximumFractionDigits: d });
  const pct = (a, b, d = 1) => (b ? (100 * a / b).toFixed(d) + "%" : "–");
  const time = (iso) => iso ? new Date(iso).toISOString().slice(0, 16).replace("T", " ") : "–";
  const COLORS = { green: "#22c55e", amber: "#f5b301", red: "#ef4444", blue: "#3b82f6", cyan: "#22d3ee", violet: "#a78bfa", grid: "#1e2c4d", text: "#8b9bb8" };

  async function getJSON(url, opts = {}) {
    const headers = { "Content-Type": "application/json", ...(opts.headers || {}) };
    if (S.token && url.startsWith("/api/")) headers.Authorization = "Bearer " + S.token;
    const res = await fetch(url, { ...opts, headers });
    let body = null;
    try { body = await res.json(); } catch (e) { body = null; }
    if (!res.ok) {
      const err = new Error((body && body.detail) ? (typeof body.detail === "string" ? body.detail : JSON.stringify(body.detail)) : res.statusText);
      err.status = res.status; throw err;
    }
    return body;
  }

  function toast(msg, isErr = false) {
    const el = $("#toast");
    el.textContent = msg; el.classList.toggle("err", isErr); el.classList.remove("hidden");
    clearTimeout(toast._t); toast._t = setTimeout(() => el.classList.add("hidden"), 4200);
  }
  const loader = () => `<div class="loader"><div class="spinner"></div>${esc(t("common.loading"))}</div>`;
  const empty = (msg) => `<div class="empty">${esc(msg || t("common.empty"))}</div>`;
  const pill = (v) => `<span class="pill ${esc(v)}">${esc(v ?? "–")}</span>`;

  function cleanup() {
    S.charts.forEach((c) => { try { c.destroy(); } catch (e) { /* already gone */ } });
    S.charts = [];
    S.timers.forEach(clearInterval); S.timers = [];
    $("#tooltip").classList.add("hidden");
  }

  // count-up animation for big numbers
  function countUp(root = app) {
    root.querySelectorAll("[data-count]").forEach((el) => {
      const target = Number(el.dataset.count) || 0;
      const dec = Number(el.dataset.dec || 0);
      if (window.matchMedia("(prefers-reduced-motion: reduce)").matches || target === 0) { el.textContent = fmt(target, dec); return; }
      const start = performance.now(), dur = 1100;
      const step = (now) => {
        const p = Math.min(1, (now - start) / dur), e = 1 - Math.pow(1 - p, 3);
        el.textContent = fmt(target * e, dec);
        if (p < 1) requestAnimationFrame(step);
      };
      requestAnimationFrame(step);
    });
  }

  function kpi(label, value, cls = "", sub = "", dec = 0) {
    return `<div class="card kpi ${cls}"><div class="label">${esc(label)}</div>
      <div class="value" data-count="${Number(value) || 0}" data-dec="${dec}">${fmt(value, dec)}</div>
      ${sub ? `<div class="sub">${sub}</div>` : ""}</div>`;
  }

  function table(rows, cols, opts = {}) {
    if (!rows || !rows.length) return empty(opts.empty);
    const head = cols.map((c) => `<th class="${c.num ? "num" : ""}">${esc(c.label)}</th>`).join("");
    const body = rows.map((r) => "<tr>" + cols.map((c) => {
      const v = r[c.key];
      const html = c.render ? c.render(v, r) : (c.num ? fmt(v, c.dec || 0) : esc(v ?? "–"));
      return `<td class="${c.num ? "num" : ""} ${c.wrap ? "wrap" : ""}">${html}</td>`;
    }).join("") + "</tr>").join("");
    return `<div class="table-wrap"><table><thead><tr>${head}</tr></thead><tbody>${body}</tbody></table></div>`;
  }

  function sourceSwitch() {
    const opt = [["BTS", t("common.real")], ["SIMULATOR", t("common.sim")], ["ALL", t("common.all")]];
    return `<div class="seg" role="group">${opt.map(([v, l]) =>
      `<button type="button" data-source="${v}" class="${S.source === v ? "on" : ""}">${esc(l)}</button>`).join("")}</div>`;
  }
  function bindSource(rerender) {
    app.querySelectorAll("[data-source]").forEach((b) => b.addEventListener("click", () => {
      S.source = b.dataset.source; store.set("source", S.source); rerender();
    }));
  }

  // ------------------------------------------------------------------ charts
  Chart.defaults.color = COLORS.text;
  Chart.defaults.borderColor = COLORS.grid;
  Chart.defaults.font.family = getComputedStyle(document.documentElement).getPropertyValue("--font");
  function chart(canvas, config) {
    const c = new Chart(canvas, config); S.charts.push(c); return c;
  }
  const baseOpts = (extra = {}) => {
    const { plugins = {}, ...rest } = extra;
    return {
      responsive: true, maintainAspectRatio: false, animation: { duration: 700 }, ...rest,
      plugins: { ...plugins,
        legend: { display: false, ...(plugins.legend || {}) },
        tooltip: { backgroundColor: "#0a1120", borderColor: "#2a3c66", borderWidth: 1, padding: 10, ...(plugins.tooltip || {}) } },
    };
  };

  // ------------------------------------------------------------------ world map (D3, fully offline)
  let WORLD = null;
  async function world() {
    if (!WORLD) {
      const topo = await getJSON("/static/data/countries-110m.json");
      WORLD = topojson.feature(topo, topo.objects.countries);
    }
    return WORLD;
  }
  async function drawMap(svgEl, points, { radius, color, onHover, onClick }) {
    const w = svgEl.clientWidth || 900, h = svgEl.clientHeight || 500;
    const svg = d3.select(svgEl).attr("viewBox", `0 0 ${w} ${h}`);
    svg.selectAll("*").remove();
    const proj = d3.geoNaturalEarth1().fitExtent([[10, 10], [w - 10, h - 10]], { type: "Sphere" });
    const path = d3.geoPath(proj);
    const g = svg.append("g");
    g.append("path").attr("class", "sphere").attr("d", path({ type: "Sphere" }));
    g.append("path").attr("class", "graticule").attr("d", path(d3.geoGraticule10()));
    g.append("g").selectAll("path").data((await world()).features).join("path").attr("class", "land").attr("d", path);
    const dots = g.append("g").selectAll("circle")
      .data(points.filter((p) => p.longitude != null && p.latitude != null).sort((a, b) => radius(b) - radius(a)))
      .join("circle")
      .attr("cx", (p) => proj([p.longitude, p.latitude])[0]).attr("cy", (p) => proj([p.longitude, p.latitude])[1])
      .attr("r", 0).attr("fill", color).attr("fill-opacity", 0.8).attr("stroke", "#05080f").attr("stroke-width", 0.6);
    dots.transition().duration(800).delay((_, i) => Math.min(i, 400) * 1.5).attr("r", radius);
    const tip = $("#tooltip");
    dots.on("mousemove", (ev, p) => {
      tip.innerHTML = onHover(p); tip.classList.remove("hidden");
      const x = Math.min(ev.clientX + 14, window.innerWidth - 280);
      tip.style.left = x + "px"; tip.style.top = (ev.clientY + 14) + "px";
    }).on("mouseleave", () => tip.classList.add("hidden"))
      .on("click", (_, p) => onClick && onClick(p));
    svg.call(d3.zoom().scaleExtent([1, 8]).on("zoom", (ev) => {
      g.attr("transform", ev.transform);
      dots.attr("r", (p) => radius(p) / Math.sqrt(ev.transform.k));
    }));
  }

  // ------------------------------------------------------------------ pages
  const PAGES = {};

  PAGES.home = async () => {
    app.innerHTML = loader();
    const h = await getJSON("/data/hero");
    const steps = [
      ["1", "p1", "Ruaa", ["Python", "APIs", "SQL"]],
      ["2", "p2", "Mohamed Nader", ["PostgreSQL", "FastAPI", "Python"]],
      ["3", "p3", "Shaza", ["Kafka", "Spark Streaming"]],
      ["4", "p4", "Mohamed Mortada", ["Spark SQL", "Parquet", "Iceberg"]],
      ["5", "p5", "Mohamed Hazem", ["dbt", "SQL", "SCD2"]],
      ["6", "p6", "Omar", ["Streamlit", "Web"]],
    ];
    app.innerHTML = `
      <section class="hero fade-in">
        <div>
          <span class="badge-live"><i class="live-dot"><i></i></i>${esc(t("home.live"))}</span>
          <h1>${esc(t("home.title1"))} <span>${esc(t("home.title2"))}</span></h1>
          <p>${esc(t("home.lead"))}</p>
          <div class="cta">
            <button class="primary" type="button" data-go="#board">${esc(t("home.cta1"))}</button>
            <button type="button" data-go="#analytics">${esc(t("home.cta2"))}</button>
          </div>
        </div>
        <div class="hero-stats">
          ${kpi(t("home.airports"), h.airports)}
          ${kpi(t("home.countries"), h.countries, "violet")}
          ${kpi(t("home.real"), h.real_flights, "green")}
          ${kpi(t("home.sim"), h.simulated_flights, "amber")}
          ${kpi(t("home.pax"), h.passengers)}
          ${kpi(t("home.events"), h.events, "violet")}
          ${kpi(t("home.weather"), h.weather)}
          ${kpi(t("home.checks"), h.checks_passed, "green", h.checks ? `<bdi dir="ltr">${fmt(h.checks_passed)} / ${fmt(h.checks)}</bdi>` : "")}
        </div>
      </section>
      <h2 class="section-title">${esc(t("home.pipeTitle"))}</h2>
      <p class="section-sub">${esc(t("home.pipeSub"))}</p>
      <div class="pipeline fade-in">
        ${steps.map(([n, k, who, tags]) => `<div class="step"><div class="n">${n}</div>
          <h4>${esc(t(k + ".t"))}</h4><div class="who">${esc(who)}</div>
          <p>${esc(t(k + ".d"))}</p><div class="tags">${tags.map((x) => `<span class="tag">${esc(x)}</span>`).join("")}</div></div>`).join("")}
      </div>`;
    countUp();
    app.querySelectorAll("[data-go]").forEach((b) => b.addEventListener("click", () => { location.hash = b.dataset.go; }));
  };

  PAGES.board = async () => {
    app.innerHTML = loader();
    const hubs = await getJSON("/data/hubs");
    let airport = store.get("boardAirport", "CAI");
    if (hubs.length && !hubs.some((x) => x.iata_code === airport)) airport = hubs[0].iata_code;
    app.innerHTML = `
      <div class="page-head fade-in"><div><h1>${esc(t("board.title"))}</h1><p>${esc(t("board.sub"))}</p></div>
        <div class="toolbar"><label class="muted">${esc(t("board.airport"))}</label>
          <select id="boardAirport">${hubs.map((x) => `<option value="${esc(x.iata_code)}" ${x.iata_code === airport ? "selected" : ""}>${esc(x.iata_code)} · ${esc(x.city)}</option>`).join("")}</select>
          <button type="button" id="boardRefresh">${esc(t("common.refresh"))}</button></div></div>
      <div class="grid g2" id="boards">${loader()}</div>`;
    const draw = async () => {
      let rows = [];
      try { rows = await getJSON("/data/board/" + encodeURIComponent(airport)); } catch (e) { toast(t("common.error"), true); }
      const side = (dir) => {
        const list = rows.filter((r) => r.direction === dir);
        const body = list.length ? `<table><thead><tr><th>${esc(t("board.time"))}</th><th>${esc(t("board.flight"))}</th>
          <th>${esc(dir === "DEP" ? t("board.to") : t("board.from"))}</th>${dir === "DEP" ? `<th>${esc(t("board.gate"))}</th>` : ""}
          <th>${esc(t("board.exp"))}</th><th>${esc(t("board.status"))}</th></tr></thead><tbody>${list.map((r) => `<tr>
          <td><span class="flip">${esc(r.sched_local)}</span></td><td><span class="flip">${esc(r.flight)}</span></td>
          <td class="city">${esc(r.other_city)} <span class="muted">${esc(r.other_iata)}</span></td>
          ${dir === "DEP" ? `<td>${esc(r.gate || "–")}</td>` : ""}
          <td>${r.delay_min > 0 ? `<span class="late">${esc(r.expected_local)}</span>` : esc(r.expected_local)}</td>
          <td>${pill(r.status)}</td></tr>`).join("")}</tbody></table>` : empty(t("board.none"));
        return `<div class="board"><div class="board-head"><h3>${dir === "DEP" ? "⟶" : "⟵"} ${esc(dir === "DEP" ? t("board.dep") : t("board.arr"))}</h3>
          <span class="muted small">${esc(airport)} · ${fmt(list.length)}</span></div><div class="table-wrap" style="max-height:640px">${body}</div></div>`;
      };
      $("#boards").innerHTML = side("DEP") + side("ARR");
    };
    $("#boardAirport").addEventListener("change", (e) => { airport = e.target.value; store.set("boardAirport", airport); draw(); });
    $("#boardRefresh").addEventListener("click", draw);
    await draw();
    S.timers.push(setInterval(draw, 30000));
  };

  PAGES.network = async () => {
    app.innerHTML = loader();
    const d = await getJSON("/data/network?source=" + S.source);
    const s = d.summary || {};
    const maxDep = Math.max(1, ...d.airports.map((a) => a.departures || 0));
    app.innerHTML = `
      <div class="page-head fade-in"><div><h1>${esc(t("net.title"))}</h1><p>${esc(t("net.sub"))}</p></div>${sourceSwitch()}</div>
      <div class="grid g4">${kpi(t("net.airports"), s.airports)}${kpi(t("net.countries"), s.countries, "violet")}
        ${kpi(t("net.hubs"), s.hubs, "red")}${kpi(t("net.routes"), s.routes, "green")}</div>
      <div class="grid mt" style="grid-template-columns: minmax(0,3fr) minmax(0,1fr)">
        <div class="card"><svg class="map" id="netMap" role="img" aria-label="${esc(t("net.title"))}"></svg>
          <div class="legend"><span><i style="background:${COLORS.red}"></i>${esc(t("net.hub"))}</span><span><i style="background:${COLORS.cyan}"></i>${esc(t("net.airport"))}</span></div></div>
        <div class="card" id="apInfo"><h3>${esc(t("net.info"))}</h3><p class="muted">${esc(t("net.pick"))}</p></div>
      </div>
      <div class="card mt"><h3>${esc(t("net.routesTitle"))}</h3>${table(d.routes, [
        { key: "route_code", label: t("net.route") }, { key: "haul_type", label: t("net.haul") },
        { key: "flights", label: t("net.flights"), num: true }, { key: "delayed_pct", label: t("net.delayedPct"), num: true, dec: 1 },
        { key: "avg_arr_delay_min", label: t("net.avgArr"), num: true, dec: 1 }])}</div>`;
    bindSource(PAGES.network);
    countUp();
    const info = (a) => {
      $("#apInfo").innerHTML = `<h3>${esc(a.iata_code)} ${a.is_hub ? pill("HUB") : ""}</h3>
        <div style="font-size:17px;font-weight:600">${esc(a.airport_name)}</div><p class="muted">${esc(a.city)}, ${esc(a.country_name)}</p>
        <dl class="detail-list"><dt>${esc(t("net.tz"))}</dt><dd>${esc(a.timezone)}</dd>
        <dt>${esc(t("net.coords"))}</dt><dd>${fmt(a.latitude, 3)}, ${fmt(a.longitude, 3)}</dd>
        <dt>${esc(t("net.dep"))}</dt><dd>${fmt(a.departures)}</dd>
        <dt>${esc(t("net.ontime"))}</dt><dd>${a.on_time_pct == null ? "–" : fmt(a.on_time_pct, 1) + "%"}</dd></dl>`;
    };
    // start with Cairo when it has flights in this view, otherwise with the busiest airport
    const cai = d.airports.find((a) => a.iata_code === "CAI");
    const busiest = [...d.airports].sort((a, b) => (b.departures || 0) - (a.departures || 0))[0];
    const first = cai && cai.departures > 0 ? cai : busiest;
    if (first) info(first);
    await drawMap($("#netMap"), d.airports, {
      radius: (a) => (a.is_hub ? 4.5 : 1.8) + 9 * Math.sqrt((a.departures || 0) / maxDep),
      color: (a) => (a.is_hub ? COLORS.red : COLORS.cyan),
      onHover: (a) => `<b>${esc(a.iata_code)}</b> · ${esc(a.airport_name)}<br>${esc(a.city)}, ${esc(a.country_name)}<br>${esc(t("net.dep"))}: ${fmt(a.departures)}`,
      onClick: info,
    });
  };

  PAGES.weather = async () => {
    app.innerHTML = loader();
    const all = await getJSON("/data/weather");
    if (!all.length) { app.innerHTML = empty(); return; }
    all.sort((a, b) => a.iata_code.localeCompare(b.iata_code));
    let pick = store.get("wxAirport", "CAI");
    if (!all.some((w) => w.iata_code === pick)) pick = all[0].iata_code;
    app.innerHTML = `
      <div class="page-head fade-in"><div><h1>${esc(t("wx.title"))}</h1><p>${esc(t("wx.sub"))}</p></div>
        <div class="toolbar"><input id="wxSearch" list="wxList" value="${esc(pick)}" placeholder="IATA" style="width:120px" maxlength="3">
        <datalist id="wxList">${all.map((w) => `<option value="${esc(w.iata_code)}">${esc(w.city)}</option>`).join("")}</datalist></div></div>
      <div class="grid" style="grid-template-columns:minmax(0,1fr) minmax(0,2fr)">
        <div class="card" id="wxNow"></div>
        <div class="card"><h3>${esc(t("wx.temp"))}</h3><div class="chart-box"><canvas id="wxChart"></canvas></div></div>
      </div>
      <div class="card mt"><h3>${esc(t("wx.map"))}</h3><svg class="map" id="wxMap" role="img" aria-label="${esc(t("wx.map"))}"></svg>
        <div class="legend">${["VFR", "MVFR", "IFR", "LIFR"].map((c) => `<span><i style="background:${catColor(c)}"></i>${c}</span>`).join("")}
        <span>${esc(t("wx.legend"))}</span></div></div>`;
    let wxChart = null;
    const show = async (code) => {
      const w = all.find((x) => x.iata_code === code); if (!w) return;
      pick = code; store.set("wxAirport", code);
      $("#wxNow").innerHTML = `<h3>${esc(w.iata_code)} · ${esc(w.city)} ${pill(w.flight_category || "–")}</h3>
        <div class="big-temp">${w.temp_c == null ? "–" : fmt(w.temp_c, 0) + "°"}</div>
        <p class="muted">${esc(w.airport_name)}</p>
        <dl class="detail-list"><dt>${esc(t("wx.wind"))}</dt><dd>${fmt(w.wind_speed_kt)} kt · ${fmt(w.wind_dir_deg)}°</dd>
          <dt>${esc(t("wx.vis"))}</dt><dd>${fmt(w.visibility_sm, 1)} sm</dd><dt>${esc(t("wx.pressure"))}</dt><dd>${fmt(w.pressure_hpa)} hPa</dd>
          <dt>${esc(t("wx.clouds"))}</dt><dd>${esc(w.cloud_cover || "–")}</dd><dt>${esc(t("wx.observed"))}</dt><dd>${esc(time(w.obs_time_utc))} UTC</dd></dl>
        <div class="metar mt">${esc(w.raw_metar || "")}</div>`;
      const hist = await getJSON("/data/weather/" + encodeURIComponent(code));
      if (wxChart) { wxChart.destroy(); S.charts = S.charts.filter((c) => c !== wxChart); }
      wxChart = chart($("#wxChart"), { type: "line",
        data: { labels: hist.map((r) => time(r.obs_time_utc).slice(5)), datasets: [{ data: hist.map((r) => r.temp_c),
          borderColor: COLORS.cyan, backgroundColor: "rgba(34,211,238,.12)", fill: true, tension: .35, pointRadius: 0, borderWidth: 2 }] },
        options: baseOpts({ scales: { x: { ticks: { maxTicksLimit: 8 } }, y: { ticks: { callback: (v) => v + "°" } } } }) });
    };
    $("#wxSearch").addEventListener("change", (e) => { const v = e.target.value.trim().toUpperCase(); if (all.some((w) => w.iata_code === v)) show(v); });
    await show(pick);
    await drawMap($("#wxMap"), all, { radius: () => 3, color: (w) => catColor(w.flight_category),
      onHover: (w) => `<b>${esc(w.iata_code)}</b> · ${esc(w.city)}<br>${w.temp_c == null ? "–" : fmt(w.temp_c, 0) + "°C"} · ${esc(w.flight_category || "–")}`,
      onClick: (w) => { $("#wxSearch").value = w.iata_code; show(w.iata_code); window.scrollTo({ top: 0, behavior: "smooth" }); } });
  };
  function catColor(c) { return { VFR: COLORS.green, MVFR: COLORS.blue, IFR: COLORS.red, LIFR: COLORS.violet }[c] || "#475569"; }

  PAGES.analytics = async () => {
    app.innerHTML = loader();
    const [ov, an] = await Promise.all([getJSON("/data/overview?source=" + S.source), getJSON("/data/analytics?source=" + S.source)]);
    const k = ov.kpis || {}, total = k.flights || 0;
    app.innerHTML = `
      <div class="page-head fade-in"><div><h1>${esc(t("an.title"))}</h1><p>${esc(t("an.sub"))}</p></div>${sourceSwitch()}</div>
      <div class="grid g5">${kpi(t("an.total"), k.flights)}${kpi(t("an.ontime"), k.on_time, "green", pct(k.on_time, total))}
        ${kpi(t("an.delayed"), k.delayed, "amber", pct(k.delayed, total))}${kpi(t("an.cancelled"), k.cancelled, "red", pct(k.cancelled, total, 2))}
        ${kpi(t("an.avgdelay"), k.avg_delay, "violet", esc(t("an.min")), 1)}</div>
      <div class="grid mt" style="grid-template-columns:minmax(0,2fr) minmax(0,1fr)">
        <div class="card"><h3>${esc(t("an.trend"))}</h3><div class="chart-box"><canvas id="cTrend"></canvas></div>
          <div class="legend"><span><i style="background:${COLORS.green}"></i>${esc(t("an.ontime"))}</span><span><i style="background:${COLORS.amber}"></i>${esc(t("an.delayed"))}</span><span><i style="background:${COLORS.red}"></i>${esc(t("an.cancelled"))}</span></div></div>
        <div class="card"><h3>${esc(t("an.mix"))}</h3><div class="chart-box"><canvas id="cMix"></canvas></div></div>
      </div>
      <div class="grid g2 mt">
        <div class="card"><h3>${esc(t("an.causes"))}</h3><div class="chart-box"><canvas id="cCauses"></canvas></div></div>
        <div class="card"><h3>${esc(t("an.hours"))}</h3><div class="chart-box"><canvas id="cHours"></canvas></div></div>
      </div>
      <div class="card mt"><h3>${esc(t("an.airlines"))}</h3><div class="chart-box tall"><canvas id="cAirlines"></canvas></div></div>
      <div class="grid g2 mt">
        <div class="card"><h3>${esc(t("an.worst"))}</h3>${table(an.worst, [
          { key: "airport_iata", label: "IATA" }, { key: "airport_name", label: t("net.airport") },
          { key: "departures", label: t("net.dep"), num: true }, { key: "on_time_pct", label: t("net.ontime"), num: true, dec: 1 }])}</div>
        <div class="card"><h3>${esc(t("an.complaints"))}</h3>${table(an.complaints, [
          { key: "category_name", label: t("ops.complaints") }, { key: "complaints", label: "#", num: true },
          { key: "avg_sentiment", label: "Sentiment", num: true, dec: 3 }])}</div>
      </div>
      <div class="card mt"><h3>${esc(t("an.history"))} <small>${esc(t("an.historySub"))}</small></h3>${table(an.history, [
        { key: "flight_number", label: t("board.flight") }, { key: "versions", label: "Versions", num: true },
        { key: "status_changes", label: "Status Δ", num: true }, { key: "gate_changes", label: "Gate Δ", num: true },
        { key: "delay_changes", label: "Delay Δ", num: true }, { key: "current_status", label: t("board.status"), render: (v) => pill(v) },
        { key: "status_path", label: "Path", wrap: true }])}</div>`;
    bindSource(PAGES.analytics);
    countUp();
    if (!total) return;
    // daily trend (sum over sources when ALL)
    const byDay = {};
    ov.trend.forEach((r) => { const d = byDay[r.date_day] ||= { f: 0, dl: 0, c: 0 }; d.f += r.flights; d.dl += r.delayed_15; d.c += r.cancelled; });
    const days = Object.keys(byDay).sort();
    const line = (label, data, color) => ({ label, data, borderColor: color, backgroundColor: color + "22", tension: .3, pointRadius: 2, borderWidth: 2, fill: false });
    chart($("#cTrend"), { type: "line", data: { labels: days.map((d) => d.slice(5)), datasets: [
      line(t("an.ontime"), days.map((d) => byDay[d].f - byDay[d].dl - byDay[d].c), COLORS.green),
      line(t("an.delayed"), days.map((d) => byDay[d].dl), COLORS.amber),
      line(t("an.cancelled"), days.map((d) => byDay[d].c), COLORS.red)] },
      options: baseOpts({ interaction: { mode: "index", intersect: false }, scales: { x: { grid: { display: false } } } }) });
    const mixOrder = ["On time", "Delayed", "Cancelled"];
    const mixLabel = { "On time": t("an.ontime"), Delayed: t("an.delayed"), Cancelled: t("an.cancelled") };
    const mix = mixOrder.map((m) => (ov.mix.find((x) => x.status === m) || {}).flights || 0);
    chart($("#cMix"), { type: "doughnut", data: { labels: mixOrder.map((m) => mixLabel[m]),
      datasets: [{ data: mix, backgroundColor: [COLORS.green, COLORS.amber, COLORS.red], borderColor: "#0f1830", borderWidth: 3 }] },
      options: baseOpts({ cutout: "68%", plugins: { legend: { display: true, position: "bottom" },
        tooltip: { callbacks: { label: (c) => `${c.label}: ${fmt(c.raw)} (${pct(c.raw, total)})` } } } }) });
    const causes = {}; an.causes.forEach((c) => { causes[c.cause] = (causes[c.cause] || 0) + c.cancellations; });
    chart($("#cCauses"), { type: "bar", data: { labels: Object.keys(causes), datasets: [{ data: Object.values(causes),
      backgroundColor: COLORS.blue, borderRadius: 6, maxBarThickness: 36 }] },
      options: baseOpts({ indexAxis: "y", scales: { y: { grid: { display: false } } } }) });
    chart($("#cHours"), { type: "bar", data: { labels: an.hours.map((h) => String(h.hour_utc).padStart(2, "0")),
      datasets: [{ data: an.hours.map((h) => h.delayed_pct), backgroundColor: an.hours.map((h) => h.delayed_pct >= 25 ? COLORS.red : COLORS.amber), borderRadius: 4 }] },
      options: baseOpts({ scales: { y: { ticks: { callback: (v) => v + "%" } }, x: { grid: { display: false } } } }) });
    const al = [...an.airlines].sort((a, b) => b.on_time_pct - a.on_time_pct);
    chart($("#cAirlines"), { type: "bar", data: { labels: al.map((a) => a.airline_name), datasets: [{ data: al.map((a) => a.on_time_pct),
      backgroundColor: al.map((_, i) => i < 3 ? COLORS.green : "rgba(34,197,94,.45)"), borderRadius: 6, maxBarThickness: 22 }] },
      options: baseOpts({ indexAxis: "y", scales: { x: { min: Math.max(0, Math.floor(Math.min(...al.map((a) => a.on_time_pct)) / 10) * 10 - 10), max: 100,
        ticks: { callback: (v) => v + "%" } }, y: { grid: { display: false } } },
        plugins: { tooltip: { callbacks: { label: (c) => `${fmt(c.raw, 1)}% · ${fmt(al[c.dataIndex].flights)} ${t("an.flights")}` } } } }) });
  };

  PAGES.quality = async () => {
    app.innerHTML = loader();
    const q = await getJSON("/data/quality");
    const total = q.summary.reduce((s, r) => s + r.checks, 0), passed = q.summary.reduce((s, r) => s + r.passed, 0);
    const errors = q.summary.reduce((s, r) => s + r.errors, 0), warns = q.summary.reduce((s, r) => s + r.warnings, 0);
    const lagRows = q.lag.filter((r) => r.waiting_in_outbox > 0);
    app.innerHTML = `
      <div class="page-head fade-in"><div><h1>${esc(t("q.title"))}</h1><p>${esc(t("q.sub"))}</p></div></div>
      <div class="grid g4">${kpi(t("q.checks"), total)}${kpi(t("q.passed"), passed, "green", pct(passed, total))}
        ${kpi(t("q.errors"), errors, errors ? "red" : "")}${kpi(t("q.warnings"), warns, warns ? "amber" : "")}</div>
      <div class="card mt"><h3>${esc(t("q.pipelines"))}</h3>${table(q.pipelines, [
        { key: "pipeline_name", label: "Pipeline" }, { key: "task_name", label: "Task" }, { key: "status", label: t("board.status"), render: (v) => pill(v) },
        { key: "finished_at_utc", label: "Finished (UTC)", render: (v) => esc(time(v)) }, { key: "seconds", label: "Seconds", num: true, dec: 1 },
        { key: "rows_in", label: "Rows in", num: true }, { key: "rows_out", label: "Rows out", num: true }])}</div>
      <div class="grid g2 mt">
        <div class="card"><h3>${esc(t("q.perDataset"))}</h3>${table(q.summary, [
          { key: "dataset", label: "Dataset" }, { key: "checks", label: "Checks", num: true }, { key: "passed", label: t("q.passed"), num: true },
          { key: "errors", label: t("q.errors"), num: true }, { key: "warnings", label: t("q.warnings"), num: true }])}</div>
        <div class="card"><h3>${esc(t("q.failed"))}</h3>${q.failures.length ? table(q.failures, [
          { key: "dataset", label: "Dataset" }, { key: "severity", label: "Severity", render: (v) => pill(v) },
          { key: "check_name", label: "Check", wrap: true }, { key: "detail", label: "Detail", wrap: true }])
          : `<div class="notice good">✓ ${esc(t("q.allGood"))}</div>`}
          <h3 class="mt">${esc(t("q.lag"))}</h3>${lagRows.length ? table(lagRows, [
            { key: "topic", label: "Topic" }, { key: "waiting_in_outbox", label: "Waiting", num: true },
            { key: "oldest_age_seconds", label: "Oldest (s)", num: true }]) : `<div class="notice good">✓ ${esc(t("q.noLag"))}</div>`}</div>
      </div>
      <div class="grid g2 mt">
        <div class="card"><h3>${esc(t("q.layers"))}</h3><div class="chart-box"><canvas id="cRows"></canvas></div></div>
        <div class="card"><h3>${esc(t("q.alerts"))}</h3>${table(q.alerts.slice(0, 12), [
          { key: "created_at_utc", label: "UTC", render: (v) => esc(time(v)) }, { key: "severity", label: "Severity", render: (v) => pill(v) },
          { key: "alert_type", label: "Type" }, { key: "message", label: "Message", wrap: true }])}</div>
      </div>`;
    countUp();
    if (q.rows.length) chart($("#cRows"), { type: "bar", data: { labels: q.rows.map((r) => r.dataset),
      datasets: [{ data: q.rows.map((r) => r.rows), backgroundColor: COLORS.cyan, borderRadius: 6, maxBarThickness: 26 }] },
      options: baseOpts({ indexAxis: "y", scales: { x: { type: "logarithmic", ticks: { autoSkip: false, maxRotation: 0,
          callback: (v) => (Math.log10(v) % 1 === 0 ? fmt(v) : "") } }, y: { grid: { display: false } } },
        plugins: { tooltip: { callbacks: { label: (c) => fmt(c.raw) } } } }) });
  };

  PAGES.ops = async () => {
    if (!S.user) {
      app.innerHTML = `<div class="card lock fade-in"><svg viewBox="0 0 24 24"><rect x="4" y="10" width="16" height="11" rx="2"/><path d="M8 10V7a4 4 0 0 1 8 0v3"/></svg>
        <h2>${esc(t("ops.lockTitle"))}</h2><p class="muted">${esc(t("ops.lockText"))}</p>
        <button class="primary mt" type="button" id="opsLogin">${esc(t("auth.login"))}</button></div>`;
      $("#opsLogin").addEventListener("click", openLogin);
      return;
    }
    const perms = S.user.permissions || [];
    const can = (p) => perms.includes("*") || perms.includes(p);
    const tabs = [["alerts", t("ops.alerts"), "alerts:read"], ["pax", t("ops.pax"), "passengers:read"],
                  ["complaints", t("ops.complaints"), "complaints:read"], ["sim", t("ops.sim"), null]];
    let tab = store.get("opsTab", "alerts");
    app.innerHTML = `
      <div class="page-head fade-in"><div><h1>${esc(t("ops.title"))}</h1><p>${esc(t("ops.sub"))}</p></div>
        <div class="card" style="padding:12px 16px"><div class="small muted">${esc(t("ops.role"))}</div>
          <div><b>${esc(S.user.full_name)}</b> ${pill(S.user.role_name)}</div></div></div>
      <div class="tabs">${tabs.map(([k, l]) => `<button type="button" data-tab="${k}" class="${tab === k ? "on" : ""}">${esc(l)}</button>`).join("")}</div>
      <div id="opsBody"></div>`;
    const body = $("#opsBody");
    const render = async () => {
      app.querySelectorAll("[data-tab]").forEach((b) => b.classList.toggle("on", b.dataset.tab === tab));
      body.innerHTML = loader();
      try {
        if (tab === "alerts") {
          const rows = await getJSON("/api/alerts?open_only=false&limit=60");
          body.innerHTML = `<div class="card">${table(rows, [
            { key: "created_at_utc", label: "UTC", render: (v) => esc(time(v)) }, { key: "severity", label: "Severity", render: (v) => pill(v) },
            { key: "alert_type", label: "Type" }, { key: "message", label: "Message", wrap: true },
            { key: "alert_id", label: "", render: (v, r) => r.acknowledged_at_utc ? pill("ok") : (can("alerts:write")
              ? `<button class="small" data-ack="${esc(v)}">${esc(t("ops.ack"))}</button>` : "") }])}</div>`;
          body.querySelectorAll("[data-ack]").forEach((b) => b.addEventListener("click", async () => {
            b.disabled = true;
            try { await getJSON(`/api/alerts/${encodeURIComponent(b.dataset.ack)}/ack`, { method: "POST" }); toast(t("ops.acked")); render(); }
            catch (e) { toast(e.status === 403 ? t("ops.denied") : e.message, true); b.disabled = false; }
          }));
        } else if (tab === "pax") {
          const tier = store.get("opsTier", "");
          const rows = await getJSON("/api/passengers?limit=60" + (tier ? "&tier=" + encodeURIComponent(tier) : ""));
          const full = perms.includes("*");
          body.innerHTML = `<div class="notice ${full ? "warn" : "info"}">${esc(full ? t("ops.full") : t("ops.masked"))}</div>
            <div class="toolbar" style="margin-bottom:12px"><label class="muted">${esc(t("ops.tier"))}</label>
            <select id="tierSel"><option value="">${esc(t("ops.allTiers"))}</option>${["BASIC", "SILVER", "GOLD", "PLATINUM"].map((x) =>
              `<option ${x === tier ? "selected" : ""}>${x}</option>`).join("")}</select></div>
            <div class="card">${table(rows, [{ key: "first_name", label: "First" }, { key: "last_name", label: "Last" },
              { key: "gender", label: "G" }, { key: "nationality", label: "Nat." }, { key: "tier_name", label: t("ops.tier"), render: (v) => pill(v) },
              { key: "loyalty_points", label: "Points", num: true }, { key: "email", label: "Email" }])}</div>`;
          $("#tierSel").addEventListener("change", (e) => { store.set("opsTier", e.target.value); render(); });
        } else if (tab === "complaints") {
          const rows = await getJSON("/api/complaints?limit=60");
          body.innerHTML = `<div class="card">${table(rows, [
            { key: "created_at_utc", label: "UTC", render: (v) => esc(time(v)) }, { key: "flight", label: t("board.flight") },
            { key: "category", label: "Category" }, { key: "priority", label: "Priority" }, { key: "status", label: t("board.status"), render: (v) => pill(v) },
            { key: "sentiment_score", label: "Sentiment", num: true, dec: 2 }, { key: "complaint_text", label: "Text", wrap: true }])}</div>`;
        } else {
          const hubs = await getJSON("/data/hubs");
          const allowed = can("simulation:run");
          body.innerHTML = `<div class="grid g2"><div class="card"><h3>${esc(t("ops.stormTitle"))}</h3><p class="muted">${esc(t("ops.stormText"))}</p>
              ${allowed ? "" : `<div class="notice bad">403 · ${esc(t("ops.denied"))}</div>`}
              <div class="toolbar"><select id="stormAp">${hubs.map((h) => `<option value="${esc(h.iata_code)}" ${h.iata_code === "CAI" ? "selected" : ""}>${esc(h.iata_code)} · ${esc(h.city)}</option>`).join("")}</select>
              <button class="danger" type="button" id="stormBtn">${esc(t("ops.stormBtn"))}</button></div><div id="stormOut" class="mt"></div></div>
            <div class="card"><h3>${esc(t("ops.perms"))}</h3><div class="tags">${perms.map((p) => `<span class="tag">${esc(p === "*" ? "* (all)" : p)}</span>`).join("")}</div>
              <button class="mt" type="button" id="tickBtn">${esc(t("ops.tickBtn"))}</button></div></div>`;
          $("#stormBtn").addEventListener("click", async (ev) => {
            ev.target.disabled = true;
            try {
              const r = await getJSON("/api/simulation/storm/" + encodeURIComponent($("#stormAp").value), { method: "POST" });
              $("#stormOut").innerHTML = `<div class="notice good">${esc(t("ops.stormDone"))} <b>${fmt(r.flights_delayed)}</b></div>`;
            } catch (e) {
              $("#stormOut").innerHTML = `<div class="notice bad">${esc(e.status || "")} · ${esc(e.status === 403 ? t("ops.denied") : e.message)}</div>`;
            } finally { ev.target.disabled = false; }
          });
          $("#tickBtn").addEventListener("click", async (ev) => {
            ev.target.disabled = true;
            try { await getJSON("/api/simulation/tick", { method: "POST" }); toast(t("ops.tickDone")); }
            catch (e) { toast(e.status === 403 ? t("ops.denied") : e.message, true); }
            finally { ev.target.disabled = false; }
          });
        }
      } catch (e) {
        body.innerHTML = `<div class="notice bad">${esc(e.status || "")} · ${esc(e.status === 403 ? t("ops.denied") : e.message)}</div>`;
      }
    };
    app.querySelectorAll("[data-tab]").forEach((b) => b.addEventListener("click", () => { tab = b.dataset.tab; store.set("opsTab", tab); render(); }));
    await render();
  };

  // ------------------------------------------------------------------ auth
  function openLogin() {
    $("#loginError").textContent = ""; $("#loginModal").classList.remove("hidden"); setTimeout(() => $("#email").focus(), 30);
  }
  function closeLogin() { $("#loginModal").classList.add("hidden"); }
  async function loadUser() {
    if (!S.token) { S.user = null; return; }
    try { S.user = await getJSON("/api/auth/me"); } catch (e) { S.user = null; S.token = null; store.set("token", null); }
  }
  function paintAuth() {
    $("#loginBtn").classList.toggle("hidden", !!S.user);
    $("#userChip").classList.toggle("hidden", !S.user);
    if (S.user) { $("#userName").textContent = S.user.full_name; $("#userRole").textContent = S.user.role_name; }
  }
  $("#loginBtn").addEventListener("click", openLogin);
  $("#loginCancel").addEventListener("click", closeLogin);
  $("#loginModal").addEventListener("click", (e) => { if (e.target.id === "loginModal") closeLogin(); });
  document.addEventListener("keydown", (e) => { if (e.key === "Escape") closeLogin(); });
  document.querySelectorAll("[data-user]").forEach((b) => b.addEventListener("click", () => {
    $("#email").value = { owner: "owner@aeroflow.local", operator: "ops1@aeroflow.local", analyst: "analyst@aeroflow.local" }[b.dataset.user];
    $("#password").focus();
  }));
  $("#loginForm").addEventListener("submit", async (e) => {
    e.preventDefault();
    const email = $("#email").value.trim(), password = $("#password").value;
    if (!email || !password) { $("#loginError").textContent = t("auth.need"); return; }
    $("#loginSubmit").disabled = true; $("#loginError").textContent = "";
    try {
      const r = await getJSON("/api/auth/login", { method: "POST", body: JSON.stringify({ email, password }) });
      S.token = r.token; store.set("token", r.token);
      await loadUser(); paintAuth(); closeLogin(); $("#password").value = "";
      toast(`${t("auth.welcome")}, ${S.user.full_name}`);
      if (S.route === "ops") route(); else location.hash = "#ops";
    } catch (err) {
      $("#loginError").textContent = err.status === 401 || err.status === 404 ? t("auth.bad") : err.message;
    } finally { $("#loginSubmit").disabled = false; }
  });
  $("#logoutBtn").addEventListener("click", () => {
    S.token = null; S.user = null; store.set("token", null); paintAuth();
    if (S.route === "ops") route();
  });

  // ------------------------------------------------------------------ language & router
  function applyLang() {
    document.documentElement.lang = S.lang;
    document.documentElement.dir = S.lang === "ar" ? "rtl" : "ltr";
    document.querySelectorAll("[data-i18n]").forEach((el) => { el.textContent = t(el.dataset.i18n); });
    $("#langBtn").textContent = S.lang === "ar" ? "English" : "عربي";
  }
  $("#langBtn").addEventListener("click", () => { S.lang = S.lang === "ar" ? "en" : "ar"; store.set("lang", S.lang); applyLang(); route(); });

  async function route() {
    const name = (location.hash || "#home").slice(1);
    const page = PAGES[name] ? name : "home";
    S.route = page;
    cleanup();
    document.querySelectorAll("#nav a").forEach((a) => a.classList.toggle("active", a.getAttribute("href") === "#" + page));
    try { await PAGES[page](); }
    catch (e) { console.error(e); app.innerHTML = `<div class="notice bad">${esc(t("common.error"))} (${esc(e.message)})</div>`; }
    app.focus({ preventScroll: true });
  }
  window.addEventListener("hashchange", () => { window.scrollTo(0, 0); route(); });

  setInterval(() => { $("#clock").textContent = new Date().toISOString().slice(11, 16); }, 1000);
  $("#clock").textContent = new Date().toISOString().slice(11, 16);

  applyLang();
  loadUser().then(() => { paintAuth(); route(); });
})();
