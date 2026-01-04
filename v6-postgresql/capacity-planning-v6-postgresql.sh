#!/usr/bin/env bash
# capacity-planning-v6-postgresql.sh
# PostgreSQL Theme with Light/Dark Toggle
set -euo pipefail

#############################################
# CONFIG
#############################################
PEM_PGHOST="${PEM_PGHOST:-127.0.0.1}"
PEM_PGPORT="${PEM_PGPORT:-5433}"
PEM_PGDATABASE="${PEM_PGDATABASE:-pem}"
PEM_PGUSER="${PEM_PGUSER:-pemuser}"
PEM_PGPASSWORD="${PEM_PGPASSWORD:-pemuser}"

DATE=$(date +%Y%m%d)
REPORT_DIR="${REPORT_DIR:-/home/postgres/script/test_email/capacity_planning_mail/report}"
OUTFILE="${REPORT_DIR}/capacity_report_${DATE}.html"
DATA_DIR="${DATA_DIR:-/home/postgres/script/test_email/capacity_planning_mail/data}"

DAYS=7
MAX_SERVERS=10

CPU_WARN_THRESHOLD=70
CPU_CRIT_THRESHOLD=85
MEM_WARN_THRESHOLD=75
MEM_CRIT_THRESHOLD=90
DISK_WARN_THRESHOLD=75
DISK_CRIT_THRESHOLD=90

declare -a AGENT_FILTERS=(
  "%jabotabekjbrpdb1%"
  "%itjaboslspdb1%"
)

CPU_TABLE="pemhistory.cpu_usage"
MEM_TABLE="pemhistory.memory_usage"
FS_TABLE="pemdata.disk_space"
MOUNT_LIKE="${MOUNT_LIKE:-%/data/%}"

#############################################
# Args
#############################################
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out)        OUTFILE="$2"; shift 2;;
    --mount-like) MOUNT_LIKE="$2"; shift 2;;
    --pg-host)    PEM_PGHOST="$2"; shift 2;;
    --pg-port)    PEM_PGPORT="$2"; shift 2;;
    --pg-user)    PEM_PGUSER="$2"; shift 2;;
    --days)       DAYS="$2"; shift 2;;
    --help|-h)    
      echo "Usage: $0 [options]"
      echo "  --out <path>        Output HTML file"
      echo "  --mount-like <pat>  Mountpoint pattern"
      echo "  --pg-host <host>    PostgreSQL host"
      echo "  --days <n>          Number of days"
      exit 0;;
    *) echo "Unknown: $1"; exit 1;;
  esac
done

#############################################
# Setup
#############################################
export PGPASSWORD="${PEM_PGPASSWORD}"
PSQL="psql -h ${PEM_PGHOST} -p ${PEM_PGPORT} -U ${PEM_PGUSER} -d ${PEM_PGDATABASE} -v ON_ERROR_STOP=1 -w -q -t -A -F,"
command -v psql >/dev/null || { echo "psql missing"; exit 1; }

#############################################
# SQL Helpers
#############################################
sql_date_series() {
  cat <<SQL
  SELECT gs::date AS day FROM generate_series(current_date - INTERVAL '${DAYS-1} days', current_date, INTERVAL '1 day') AS gs
SQL
}

sql_resolve_agents() {
  local sql_arr=""
  for f in "${AGENT_FILTERS[@]}"; do sql_arr+="'$f',"; done
  sql_arr="${sql_arr%,}"
  cat <<SQL
  SELECT DISTINCT id, description FROM pem.agent WHERE description LIKE ANY (ARRAY[${sql_arr}]) ORDER BY id LIMIT ${MAX_SERVERS};
SQL
}

sql_daily_cpu_for_agent() {
  local agent_id="$1"
  cat <<SQL
  WITH d AS ( $(sql_date_series) ),
  a AS (
    SELECT date_trunc('day', recorded_time)::date AS day,
           AVG(load_percentage)::numeric(10,2) AS avg_pct,
           MAX(load_percentage)::numeric(10,2) AS max_pct
    FROM ${CPU_TABLE} WHERE agent_id = ${agent_id} AND recorded_time >= current_date - interval '${DAYS} days' GROUP BY 1
  )
  SELECT d.day, COALESCE(a.avg_pct, NULL), COALESCE(a.max_pct, NULL) FROM d LEFT JOIN a USING (day) ORDER BY d.day;
SQL
}

