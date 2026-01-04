#!/usr/bin/env bash
# capacity-planning-v5-telkom-modern.sh
# Telkom Indonesia Modern Theme - Elegant Design with Animations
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
REPORT_DIR="${REPORT_DIR:-/home/postgres/script/capacity_planning/report}"
OUTFILE="${REPORT_DIR}/capacity_report_${DATE}.html"
DATA_DIR="${DATA_DIR:-/home/postgres/script/capacity_planning/data}"

DAYS=7
MAX_SERVERS=10

CPU_WARN_THRESHOLD=70
CPU_CRIT_THRESHOLD=85
MEM_WARN_THRESHOLD=75
MEM_CRIT_THRESHOLD=90
DISK_WARN_THRESHOLD=80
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

declare -a DATES=()
for ((i=DAYS-1; i>=0; i--)); do
  DATES+=( "$(date -d "$i days ago" +%F)" )
done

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
  elif (( $(echo "$val >= $crit" | bc -l) )); then echo "critical"
  elif (( $(echo "$val >= $warn" | bc -l) )); then echo "warning"
  else echo "ok"; fi
}

build_points_from_csv() {
  local csv="$1" pts="" i=0
  mapfile -t lines < "$csv"
  local total=${#lines[@]}
  [[ $total -eq 0 ]] && total=1
  local x_step=$((380 / (total > 1 ? total - 1 : 1)))
  for line in "${lines[@]}"; do
    IFS=, read -r day val rest <<< "$line"
    if [[ -z "$val" || "$val" == "NULL" ]]; then val="0"; fi
    local x=$((80 + i * x_step))
    local y; y=$(awk -v val="$val" 'BEGIN{ printf "%.0f", 160 - (val/100.0)*140 }')
    pts+="${x},${y} "
    ((i++)) || true
  done
  echo "${pts% }"
}

build_area_from_csv() {
  local csv="$1"
  local pts="80,160 $(build_points_from_csv "$csv") "
  mapfile -t lines < "$csv"
  local total=${#lines[@]}
  local last_x=$((80 + (total > 0 ? total - 1 : 0) * (380 / (total > 1 ? total - 1 : 1))))
  echo "${pts}${last_x},160"
}

generate_chart_svg() {
  local csv="$1" color="$2" chart_id="$3"
  local points; points="$(build_points_from_csv "$csv")"
  local area_points; area_points="$(build_area_from_csv "$csv")"
  
  local date_labels="" circles="" i=0
  mapfile -t lines < "$csv"
  local total=${#lines[@]}
  [[ $total -eq 0 ]] && total=1
  local x_step=$((380 / (total > 1 ? total - 1 : 1)))
  
  for line in "${lines[@]}"; do
    IFS=, read -r day val rest <<< "$line"
    local x=$((80 + i * x_step))
    local short_date; short_date=$(echo "$day" | sed 's/^[0-9]*-//' | sed 's/-/\//')
    date_labels+="<text class=\"chart-label\" x=\"${x}\" y=\"180\" text-anchor=\"middle\">${short_date}</text>"
    if [[ -z "$val" || "$val" == "NULL" ]]; then val="0"; fi
    local y; y=$(awk -v val="$val" 'BEGIN{ printf "%.0f", 160 - (val/100.0)*140 }')
    circles+="<circle cx=\"${x}\" cy=\"${y}\" r=\"4\" fill=\"#0f0f23\" stroke=\"${color}\" stroke-width=\"2\"/>"
    ((i++)) || true
  done

  cat <<SVG
<svg viewBox="0 0 500 200" class="chart">
  <defs>
    <linearGradient id="grad-${chart_id}" x1="0%" y1="0%" x2="0%" y2="100%">
      <stop offset="0%" style="stop-color:${color};stop-opacity:0.4"/>
      <stop offset="100%" style="stop-color:${color};stop-opacity:0"/>
    </linearGradient>
  </defs>
  <line class="chart-grid" x1="50" y1="20" x2="480" y2="20"/>
  <line class="chart-grid" x1="50" y1="55" x2="480" y2="55"/>
  <line class="chart-grid" x1="50" y1="90" x2="480" y2="90"/>
  <line class="chart-grid" x1="50" y1="125" x2="480" y2="125"/>
  <line class="chart-grid" x1="50" y1="160" x2="480" y2="160"/>
  <line class="chart-axis" x1="50" y1="20" x2="50" y2="160"/>
  <line class="chart-axis" x1="50" y1="160" x2="480" y2="160"/>
  <text class="chart-label" x="45" y="24" text-anchor="end">100%</text>
  <text class="chart-label" x="45" y="59" text-anchor="end">75%</text>
  <text class="chart-label" x="45" y="94" text-anchor="end">50%</text>
  <text class="chart-label" x="45" y="129" text-anchor="end">25%</text>
  <text class="chart-label" x="45" y="164" text-anchor="end">0%</text>
  ${date_labels}
  <polygon fill="url(#grad-${chart_id})" points="${area_points}"/>
  <polyline class="chart-line" stroke="${color}" points="${points}"/>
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
# HTML - Telkom Modern Theme
#############################################
render_html_header() {
cat <<'HTML'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8"/>
<meta name="viewport" content="width=device-width, initial-scale=1"/>
<title>Capacity Planning Report - Telkom Indonesia</title>
<link href="https://fonts.googleapis.com/css2?family=Plus+Jakarta+Sans:wght@400;500;600;700;800&display=swap" rel="stylesheet">
<style>
:root {
  --telkom-red: #e11d48;
  --telkom-red-dark: #be123c;
  --telkom-red-light: #fb7185;
  --telkom-blue: #0ea5e9;
  --bg-gradient: linear-gradient(135deg, #0f0f23 0%, #1a1a2e 25%, #16213e 50%, #1a1a2e 75%, #0f0f23 100%);
  --glass-bg: rgba(255, 255, 255, 0.03);
  --glass-border: rgba(255, 255, 255, 0.08);
  --text: #f8fafc;
  --text-muted: #94a3b8;
  --grid: rgba(148, 163, 184, 0.08);
  --success: #22c55e;
  --success-glow: rgba(34, 197, 94, 0.25);
  --warning: #fbbf24;
  --warning-glow: rgba(251, 191, 36, 0.25);
  --danger: #ef4444;
  --danger-glow: rgba(239, 68, 68, 0.25);
}
* { box-sizing: border-box; margin: 0; padding: 0; }
body { 
  background: var(--bg-gradient); background-attachment: fixed; color: var(--text);
  font-family: 'Plus Jakarta Sans', -apple-system, sans-serif; min-height: 100vh; padding: 32px;
  position: relative; overflow-x: hidden;
}
body::before, body::after {
  content: ''; position: fixed; border-radius: 50%; filter: blur(100px); opacity: 0.35; z-index: -1;
  animation: float 20s ease-in-out infinite;
}
body::before { width: 500px; height: 500px; background: radial-gradient(circle, var(--telkom-red) 0%, transparent 70%); top: -150px; right: -150px; }
body::after { width: 400px; height: 400px; background: radial-gradient(circle, var(--telkom-blue) 0%, transparent 70%); bottom: -100px; left: -100px; animation-delay: -10s; }
@keyframes float { 0%, 100% { transform: translate(0, 0) scale(1); } 50% { transform: translate(20px, -20px) scale(1.05); } }
.container { max-width: 1400px; margin: 0 auto; position: relative; z-index: 1; }
.glass-card {
  background: var(--glass-bg); backdrop-filter: blur(20px); -webkit-backdrop-filter: blur(20px);
  border: 1px solid var(--glass-border); border-radius: 20px;
  box-shadow: 0 8px 32px rgba(225, 29, 72, 0.1), inset 0 1px 0 rgba(255,255,255,0.08);
}
.header { text-align: center; padding: 40px; margin-bottom: 32px; position: relative; overflow: hidden; }
.header::before { content: ''; position: absolute; top: 0; left: 50%; transform: translateX(-50%); width: 150px; height: 3px; background: linear-gradient(90deg, transparent, var(--telkom-red), transparent); }
.header h1 { font-size: 2.2rem; font-weight: 800; background: linear-gradient(135deg, #fff 0%, var(--telkom-red-light) 100%); -webkit-background-clip: text; -webkit-text-fill-color: transparent; background-clip: text; }
.header p { color: var(--text-muted); font-size: 0.9rem; margin-top: 8px; }
.header-badge { display: inline-block; margin-top: 16px; padding: 8px 20px; background: linear-gradient(135deg, var(--telkom-red), var(--telkom-red-dark)); border-radius: 30px; font-size: 0.8rem; font-weight: 600; }
.stats-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(180px, 1fr)); gap: 16px; margin-bottom: 32px; }
.stat-card { padding: 24px; text-align: center; transition: transform 0.3s, box-shadow 0.3s; }
.stat-card:hover { transform: translateY(-4px); box-shadow: 0 16px 40px rgba(225, 29, 72, 0.2); }
.stat-label { font-size: 0.7rem; color: var(--text-muted); text-transform: uppercase; letter-spacing: 1px; font-weight: 600; }
.stat-value { font-size: 2.2rem; font-weight: 800; margin-top: 8px; background: linear-gradient(135deg, #fff, var(--telkom-red-light)); -webkit-background-clip: text; -webkit-text-fill-color: transparent; background-clip: text; }
.server-card { margin-bottom: 28px; overflow: hidden; position: relative; }
.server-card::before { content: ''; position: absolute; left: 0; top: 0; bottom: 0; width: 3px; background: linear-gradient(to bottom, var(--telkom-red), var(--telkom-blue)); }
.server-header { display: flex; align-items: center; gap: 14px; padding: 20px 28px; border-bottom: 1px solid var(--glass-border); }
.status-indicator { width: 10px; height: 10px; border-radius: 50%; position: relative; }
.status-indicator::after { content: ''; position: absolute; inset: -3px; border-radius: 50%; animation: pulse 2s ease-out infinite; }
.status-indicator.ok { background: var(--success); } .status-indicator.ok::after { border: 2px solid var(--success); }
.status-indicator.warning { background: var(--warning); } .status-indicator.warning::after { border: 2px solid var(--warning); }
.status-indicator.critical { background: var(--danger); } .status-indicator.critical::after { border: 2px solid var(--danger); }
@keyframes pulse { 0% { transform: scale(1); opacity: 1; } 100% { transform: scale(2); opacity: 0; } }
.server-name { font-size: 1.2rem; font-weight: 700; }
.server-body { padding: 28px; }
.metrics-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(420px, 1fr)); gap: 24px; margin-bottom: 24px; }
.metric-card { background: rgba(15, 15, 35, 0.5); border-radius: 16px; padding: 24px; border: 1px solid var(--glass-border); position: relative; overflow: hidden; }
.metric-card::before { content: ''; position: absolute; top: 0; right: 0; width: 120px; height: 120px; background: radial-gradient(circle at top right, var(--telkom-red), transparent 70%); opacity: 0.08; }
.metric-header { display: flex; justify-content: space-between; align-items: center; margin-bottom: 16px; }
.metric-title { font-weight: 600; font-size: 1rem; }
.status-badge { padding: 5px 14px; border-radius: 20px; font-size: 0.7rem; font-weight: 700; text-transform: uppercase; letter-spacing: 0.5px; }
.status-badge.ok { background: var(--success-glow); color: var(--success); border: 1px solid var(--success); }
.status-badge.warning { background: var(--warning-glow); color: var(--warning); border: 1px solid var(--warning); }
.status-badge.critical { background: var(--danger-glow); color: var(--danger); border: 1px solid var(--danger); }
.metric-value { font-size: 3rem; font-weight: 800; margin: 12px 0; }
.metric-value.ok { color: var(--success); text-shadow: 0 0 30px var(--success-glow); }
.metric-value.warning { color: var(--warning); text-shadow: 0 0 30px var(--warning-glow); }
.metric-value.critical { color: var(--danger); text-shadow: 0 0 30px var(--danger-glow); }
.metric-stats { display: flex; gap: 32px; padding-top: 16px; border-top: 1px solid var(--grid); }
.metric-stat-label { font-size: 0.7rem; color: var(--text-muted); text-transform: uppercase; letter-spacing: 0.5px; }
.metric-stat-value { font-size: 1rem; font-weight: 600; margin-top: 4px; }
.chart-wrapper { margin-top: 20px; background: rgba(0,0,0,0.25); border-radius: 12px; padding: 20px; }
.chart { width: 100%; height: auto; }
.chart-grid { stroke: rgba(148, 163, 184, 0.12); stroke-width: 1; }
.chart-axis { stroke: rgba(148, 163, 184, 0.3); stroke-width: 1; }
.chart-label { fill: var(--text-muted); font-size: 10px; font-family: 'Plus Jakarta Sans', sans-serif; }
.chart-line { fill: none; stroke-width: 2.5; stroke-linecap: round; stroke-linejoin: round; filter: drop-shadow(0 0 6px currentColor); }
.table-wrapper { margin-top: 16px; border: 1px solid var(--grid); border-radius: 10px; overflow: hidden; max-height: 200px; overflow-y: auto; }
.table-wrapper::-webkit-scrollbar { width: 5px; }
.table-wrapper::-webkit-scrollbar-thumb { background: var(--telkom-red); border-radius: 3px; }
table { width: 100%; border-collapse: collapse; font-size: 0.85rem; }
th, td { padding: 12px 16px; text-align: left; }
th { background: rgba(225, 29, 72, 0.08); color: var(--telkom-red-light); font-weight: 600; font-size: 0.7rem; text-transform: uppercase; letter-spacing: 0.5px; position: sticky; top: 0; }
tr { border-bottom: 1px solid var(--grid); transition: background 0.2s; }
tr:hover { background: rgba(225, 29, 72, 0.04); }
.num { text-align: right; font-family: 'JetBrains Mono', monospace; font-weight: 500; }
.ok { color: var(--success); }
.warning { color: var(--warning); font-weight: 600; }
.critical { color: var(--danger); font-weight: 700; }
.disk-section { margin-top: 24px; background: rgba(15, 15, 35, 0.5); border-radius: 16px; padding: 24px; border: 1px solid var(--glass-border); }
.disk-title { font-weight: 600; margin-bottom: 16px; font-size: 1rem; }
.progress-bar { height: 8px; background: rgba(255, 255, 255, 0.1); border-radius: 4px; overflow: hidden; }
.progress-fill { height: 100%; border-radius: 4px; position: relative; overflow: hidden; }
.progress-fill::after { content: ''; position: absolute; inset: 0; background: linear-gradient(90deg, transparent, rgba(255,255,255,0.25), transparent); animation: shimmer 2s infinite; }
@keyframes shimmer { 0% { transform: translateX(-100%); } 100% { transform: translateX(100%); } }
.progress-fill.ok { background: linear-gradient(90deg, #16a34a, #22c55e); }
.progress-fill.warning { background: linear-gradient(90deg, #d97706, #f59e0b); }
.progress-fill.critical { background: linear-gradient(90deg, #dc2626, #ef4444); }
code { background: rgba(225, 29, 72, 0.1); padding: 3px 8px; border-radius: 5px; font-size: 0.85rem; color: var(--telkom-red-light); }
.footer { text-align: center; padding: 32px; color: var(--text-muted); font-size: 0.85rem; }
.footer span { color: var(--telkom-red-light); font-weight: 600; }
@media (max-width: 768px) { body { padding: 16px; } .metrics-grid { grid-template-columns: 1fr; } .header h1 { font-size: 1.6rem; } }
</style>
</head>
<body>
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
  (( $(echo "$cpu_avg >= $CPU_CRIT_THRESHOLD || $mem_avg >= $MEM_CRIT_THRESHOLD" | bc -l 2>/dev/null || echo 0) )) && server_status="critical"
  (( $(echo "$cpu_avg >= $CPU_WARN_THRESHOLD || $mem_avg >= $MEM_WARN_THRESHOLD" | bc -l 2>/dev/null || echo 0) )) && [[ "$server_status" == "ok" ]] && server_status="warning"

  local cpu_status; cpu_status="$(get_status_class "$cpu_avg" "$CPU_WARN_THRESHOLD" "$CPU_CRIT_THRESHOLD")"
  local mem_status; mem_status="$(get_status_class "$mem_avg" "$MEM_WARN_THRESHOLD" "$MEM_CRIT_THRESHOLD")"

  cat <<HTML
<div class="server-card glass-card">
  <div class="server-header">
    <span class="status-indicator ${server_status}"></span>
    <span class="server-name">${agent_name}</span>
  </div>
  <div class="server-body">
    <div class="metrics-grid">
      <div class="metric-card">
        <div class="metric-header">
          <span class="metric-title">CPU Usage</span>
          <span class="status-badge ${cpu_status}">${cpu_status}</span>
        </div>
        <div class="metric-value ${cpu_status}">${cpu_avg}%</div>
        <div class="metric-stats">
          <div><div class="metric-stat-label">Peak</div><div class="metric-stat-value">${cpu_max}%</div></div>
          <div><div class="metric-stat-label">7-Day Trend</div><div class="metric-stat-value">$(trend_text "$cpu_trend")</div></div>
        </div>
        <div class="chart-wrapper">$(generate_chart_svg "$cpu_csv" "#e11d48" "cpu${agent_id}")</div>
        <div class="table-wrapper">
          <table><thead><tr><th>Date</th><th class="num">Average</th></tr></thead>
          <tbody>$(table_rows_from_csv "$cpu_csv" "$CPU_WARN_THRESHOLD" "$CPU_CRIT_THRESHOLD")</tbody></table>
        </div>
      </div>
      <div class="metric-card">
        <div class="metric-header">
          <span class="metric-title">Memory Usage</span>
          <span class="status-badge ${mem_status}">${mem_status}</span>
        </div>
        <div class="metric-value ${mem_status}">${mem_avg}%</div>
        <div class="metric-stats">
          <div><div class="metric-stat-label">Peak</div><div class="metric-stat-value">${mem_max}%</div></div>
          <div><div class="metric-stat-label">7-Day Trend</div><div class="metric-stat-value">$(trend_text "$mem_trend")</div></div>
        </div>
        <div class="chart-wrapper">$(generate_chart_svg "$mem_csv" "#0ea5e9" "mem${agent_id}")</div>
        <div class="table-wrapper">
          <table><thead><tr><th>Date</th><th class="num">Average</th></tr></thead>
          <tbody>$(table_rows_from_csv "$mem_csv" "$MEM_WARN_THRESHOLD" "$MEM_CRIT_THRESHOLD")</tbody></table>
        </div>
      </div>
    </div>
    <div class="disk-section">
      <div class="disk-title">Storage Overview</div>
      <table>
        <thead><tr><th>Mount Point</th><th class="num">Capacity</th><th class="num">Used</th><th class="num">Usage</th><th style="width:180px">Utilization</th></tr></thead>
        <tbody>
HTML

  while IFS=, read -r mnt tot used pct; do
    [[ -z "$mnt" ]] && continue
    local disk_status="ok"
    [[ -n "$pct" && "$pct" != "NULL" ]] && {
      (( $(echo "$pct >= $DISK_CRIT_THRESHOLD" | bc -l 2>/dev/null || echo 0) )) && disk_status="critical"
      (( $(echo "$pct >= $DISK_WARN_THRESHOLD" | bc -l 2>/dev/null || echo 0) )) && [[ "$disk_status" == "ok" ]] && disk_status="warning"
    }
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
<div class="header glass-card">
  <h1>Capacity Planning Report</h1>
  <p>Database Infrastructure Monitoring Dashboard</p>
  <div class="header-badge">Last ${DAYS} Days | Generated: $(date '+%Y-%m-%d %H:%M')</div>
</div>

<div class="stats-grid">
  <div class="stat-card glass-card"><div class="stat-label">Analysis Period</div><div class="stat-value">${DAYS} Days</div></div>
  <div class="stat-card glass-card"><div class="stat-label">Monitored Servers</div><div class="stat-value">${#AGENT_FILTERS[@]}</div></div>
  <div class="stat-card glass-card"><div class="stat-label">Last Updated</div><div class="stat-value">$(date '+%H:%M')</div></div>
  <div class="stat-card glass-card"><div class="stat-label">System Status</div><div class="stat-value">Active</div></div>
</div>
HEADER

  while IFS=, read -r id desc; do
    [[ -z "$id" ]] && continue
    render_server_section "$id" "$desc"
  done < <( $PSQL -c "$(sql_resolve_agents)" )

  cat <<FOOTER
<div class="footer">
  <span>Capacity Planning v5.0</span> | Telkom Indonesia | Generated: $(date '+%Y-%m-%d %H:%M:%S')
</div>
</div>
</body>
</html>
FOOTER
} > "$OUTFILE"

echo "Report generated: $OUTFILE"
echo "Data saved in: $DATA_DIR"

#############################################
# Email Sending
#############################################
TO_EMAIL="dba-team@example.com"
FROM_EMAIL="pem-report@example.com"
SUBJECT="[Capacity Planning] Database Infrastructure Report - $(date '+%Y-%m-%d')"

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
