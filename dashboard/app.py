"""AeroFlow dashboard: reads the analytics marts from Hive."""
import pandas as pd
import streamlit as st
from pyhive import hive

st.set_page_config(page_title="AeroFlow", layout="wide")


@st.cache_data(ttl=300)
def query(sql):
    conn = hive.connect(host="hive", port=10000, username="hive")
    try:
        df = pd.read_sql(sql, conn)
        df.columns = [c.split(".")[-1] for c in df.columns]
        return df
    finally:
        conn.close()


st.title("AeroFlow – Flight Operations")
st.caption("Batch + streaming data from the Data Lake, served by Hive")

airlines = query("select * from analytics.mart_airline_performance order by flights desc")
airports = query("select * from analytics.mart_airport_performance where flights > 1000 "
                 "order by delayed_pct desc limit 15")
live = query("select * from analytics.mart_live_airport_status order by departures desc")
revenue = query("select * from analytics.mart_revenue_by_route order by revenue_usd desc")
complaints = query("select * from analytics.mart_complaints_summary")
trend = query("select * from analytics.mart_daily_trend order by date_day")
checks = query("select pipeline, check_name, passed, run_at from aeroflow.quality_checks "
               "where run_at = (select max(run_at) from aeroflow.quality_checks)")

c1, c2, c3, c4, c5, c6 = st.columns(6)
c1.metric("Flights (batch)", f"{int(airlines['flights'].sum()):,}")
c2.metric("On-time %", f"{100 * (1 - airlines['delayed'].sum() / airlines['flights'].sum()):.1f}%")
c3.metric("Live departures (last hour)", f"{int(live['departures'].sum()):,}")
c4.metric("Bookings (live)", f"{int(revenue['bookings'].sum()):,}")
c5.metric("Complaints (live)", f"{int(complaints['complaints'].sum()):,}")
c6.metric("Quality checks passed", f"{int(checks['passed'].sum())}/{len(checks)}")

st.subheader("Live airport status (streaming)")
st.bar_chart(live.set_index("airport_name")[["departures", "delayed"]])

left, right = st.columns(2)
with left:
    st.subheader("Most delayed airports (batch)")
    st.dataframe(airports[["airport_iata", "airport_name", "flights", "delayed_pct"]], hide_index=True)
with right:
    st.subheader("Airline performance (batch)")
    st.dataframe(airlines, hide_index=True)

st.subheader("Daily flights and delays (batch)")
st.line_chart(trend.set_index("date_day")[["flights", "delayed", "cancelled"]])

left, right = st.columns(2)
with left:
    st.subheader("Top routes by revenue (streaming)")
    st.dataframe(revenue.head(15), hide_index=True)
with right:
    st.subheader("Complaints by airline and category (streaming)")
    st.bar_chart(complaints.pivot_table(index="airline", columns="category", values="complaints", fill_value=0))

st.subheader("Data quality checks")
st.dataframe(checks, hide_index=True)