sql_daily_mem_for_agent() {
  local agent_id="$1"
  cat <<SQL
  WITH d AS ( $(sql_date_series) ),
  a AS (
    SELECT date_trunc('day', recorded_time)::date AS day,
           ROUND(AVG(100.0 * (COALESCE(total_ram_memory_mb, 0) - COALESCE(free_ram_memory_mb, 0)) / NULLIF(COALESCE(total_ram_memory_mb, 0), 0))::numeric, 2) AS avg_pct,
           ROUND(MAX(100.0 * (COALESCE(total_ram_memory_mb, 0) - COALESCE(free_ram_memory_mb, 0)) / NULLIF(COALESCE(total_ram_memory_mb, 0), 0))::numeric, 2) AS max_pct
    FROM ${MEM_TABLE} WHERE agent_id = ${agent_id} AND recorded_time >= current_date - interval '${DAYS} days' GROUP BY 1
  )
  SELECT d.day, COALESCE(a.avg_pct, NULL), COALESCE(a.max_pct, NULL) FROM d LEFT JOIN a USING (day) ORDER BY d.day;
SQL
}

sql_mountpoints_latest_for_agent() {
  local agent_id="$1" mlike="$2"
  cat <<SQL
  SELECT mount_point, ROUND(size_mb/1024.0, 2), ROUND(space_used_mb/1024.0, 2),
         CASE WHEN size_mb > 0 THEN ROUND((space_used_mb::numeric/size_mb)*100, 2) ELSE NULL END
  FROM (SELECT DISTINCT ON (mount_point) mount_point, size_mb, space_used_mb FROM ${FS_TABLE}
        WHERE agent_id = ${agent_id} AND mount_point LIKE '${mlike}' ORDER BY mount_point, recorded_time DESC) s ORDER BY mount_point;
SQL
}

#############################################
# Helpers
#############################################
calc_trend() {
  local csv="$1"
  awk -F, 'NF>=2 && $2!="NULL" && $2!="" { vals[++n]=$2 } END {
    if(n<2) { print "stable"; exit }
    sum_x=0; sum_y=0; sum_xy=0; sum_x2=0
    for(i=1; i<=n; i++) { sum_x += i; sum_y += vals[i]; sum_xy += i * vals[i]; sum_x2 += i * i }
    slope = (n*sum_xy - sum_x*sum_y) / (n*sum_x2 - sum_x*sum_x)
    if(slope > 2) print "up"; else if(slope < -2) print "down"; else print "stable"
  }' "$csv"
}

get_status_class() {
  local val="$1" warn="$2" crit="$3"
  if [[ -z "$val" || "$val" == "NULL" ]]; then echo "unknown"
  elif awk -v v="$val" -v c="$crit" 'BEGIN{exit !(v >= c)}'; then echo "critical"
  elif awk -v v="$val" -v w="$warn" 'BEGIN{exit !(v >= w)}'; then echo "warning"
  else echo "ok"; fi
}

