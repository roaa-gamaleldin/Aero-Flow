"""
AeroFlow - Part 6: Monitoring dashboard (Streamlit).

    streamlit run app.py        -> opens http://localhost:8501

Six screens, as in the project's UI/UX design:
  1 Overview  2 Airport Network  3 Flight Board  4 Aviation Weather
  5 Flight Analytics  6 Pipeline & Data Quality
All SQL lives in sql/dashboard_queries.sql; this file only runs it and draws it.
"""
import re
import sys
from decimal import Decimal
from pathlib import Path

import pandas as pd
import plotly.express as px
import streamlit as st

sys.path.insert(0, str(Path(__file__).resolve().parent))
import config  # noqa: E402
from db import connect  # noqa: E402

st.set_page_config(page_title="AeroFlow", page_icon="✈️", layout="wide")

BLUE, GREEN, AMBER, RED, GRAY = "#1f6feb", "#2da44e", "#d4a72c", "#cf222e", "#8c959f"
STATUS_COLORS = {"On time": GREEN, "Delayed": AMBER, "Cancelled": RED}
CATEGORY_COLORS = {"VFR": GREEN, "MVFR": BLUE, "IFR": RED, "LIFR": "#8250df"}


# ------------------------------------------------------------------ data access
@st.cache_resource
def load_queries():
    """Split dashboard_queries.sql into {name: sql}."""
    text = (config.SQL_DIR / "dashboard_queries.sql").read_text(encoding="utf-8")
    parts = re.split(r"^-- name:\s*(\w+)\s*$", text, flags=re.M)
    return {parts[i]: parts[i + 1].strip().rstrip(";") for i in range(1, len(parts), 2)}


@st.cache_data(ttl=config.REFRESH_SECONDS, show_spinner=False)
def q(name, **params):
    """Run one named query and return a DataFrame (empty if the table is missing)."""
    try:
        with connect() as conn:
            cur = conn.execute(load_queries()[name], params or None)
            cols = [c.name for c in cur.description]
            df = pd.DataFrame(cur.fetchall(), columns=cols)
        for col in df.columns:   # PostgreSQL numeric -> float, so charts can use it
            if df[col].map(lambda v: isinstance(v, Decimal)).any():
                df[col] = pd.to_numeric(df[col], errors="coerce")
                if (df[col].dropna() % 1 == 0).all():
                    df[col] = df[col].astype("Int64")
        return df
    except Exception as err:   # e.g. a part that was not run on this computer yet
        st.session_state.setdefault("query_errors", {})[name] = str(err).splitlines()[0]
        return pd.DataFrame()


def num(v, digits=0):
    if v is None or (isinstance(v, float) and pd.isna(v)):
        return "-"
    return f"{float(v):,.{digits}f}"


def empty_note(df, what):
    if df.empty:
        st.info(f"No data yet for {what}. Run the earlier parts first (see README).")
        return True
    return False


# ------------------------------------------------------------------ sidebar
st.sidebar.markdown("## ✈️ AeroFlow")
st.sidebar.caption("Data Engineering Platform for Aviation Operations")
page = st.sidebar.radio("Navigation", ["Overview", "Airport Network", "Flight Board",
                                       "Aviation Weather", "Flight Analytics",
                                       "Pipeline & Data Quality"])
source_label = st.sidebar.radio("Data", ["Real (BTS)", "Simulated", "All"],
                                help="Real historical flights and simulated operations are kept apart.")
SOURCE = {"Real (BTS)": "BTS", "Simulated": "SIMULATOR", "All": "ALL"}[source_label]
if st.sidebar.button("Refresh data"):
    st.cache_data.clear()
st.sidebar.caption(f"Data is cached for {config.REFRESH_SECONDS} s.")