build_points_from_csv() {
  local csv="$1" pts="" i=0
  mapfile -t lines < "$csv"
  local total=${#lines[@]}
  [[ $total -eq 0 ]] && total=1
  local x_step=$((370 / (total > 1 ? total - 1 : 1)))
  for line in "${lines[@]}"; do
    IFS=, read -r day val rest <<< "$line"
    if [[ -z "$val" || "$val" == "NULL" ]]; then val="0"; fi
    local x=$((80 + i * x_step))
    local y; y=$(awk -v val="$val" 'BEGIN{ printf "%.0f", 140 - (val/100.0)*120 }')
    pts+="${x},${y} "
    ((i++)) || true
  done
  echo "${pts% }"
}

build_area_from_csv() {
  local csv="$1"
  local pts="80,140 $(build_points_from_csv "$csv") "
  mapfile -t lines < "$csv"
  local total=${#lines[@]}
  local last_x=$((80 + (total > 0 ? total - 1 : 0) * (370 / (total > 1 ? total - 1 : 1))))
  echo "${pts}${last_x},140"
}

generate_chart_svg() {
  local csv="$1" chart_id="$2"
  local points; points="$(build_points_from_csv "$csv")"
  local area_points; area_points="$(build_area_from_csv "$csv")"
  
  local date_labels="" circles="" i=0
  mapfile -t lines < "$csv"
  local total=${#lines[@]}
  [[ $total -eq 0 ]] && total=1
  local x_step=$((370 / (total > 1 ? total - 1 : 1)))
  
  for line in "${lines[@]}"; do
    IFS=, read -r day val rest <<< "$line"
    local x=$((80 + i * x_step))
    local short_date; short_date=$(echo "$day" | sed 's/^[0-9]*-//' | sed 's/-/\//')
    date_labels+="<text class=\"chart-label\" x=\"${x}\" y=\"160\" text-anchor=\"middle\">${short_date}</text>"
    if [[ -z "$val" || "$val" == "NULL" ]]; then val="0"; fi
    local y; y=$(awk -v val="$val" 'BEGIN{ printf "%.0f", 140 - (val/100.0)*120 }')
    circles+="<circle cx=\"${x}\" cy=\"${y}\" r=\"3\" fill=\"var(--bg)\" stroke=\"#336791\" stroke-width=\"2\"/>"
    ((i++)) || true
  done

  cat <<SVG
<svg viewBox="0 0 500 180" class="chart">
  <defs>
    <linearGradient id="grad-${chart_id}" x1="0%" y1="0%" x2="0%" y2="100%">
      <stop offset="0%" style="stop-color:#336791;stop-opacity:0.3"/>
      <stop offset="100%" style="stop-color:#336791;stop-opacity:0"/>
    </linearGradient>
  </defs>
  <line class="chart-grid" x1="50" y1="20" x2="460" y2="20"/>
  <line class="chart-grid" x1="50" y1="50" x2="460" y2="50"/>
  <line class="chart-grid" x1="50" y1="80" x2="460" y2="80"/>
  <line class="chart-grid" x1="50" y1="110" x2="460" y2="110"/>
  <line class="chart-grid" x1="50" y1="140" x2="460" y2="140"/>
  <text class="chart-label" x="45" y="24" text-anchor="end">100%</text>
  <text class="chart-label" x="45" y="54" text-anchor="end">75%</text>
  <text class="chart-label" x="45" y="84" text-anchor="end">50%</text>
  <text class="chart-label" x="45" y="114" text-anchor="end">25%</text>
  <text class="chart-label" x="45" y="144" text-anchor="end">0%</text>
  ${date_labels}
  <polygon fill="url(#grad-${chart_id})" points="${area_points}"/>
  <polyline class="chart-line" stroke="#336791" points="${points}"/>
  ${circles}
</svg>
SVG
}

weekly_avg_from_csv() { awk -F, 'NF>=2 && $2!="NULL" && $2!="" {s+=$2; n++} END {if(n>0) printf "%.2f", s/n; else print "0.00"}' "$1"; }
weekly_max_from_csv() { awk -F, 'NF>=2 && $2!="NULL" && $2!="" {if($2>max) max=$2} END {if(max) printf "%.2f", max; else print "0.00"}' "$1"; }

table_rows_from_csv() {
  local csv="$1" warn="$2" crit="$3"
  while IFS=, read -r day val rest; do
    local cls; cls=$(get_status_class "$val" "$warn" "$crit")
    if [[ -z "$val" || "$val" == "NULL" ]]; then
      printf "<tr><td>%s</td><td class=\"num\">-</td></tr>\n" "$day"
    else
      printf "<tr><td>%s</td><td class=\"num %s\">%.2f%%</td></tr>\n" "$day" "$cls" "$val"
    fi
  done < "$csv"
}

trend_text() {
  case "$1" in
    up)   echo "Increasing";;
    down) echo "Decreasing";;
    *)    echo "Stable";;
  esac
}