# ------------------------------------------------------------------ 1 overview
def overview():
    st.title("Overview Dashboard")
    st.caption(f"Source: {source_label} · from Part 5 marts (analytics_marts)")
    k = q("kpis", source=SOURCE)
    if empty_note(k, "flights"):
        return
    k = k.iloc[0]
    total = int(k.flights) or 1
    c = st.columns(5)
    c[0].metric("Total flights", num(k.flights))
    c[1].metric(f"On time · {100 * k.on_time / total:.1f}%", num(k.on_time))
    c[2].metric(f"Delayed ≥15 min · {100 * k.delayed / total:.1f}%", num(k.delayed))
    c[3].metric(f"Cancelled · {100 * k.cancelled / total:.2f}%", num(k.cancelled))
    c[4].metric("Airports", num(k.airports))

    left, right = st.columns([2, 1])
    trend = q("daily_trend", source=SOURCE)
    with left:
        st.subheader("Flight status trend")
        if not trend.empty:
            t = trend.groupby("date_day", as_index=False)[["flights", "delayed_15", "cancelled"]].sum()
            t["on_time"] = t.flights - t.delayed_15 - t.cancelled
            long = t.melt("date_day", ["on_time", "delayed_15", "cancelled"], "status", "count")
            long["status"] = long.status.map({"on_time": "On time", "delayed_15": "Delayed",
                                              "cancelled": "Cancelled"})
            fig = px.line(long, x="date_day", y="count", color="status", markers=True,
                          color_discrete_map=STATUS_COLORS)
            fig.update_layout(height=340, margin=dict(l=0, r=0, t=10, b=0), legend_title=None,
                              xaxis_title=None, yaxis_title="flights")
            st.plotly_chart(fig, width="stretch")
    with right:
        st.subheader("Status mix")
        mix = q("status_mix", source=SOURCE)
        if not mix.empty:
            fig = px.pie(mix, names="status", values="flights", hole=0.6, color="status",
                         color_discrete_map=STATUS_COLORS)
            fig.update_layout(height=340, margin=dict(l=0, r=0, t=10, b=0))
            st.plotly_chart(fig, width="stretch")
    st.caption(f"Average departure delay: {num(k.avg_delay, 1)} min")


# ------------------------------------------------------------------ 2 network
def network():
    st.title("Airport Network")
    s = q("network_summary")
    if empty_note(s, "airports"):
        return
    s = s.iloc[0]
    c = st.columns(4)
    c[0].metric("Network airports", num(s.airports))
    c[1].metric("Countries", num(s.countries))
    c[2].metric("Hubs", num(s.hubs))
    c[3].metric("Routes", num(s.routes))

    a = q("airports_map", source=SOURCE)
    a["type"] = a.is_hub.map({True: "Hub", False: "Airport"})
    a["size"] = a.departures.clip(lower=1) ** 0.5 + a.is_hub * 6 + 2
    left, right = st.columns([3, 1])
    with left:
        fig = px.scatter_geo(a, lat="latitude", lon="longitude", color="type", size="size",
                             hover_name="iata_code",
                             hover_data={"airport_name": True, "country_name": True, "departures": True,
                                         "latitude": False, "longitude": False, "size": False, "type": False},
                             color_discrete_map={"Hub": RED, "Airport": BLUE},
                             projection="natural earth")
        fig.update_layout(height=480, margin=dict(l=0, r=0, t=0, b=0), legend_title=None)
        fig.update_geos(showcountries=True, countrycolor="#d0d7de", showland=True, landcolor="#f6f8fa")
        st.plotly_chart(fig, width="stretch")
    with right:
        st.subheader("Airport information")
        options = a.sort_values(["is_hub", "departures"], ascending=False).iata_code.tolist()
        default = options.index("CAI") if "CAI" in options else 0
        pick = st.selectbox("Airport", options, index=default)
        r = a[a.iata_code == pick].iloc[0]
        st.markdown(f"**{r.airport_name}**  \n{r.city}, {r.country_name}")
        st.markdown(f"IATA **{r.iata_code}** · {'Hub' if r.is_hub else 'Airport'}  \n"
                    f"Time zone: {r.timezone}  \nLat {r.latitude:.4f} · Lon {r.longitude:.4f}")
        st.metric("Departures", num(r.departures))
        st.metric("On-time %", num(r.on_time_pct, 1))
    st.subheader("Busiest routes")
    st.dataframe(q("top_routes", source=SOURCE), width="stretch", hide_index=True)


# ------------------------------------------------------------------ 3 flight board
def board():
    st.title("Flight Information Board")
    st.caption("Live simulated flights from 3 h before to 6 h after the simulation clock (Part 2).")
    airports = ["ALL"] + q("board_airports").get("iata_code", pd.Series(dtype=str)).tolist()
    c = st.columns(2)
    ap = c[0].selectbox("Airport", airports, index=airports.index("CAI") if "CAI" in airports else 0)
    stt = c[1].selectbox("Status", ["ALL", "SCHEDULED", "BOARDING", "DEPARTED", "ARRIVED",
                                    "DELAYED", "CANCELLED", "DIVERTED"])
    b = q("flight_board", airport=ap, status=stt)
    if empty_note(b, "the flight board (is the simulation running?)"):
        return

    def colour(v):
        return {"CANCELLED": f"color:{RED};font-weight:600", "DELAYED": f"color:{AMBER};font-weight:600",
                "DEPARTED": f"color:{BLUE}", "ARRIVED": f"color:{GREEN}"}.get(v, "")
    show = b.drop(columns=["sched_dep_utc"])
    st.dataframe(show.style.map(colour, subset=["status"]), width="stretch",
                 hide_index=True, height=560)
    st.caption(f"{len(b)} flights")


# ------------------------------------------------------------------ 4 weather
def weather():
    st.title("Aviation Weather")
    w = q("weather_latest")
    if empty_note(w, "weather"):
        return
    options = w.sort_values("iata_code").iata_code.tolist()
    pick = st.selectbox("Airport", options, index=options.index("CAI") if "CAI" in options else 0)
    r = w[w.iata_code == pick].iloc[0]
    left, right = st.columns([1, 2])
    with left:
        st.metric(f"{r.iata_code} · {r.city}", f"{num(r.temp_c, 0)} °C")
        st.markdown(f"Wind: **{num(r.wind_speed_kt)} kt** from {num(r.wind_dir_deg)}°  \n"
                    f"Visibility: **{num(r.visibility_sm, 1)} sm**  \n"
                    f"Pressure: **{num(r.pressure_hpa, 0)} hPa**  \n"
                    f"Clouds: {r.cloud_cover or '-'}  \n"
                    f"Flight category: **{r.flight_category or '-'}**  \n"
                    f"Observed: {pd.to_datetime(r.obs_time_utc):%Y-%m-%d %H:%M} UTC")
        st.code(r.raw_metar or "", language=None)
    with right:
        h = q("weather_history", airport=pick)
        if not h.empty:
            fig = px.line(h, x="obs_time_utc", y="temp_c", markers=True)
            fig.update_traces(line_color=BLUE)
            fig.update_layout(height=320, margin=dict(l=0, r=0, t=30, b=0), title="Temperature (°C)",
                              xaxis_title=None, yaxis_title=None)
            st.plotly_chart(fig, width="stretch")
    st.subheader("Flight conditions across the network")
    fig = px.scatter_geo(w, lat="latitude", lon="longitude", color="flight_category", hover_name="iata_code",
                         hover_data={"temp_c": True, "wind_speed_kt": True, "latitude": False, "longitude": False},
                         color_discrete_map=CATEGORY_COLORS, projection="natural earth")
    fig.update_layout(height=420, margin=dict(l=0, r=0, t=0, b=0), legend_title="Category")
    st.plotly_chart(fig, width="stretch")
    st.caption("VFR = good · MVFR = marginal · IFR / LIFR = poor visibility or low clouds")