#############################################
# HTML - PostgreSQL Theme with Toggle
#############################################
render_html_header() {
cat <<'HTML'
<!DOCTYPE html>
<html lang="en" data-theme="dark">
<head>
<meta charset="utf-8"/>
<meta name="viewport" content="width=device-width, initial-scale=1"/>
<title>Capacity Planning Report - PostgreSQL</title>
<link href="https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600;700&display=swap" rel="stylesheet">
<style>
:root { --pg-blue: #336791; --pg-blue-light: #5a9fd4; --pg-blue-dark: #264653; --transition: 0.3s ease; }
[data-theme="light"] { --bg: #f5f7fa; --bg-alt: #ffffff; --surface: #ffffff; --border: #e1e5eb; --text: #1a202c; --text-muted: #718096; --card-shadow: 0 2px 8px rgba(51, 103, 145, 0.08); --hover-shadow: 0 8px 24px rgba(51, 103, 145, 0.12); }
[data-theme="dark"] { --bg: #0d1117; --bg-alt: #161b22; --surface: #1c2128; --border: #30363d; --text: #e6edf3; --text-muted: #8b949e; --card-shadow: 0 2px 8px rgba(0, 0, 0, 0.3); --hover-shadow: 0 8px 24px rgba(51, 103, 145, 0.2); }
* { box-sizing: border-box; margin: 0; padding: 0; }
body { background: var(--bg); color: var(--text); font-family: 'Inter', -apple-system, sans-serif; line-height: 1.6; padding: 32px; transition: background var(--transition), color var(--transition); min-height: 100vh; position: relative; overflow-x: hidden; }
.bg-animation { position: fixed; top: 0; left: 0; right: 0; bottom: 0; z-index: -1; overflow: hidden; }
.bg-orb { position: absolute; border-radius: 50%; filter: blur(80px); opacity: 0.12; animation: orb-float 25s ease-in-out infinite; }
.bg-orb-1 { width: 400px; height: 400px; background: var(--pg-blue); top: -100px; right: -100px; }
.bg-orb-2 { width: 300px; height: 300px; background: var(--pg-blue-light); bottom: -80px; left: -80px; animation-delay: -12s; }
@keyframes orb-float { 0%, 100% { transform: translate(0, 0) scale(1); } 33% { transform: translate(20px, -20px) scale(1.1); } 66% { transform: translate(-15px, 15px) scale(0.95); } }
.container { max-width: 1300px; margin: 0 auto; position: relative; z-index: 1; }
.card { background: var(--surface); border: 1px solid var(--border); border-radius: 12px; box-shadow: var(--card-shadow); transition: all var(--transition); }
.card:hover { box-shadow: var(--hover-shadow); }
.header { padding: 24px 28px; margin-bottom: 24px; display: flex; justify-content: space-between; align-items: center; flex-wrap: wrap; gap: 16px; }
.header-left h1 { font-size: 1.4rem; font-weight: 700; display: flex; align-items: center; gap: 12px; }
.pg-logo { width: 32px; height: 32px; background: linear-gradient(135deg, var(--pg-blue), var(--pg-blue-dark)); border-radius: 8px; display: flex; align-items: center; justify-content: center; font-weight: 800; color: white; font-size: 12px; }
.header-left p { color: var(--text-muted); font-size: 0.85rem; margin-top: 4px; }
.header-right { display: flex; align-items: center; gap: 16px; }
.header-badge { background: linear-gradient(135deg, var(--pg-blue), var(--pg-blue-light)); color: white; padding: 8px 16px; border-radius: 8px; font-size: 0.8rem; font-weight: 600; }
.theme-toggle { display: flex; align-items: center; background: var(--bg-alt); border: 1px solid var(--border); border-radius: 8px; padding: 4px; }
.theme-btn { padding: 6px 14px; border-radius: 6px; font-size: 0.75rem; font-weight: 600; color: var(--text-muted); background: transparent; border: none; cursor: pointer; transition: all var(--transition); }
.theme-btn.active { background: var(--pg-blue); color: white; }
.stats-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(150px, 1fr)); gap: 12px; margin-bottom: 24px; }
.stat-card { padding: 18px; text-align: center; transition: transform var(--transition); }
.stat-card:hover { transform: translateY(-2px); }
.stat-label { font-size: 0.65rem; color: var(--text-muted); text-transform: uppercase; letter-spacing: 0.5px; font-weight: 600; }
.stat-value { font-size: 1.5rem; font-weight: 700; color: var(--pg-blue); margin-top: 4px; }
.server-card { margin-bottom: 20px; overflow: hidden; }
.server-header { display: flex; align-items: center; gap: 12px; padding: 14px 20px; border-bottom: 1px solid var(--border); background: var(--bg-alt); }
.status-dot { width: 8px; height: 8px; border-radius: 50%; position: relative; }
.status-dot::after { content: ''; position: absolute; inset: -4px; border-radius: 50%; animation: pulse-ring 2s ease-out infinite; }
.status-dot.ok { background: #2ea043; } .status-dot.ok::after { border: 2px solid #2ea043; }
.status-dot.warning { background: #d29922; } .status-dot.warning::after { border: 2px solid #d29922; }
.status-dot.critical { background: #f85149; } .status-dot.critical::after { border: 2px solid #f85149; }
@keyframes pulse-ring { 0% { transform: scale(1); opacity: 0.8; } 100% { transform: scale(2.5); opacity: 0; } }
.server-name { font-weight: 600; font-size: 0.95rem; }
.server-body { padding: 20px; }
.metrics-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(350px, 1fr)); gap: 16px; margin-bottom: 16px; }
.metric-card { background: var(--bg-alt); border-radius: 10px; padding: 18px; border: 1px solid var(--border); }
.metric-header { display: flex; justify-content: space-between; align-items: center; margin-bottom: 10px; }
.metric-title { font-weight: 600; font-size: 0.85rem; }
.badge { padding: 3px 10px; border-radius: 6px; font-size: 0.65rem; font-weight: 600; text-transform: uppercase; }
.badge.ok { background: rgba(46, 160, 67, 0.15); color: #2ea043; }
.badge.warning { background: rgba(210, 153, 34, 0.15); color: #d29922; }
.badge.critical { background: rgba(248, 81, 73, 0.15); color: #f85149; }
.metric-value { font-size: 2.2rem; font-weight: 700; margin: 6px 0 12px; }
.metric-value.ok { color: #2ea043; }
.metric-value.warning { color: #d29922; }
.metric-value.critical { color: #f85149; }
.metric-stats { display: flex; gap: 20px; padding-top: 10px; border-top: 1px solid var(--border); }
.metric-stat-label { font-size: 0.65rem; color: var(--text-muted); }
.metric-stat-value { font-size: 0.85rem; font-weight: 600; margin-top: 2px; }
.chart-wrapper { margin-top: 14px; background: var(--bg); border-radius: 8px; padding: 14px; }
.chart { width: 100%; height: auto; }
.chart-grid { stroke: var(--border); stroke-width: 1; }
.chart-label { fill: var(--text-muted); font-size: 9px; font-family: 'Inter', sans-serif; }
.chart-line { fill: none; stroke-width: 2; stroke-linecap: round; stroke-linejoin: round; }
.expand-btn { display: flex; align-items: center; justify-content: center; gap: 6px; width: 100%; margin-top: 14px; padding: 8px; background: var(--bg); border: 1px solid var(--border); border-radius: 6px; font-size: 0.75rem; font-weight: 500; color: var(--text-muted); cursor: pointer; transition: all var(--transition); }
.expand-btn:hover { background: var(--border); color: var(--text); }
.expand-btn .arrow { transition: transform var(--transition); font-size: 0.7rem; }
.expand-btn.expanded .arrow { transform: rotate(180deg); }
.table-details { max-height: 0; overflow: hidden; transition: max-height 0.4s ease, opacity 0.3s ease, margin 0.3s ease; opacity: 0; margin-top: 0; }
.table-details.show { max-height: 300px; opacity: 1; margin-top: 12px; }
.table-wrapper { border: 1px solid var(--border); border-radius: 8px; overflow: hidden; max-height: 200px; overflow-y: auto; }
.table-wrapper::-webkit-scrollbar { width: 4px; }
.table-wrapper::-webkit-scrollbar-thumb { background: var(--pg-blue); border-radius: 2px; }
table { width: 100%; border-collapse: collapse; font-size: 0.8rem; }
th, td { padding: 10px 12px; text-align: left; }
th { background: var(--bg-alt); color: var(--text-muted); font-weight: 600; font-size: 0.65rem; text-transform: uppercase; position: sticky; top: 0; }
tr { border-bottom: 1px solid var(--border); }
tr:hover { background: var(--bg-alt); }
.num { text-align: right; font-family: 'JetBrains Mono', monospace; }
.ok { color: #2ea043; }
.warning { color: #d29922; }
.critical { color: #f85149; }
.disk-section { margin-top: 16px; }
.disk-title { font-weight: 600; margin-bottom: 10px; font-size: 0.85rem; }
.progress-bar { height: 6px; background: var(--border); border-radius: 3px; overflow: hidden; }
.progress-fill { height: 100%; border-radius: 3px; position: relative; }
.progress-fill::after { content: ''; position: absolute; inset: 0; background: linear-gradient(90deg, transparent, rgba(255,255,255,0.3), transparent); animation: shimmer 2s infinite; }
@keyframes shimmer { 0% { transform: translateX(-100%); } 100% { transform: translateX(100%); } }
.progress-fill.ok { background: linear-gradient(90deg, #238636, #2ea043); }
.progress-fill.warning { background: linear-gradient(90deg, #9e6a03, #d29922); }
.progress-fill.critical { background: linear-gradient(90deg, #da3633, #f85149); }
code { background: var(--bg-alt); padding: 2px 6px; border-radius: 4px; font-size: 0.8rem; color: var(--pg-blue-light); }
.footer { text-align: center; padding: 20px; color: var(--text-muted); font-size: 0.75rem; margin-top: 12px; }
.footer a { color: var(--pg-blue); text-decoration: none; font-weight: 600; }
@media (max-width: 768px) { body { padding: 16px; } .metrics-grid { grid-template-columns: 1fr; } .header { flex-direction: column; text-align: center; } }
</style>
</head>
<body>
<div class="bg-animation"><div class="bg-orb bg-orb-1"></div><div class="bg-orb bg-orb-2"></div></div>
<div class="container">
HTML
}

render_server_section() {
  local agent_id="$1" agent_name="$2"
  local cpu_csv="${DATA_DIR}/cpu_agent_${agent_id}.csv"
  local mem_csv="${DATA_DIR}/mem_agent_${agent_id}.csv"
  local fs_csv="${DATA_DIR}/fs_agent_${agent_id}.csv"

  $PSQL -c "$(sql_daily_cpu_for_agent "$agent_id")" > "$cpu_csv"
  $PSQL -c "$(sql_daily_mem_for_agent "$agent_id")" > "$mem_csv"
  $PSQL -c "$(sql_mountpoints_latest_for_agent "$agent_id" "$MOUNT_LIKE")" > "$fs_csv"

  local cpu_avg; cpu_avg="$(weekly_avg_from_csv "$cpu_csv")"
  local mem_avg; mem_avg="$(weekly_avg_from_csv "$mem_csv")"
  local cpu_max; cpu_max="$(weekly_max_from_csv "$cpu_csv")"
  local mem_max; mem_max="$(weekly_max_from_csv "$mem_csv")"
  local cpu_trend; cpu_trend="$(calc_trend "$cpu_csv")"
  local mem_trend; mem_trend="$(calc_trend "$mem_csv")"

  local server_status="ok"
  if awk -v cpu="$cpu_avg" -v mem="$mem_avg" -v cc="$CPU_CRIT_THRESHOLD" -v mc="$MEM_CRIT_THRESHOLD" 'BEGIN{exit !(cpu >= cc || mem >= mc)}'; then
    server_status="critical"
  elif awk -v cpu="$cpu_avg" -v mem="$mem_avg" -v cw="$CPU_WARN_THRESHOLD" -v mw="$MEM_WARN_THRESHOLD" 'BEGIN{exit !(cpu >= cw || mem >= mw)}'; then
    server_status="warning"
  fi

  local cpu_status; cpu_status="$(get_status_class "$cpu_avg" "$CPU_WARN_THRESHOLD" "$CPU_CRIT_THRESHOLD")"
  local mem_status; mem_status="$(get_status_class "$mem_avg" "$MEM_WARN_THRESHOLD" "$MEM_CRIT_THRESHOLD")"

  cat <<HTML
<div class="server-card card">
  <div class="server-header">
    <span class="status-dot ${server_status}"></span>
    <span class="server-name">${agent_name}</span>
  </div>
  <div class="server-body">
    <div class="metrics-grid">
      <div class="metric-card">
        <div class="metric-header">
          <span class="metric-title">CPU Usage</span>
          <span class="badge ${cpu_status}">${cpu_status}</span>
        </div>
        <div class="metric-value ${cpu_status}">${cpu_avg}%</div>
        <div class="metric-stats">
          <div><div class="metric-stat-label">Peak</div><div class="metric-stat-value">${cpu_max}%</div></div>
          <div><div class="metric-stat-label">Trend</div><div class="metric-stat-value">$(trend_text "$cpu_trend")</div></div>
        </div>
        <div class="chart-wrapper">$(generate_chart_svg "$cpu_csv" "cpu${agent_id}")</div>
        <button class="expand-btn" onclick="toggleTable(this)"><span>Show Data Table</span><span class="arrow">▼</span></button>
        <div class="table-details">
          <div class="table-wrapper">
            <table><thead><tr><th>Date</th><th class="num">Average</th></tr></thead>
            <tbody>$(table_rows_from_csv "$cpu_csv" "$CPU_WARN_THRESHOLD" "$CPU_CRIT_THRESHOLD")</tbody></table>
          </div>
        </div>
      </div>
      <div class="metric-card">
        <div class="metric-header">
          <span class="metric-title">Memory Usage</span>
          <span class="badge ${mem_status}">${mem_status}</span>
        </div>
        <div class="metric-value ${mem_status}">${mem_avg}%</div>
        <div class="metric-stats">
          <div><div class="metric-stat-label">Peak</div><div class="metric-stat-value">${mem_max}%</div></div>
          <div><div class="metric-stat-label">Trend</div><div class="metric-stat-value">$(trend_text "$mem_trend")</div></div>
        </div>
        <div class="chart-wrapper">$(generate_chart_svg "$mem_csv" "mem${agent_id}")</div>
        <button class="expand-btn" onclick="toggleTable(this)"><span>Show Data Table</span><span class="arrow">▼</span></button>
        <div class="table-details">
          <div class="table-wrapper">
            <table><thead><tr><th>Date</th><th class="num">Average</th></tr></thead>
            <tbody>$(table_rows_from_csv "$mem_csv" "$MEM_WARN_THRESHOLD" "$MEM_CRIT_THRESHOLD")</tbody></table>
          </div>
        </div>
      </div>
    </div>
    <div class="disk-section">
      <div class="disk-title">Storage</div>
      <table>
        <thead><tr><th>Mount Point</th><th class="num">Capacity</th><th class="num">Used</th><th class="num">Usage</th><th style="width:140px">Utilization</th></tr></thead>
        <tbody>
HTML

  while IFS=, read -r mnt tot used pct; do
    [[ -z "$mnt" ]] && continue
    local disk_status
    disk_status=$(get_status_class "$pct" "$DISK_WARN_THRESHOLD" "$DISK_CRIT_THRESHOLD")
    cat <<ROW
    <tr>
      <td><code>${mnt}</code></td>
      <td class="num">${tot} GB</td>
      <td class="num">${used} GB</td>
      <td class="num ${disk_status}">${pct}%</td>
      <td><div class="progress-bar"><div class="progress-fill ${disk_status}" style="width:${pct:-0}%"></div></div></td>
    </tr>
ROW
  done < "$fs_csv"

  echo "</tbody></table></div></div></div>"
}

#############################################
# Main
#############################################
{
  render_html_header

  cat <<HEADER
<div class="header card">
  <div class="header-left">
    <h1><div class="pg-logo">PG</div> Capacity Planning Report</h1>
    <p>PostgreSQL Infrastructure Monitoring</p>
  </div>
  <div class="header-right">
    <div class="theme-toggle">
      <button class="theme-btn" data-theme="light" onclick="setTheme('light')">Light</button>
      <button class="theme-btn active" data-theme="dark" onclick="setTheme('dark')">Dark</button>
    </div>
    <div class="header-badge">Last ${DAYS} Days</div>
  </div>
</div>
<div class="stats-grid">
  <div class="stat-card card"><div class="stat-label">Period</div><div class="stat-value">${DAYS} Days</div></div>
  <div class="stat-card card"><div class="stat-label">Servers</div><div class="stat-value">${#AGENT_FILTERS[@]}</div></div>
  <div class="stat-card card"><div class="stat-label">Updated</div><div class="stat-value">$(date '+%H:%M')</div></div>
  <div class="stat-card card"><div class="stat-label">Status</div><div class="stat-value">Active</div></div>
</div>
HEADER

  while IFS=, read -r id desc; do
    [[ -z "$id" ]] && continue
    render_server_section "$id" "$desc"
  done < <( $PSQL -c "$(sql_resolve_agents)" )

  cat <<'FOOTER'
<div class="footer">
  <a href="#">PostgreSQL</a> Capacity Planning v6.0 | Generated: GENERATED_DATE
</div>
</div>
<script>
function setTheme(theme) {
  document.documentElement.setAttribute('data-theme', theme);
  localStorage.setItem('theme', theme);
  document.querySelectorAll('.theme-btn').forEach(btn => {
    btn.classList.toggle('active', btn.dataset.theme === theme);
  });
}
function toggleTable(btn) {
  const details = btn.nextElementSibling;
  details.classList.toggle('show');
  btn.classList.toggle('expanded');
  const isExpanded = details.classList.contains('show');
  btn.querySelector('span:first-child').textContent = isExpanded ? 'Hide Data Table' : 'Show Data Table';
}
const savedTheme = localStorage.getItem('theme') || 'dark';
setTheme(savedTheme);
</script>
</body>
</html>
FOOTER
} | sed "s/GENERATED_DATE/$(date '+%Y-%m-%d %H:%M:%S')/" > "$OUTFILE"

echo "Report generated: $OUTFILE"
echo "Data saved in: $DATA_DIR"

#############################################
# Email Sending
#############################################
TO_EMAIL="dba-team@example.com"
FROM_EMAIL="pem-report@example.com"
SUBJECT="[Capacity Planning] PostgreSQL Infrastructure Report - $(date '+%Y-%m-%d')"

(
echo "Dear Database Operations Team,"
echo ""
echo "Please find attached the latest Capacity Planning Report for our PostgreSQL database infrastructure."
echo ""
echo "This report includes CPU utilization, memory consumption, and disk storage metrics for the past ${DAYS} days. We kindly request that you review the attached findings thoroughly."
echo ""
echo "Should any metrics exceed the established operational thresholds (marked in yellow for WARNING or red for CRITICAL), please take the necessary corrective actions promptly to ensure optimal system performance and stability."
echo ""
echo "Best regards,"
echo "Database Monitoring & Operations Team"
) | mailx -s "$SUBJECT" -a "$OUTFILE" -r "$FROM_EMAIL" "$TO_EMAIL"

echo "Email sent to: $TO_EMAIL"