# ------------------------------------------------------------------ 5 analytics
def analytics():
    st.title("Flight History & Analytics")
    st.caption(f"Source: {source_label} · Part 5 marts")
    c1, c2 = st.columns(2)
    with c1:
        st.subheader("Cancellations by cause")
        cc = q("cancellation_causes", source=SOURCE)
        if not cc.empty:
            cc = cc.groupby("cause", as_index=False).cancellations.sum().sort_values("cancellations")
            fig = px.bar(cc, x="cancellations", y="cause", orientation="h")
            fig.update_traces(marker_color=BLUE)
            fig.update_layout(height=300, margin=dict(l=0, r=0, t=10, b=0), xaxis_title=None, yaxis_title=None)
            st.plotly_chart(fig, width="stretch")
    with c2:
        st.subheader("Delayed % by departure hour (UTC)")
        dh = q("delay_by_hour", source=SOURCE)
        if not dh.empty:
            fig = px.bar(dh, x="hour_utc", y="delayed_pct")
            fig.update_traces(marker_color=AMBER)
            fig.update_layout(height=300, margin=dict(l=0, r=0, t=10, b=0), xaxis_title=None, yaxis_title="%")
            st.plotly_chart(fig, width="stretch")
    st.subheader("Airlines")
    al = q("airline_ranking", source=SOURCE)
    if not al.empty:
        fig = px.bar(al.sort_values("on_time_pct"), x="on_time_pct", y="airline_name", orientation="h",
                     hover_data=["flights", "cancel_pct"])
        fig.update_traces(marker_color=GREEN)
        fig.update_layout(height=420, margin=dict(l=0, r=0, t=10, b=0), xaxis_title="on-time %", yaxis_title=None)
        st.plotly_chart(fig, width="stretch")
    c3, c4 = st.columns(2)
    with c3:
        st.subheader("Lowest on-time airports")
        st.dataframe(q("worst_airports", source=SOURCE), width="stretch", hide_index=True)
    with c4:
        st.subheader("Complaints by category")
        st.dataframe(q("complaints"), width="stretch", hide_index=True)
    st.subheader("Historical changes (SCD Type 2)")
    st.caption("Every version of a simulated flight is kept: status, delay and gate changes.")
    st.dataframe(q("flight_history"), width="stretch", hide_index=True)


# ------------------------------------------------------------------ 6 pipeline & quality
def pipeline():
    st.title("Pipeline Monitoring & Data Quality")
    qs = q("quality_summary")
    if not qs.empty:
        c = st.columns(4)
        total, passed = int(qs.checks.sum()), int(qs.passed.sum())
        c[0].metric("Quality checks", num(total))
        c[1].metric(f"Passed · {100 * passed / max(total, 1):.1f}%", num(passed))
        c[2].metric("Errors", num(qs.errors.sum()))
        c[3].metric("Warnings", num(qs.warnings.sum()))
    st.subheader("Pipeline status (last run of each part)")
    ps = q("pipeline_status")
    if not ps.empty:
        st.dataframe(ps.style.map(lambda v: f"color:{GREEN}" if v == "SUCCESS" else f"color:{RED}",
                                  subset=["status"]), width="stretch", hide_index=True)
    left, right = st.columns(2)
    with left:
        st.subheader("Checks per dataset")
        st.dataframe(qs, width="stretch", hide_index=True)
        st.subheader("Rows in each layer")
        st.dataframe(q("row_counts"), width="stretch", hide_index=True)
    with right:
        st.subheader("Failed or warning checks")
        f = q("quality_failures")
        if f.empty:
            st.success("All quality checks passed.")
        else:
            st.dataframe(f, width="stretch", hide_index=True)
        st.subheader("Streaming backlog (Part 3)")
        lag = q("stream_lag")
        if lag.empty:
            st.success("Nothing waiting in the outbox.")
        else:
            st.dataframe(lag, width="stretch", hide_index=True)
    st.subheader("Recent alerts")
    st.dataframe(q("recent_alerts"), width="stretch", hide_index=True)
    errs = st.session_state.get("query_errors")
    if errs:
        with st.expander("Queries that could not run"):
            st.json(errs)


{"Overview": overview, "Airport Network": network, "Flight Board": board,
 "Aviation Weather": weather, "Flight Analytics": analytics,
 "Pipeline & Data Quality": pipeline}[page]()
