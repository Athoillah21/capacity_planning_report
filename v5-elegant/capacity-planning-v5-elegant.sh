#!/usr/bin/env bash
# capacity-planning-v5-elegant.sh
# Modern Elegant Design - Clean Professional Theme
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
    --out)          OUTFILE="$2"; shift 2;;
    --mount-like)   MOUNT_LIKE="$2"; shift 2;;
    --pg-host)      PEM_PGHOST="$2"; shift 2;;
    --pg-port)      PEM_PGPORT="$2"; shift 2;;
    --pg-user)      PEM_PGUSER="$2"; shift 2;;
    --days)         DAYS="$2"; shift 2;;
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
  local csv="$1" color="$2"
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
    date_labels+="<text class=\"axis-label\" x=\"${x}\" y=\"180\" text-anchor=\"middle\">${short_date}</text>"
    if [[ -z "$val" || "$val" == "NULL" ]]; then val="0"; fi
    local y; y=$(awk -v val="$val" 'BEGIN{ printf "%.0f", 160 - (val/100.0)*140 }')
    circles+="<circle cx=\"${x}\" cy=\"${y}\" r=\"4\" fill=\"#fff\" stroke=\"${color}\" stroke-width=\"2\"/>"
    ((i++)) || true
  done

  cat <<SVG
<svg viewBox="0 0 500 200" class="chart">
  <defs>
    <linearGradient id="grad-${color//[^a-z0-9]/}" x1="0%" y1="0%" x2="0%" y2="100%">
      <stop offset="0%" style="stop-color:${color};stop-opacity:0.3"/>
      <stop offset="100%" style="stop-color:${color};stop-opacity:0"/>
    </linearGradient>
  </defs>
  <line class="grid" x1="50" y1="20" x2="480" y2="20"/>
  <line class="grid" x1="50" y1="55" x2="480" y2="55"/>
  <line class="grid" x1="50" y1="90" x2="480" y2="90"/>
  <line class="grid" x1="50" y1="125" x2="480" y2="125"/>
  <line class="grid" x1="50" y1="160" x2="480" y2="160"/>
  <line class="axis" x1="50" y1="20" x2="50" y2="160"/>
  <line class="axis" x1="50" y1="160" x2="480" y2="160"/>
  <text class="axis-label" x="45" y="24" text-anchor="end">100%</text>
  <text class="axis-label" x="45" y="59" text-anchor="end">75%</text>
  <text class="axis-label" x="45" y="94" text-anchor="end">50%</text>
  <text class="axis-label" x="45" y="129" text-anchor="end">25%</text>
  <text class="axis-label" x="45" y="164" text-anchor="end">0%</text>
  ${date_labels}
  <polygon fill="url(#grad-${color//[^a-z0-9]/})" points="${area_points}"/>
  <polyline class="line" stroke="${color}" points="${points}"/>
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
      printf "<tr><td>%s</td><td class=\"num\">—</td></tr>\n" "$day"
    else
      printf "<tr><td>%s</td><td class=\"num %s\">%.2f%%</td></tr>\n" "$day" "$cls" "$val"
    fi
  done < "$csv"
}

trend_text() {
  case "$1" in
    up)     echo "Increasing";;
    down)   echo "Decreasing";;
    *)      echo "Stable";;
  esac
}

#############################################
# HTML - Modern Elegant Theme
#############################################
render_html_header() {
cat <<'HTML'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8"/>
<meta name="viewport" content="width=device-width, initial-scale=1"/>
<title>Capacity Planning Report</title>
<link href="https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600;700&display=swap" rel="stylesheet">
<style>
:root {
  --bg: #f8fafc;
  --surface: #ffffff;
  --border: #e2e8f0;
  --text: #1e293b;
  --text-secondary: #64748b;
  --primary: #3b82f6;
  --primary-light: #eff6ff;
  --success: #10b981;
  --success-bg: #ecfdf5;
  --warning: #f59e0b;
  --warning-bg: #fffbeb;
  --danger: #ef4444;
  --danger-bg: #fef2f2;
  --shadow: 0 1px 3px rgba(0,0,0,0.08), 0 1px 2px rgba(0,0,0,0.06);
  --shadow-lg: 0 10px 15px -3px rgba(0,0,0,0.08), 0 4px 6px -2px rgba(0,0,0,0.04);
}

* { box-sizing: border-box; margin: 0; padding: 0; }

body {
  background: var(--bg);
  color: var(--text);
  font-family: 'Inter', -apple-system, sans-serif;
  line-height: 1.6;
  padding: 32px;
}

.container { max-width: 1400px; margin: 0 auto; }

/* Header */
.header {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: 16px;
  padding: 32px;
  margin-bottom: 24px;
  box-shadow: var(--shadow);
}

.header-content {
  display: flex;
  justify-content: space-between;
  align-items: center;
}

.header h1 {
  font-size: 1.75rem;
  font-weight: 700;
  color: var(--text);
}

.header p { color: var(--text-secondary); font-size: 0.875rem; margin-top: 4px; }

.badge {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  padding: 8px 16px;
  background: var(--primary-light);
  color: var(--primary);
  border-radius: 8px;
  font-size: 0.875rem;
  font-weight: 600;
}

/* Stats Grid */
.stats-grid {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(200px, 1fr));
  gap: 16px;
  margin-bottom: 24px;
}

.stat-card {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: 12px;
  padding: 20px;
  box-shadow: var(--shadow);
}

.stat-label { font-size: 0.75rem; color: var(--text-secondary); text-transform: uppercase; letter-spacing: 0.5px; font-weight: 600; }
.stat-value { font-size: 2rem; font-weight: 700; color: var(--text); margin-top: 4px; }

/* Server Card */
.server-card {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: 16px;
  margin-bottom: 24px;
  box-shadow: var(--shadow);
  overflow: hidden;
}

.server-header {
  display: flex;
  align-items: center;
  gap: 12px;
  padding: 20px 24px;
  border-bottom: 1px solid var(--border);
  background: var(--bg);
}

.status-dot {
  width: 10px;
  height: 10px;
  border-radius: 50%;
}
.status-dot.ok { background: var(--success); }
.status-dot.warning { background: var(--warning); }
.status-dot.critical { background: var(--danger); }

.server-name { font-size: 1.125rem; font-weight: 600; }

.server-body { padding: 24px; }

/* Metrics */
.metrics-grid {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(400px, 1fr));
  gap: 24px;
  margin-bottom: 24px;
}

.metric-card {
  background: var(--bg);
  border-radius: 12px;
  padding: 20px;
}

.metric-header {
  display: flex;
  justify-content: space-between;
  align-items: center;
  margin-bottom: 16px;
}

.metric-title { font-weight: 600; color: var(--text); }

.status-badge {
  padding: 4px 12px;
  border-radius: 20px;
  font-size: 0.75rem;
  font-weight: 600;
  text-transform: uppercase;
}
.status-badge.ok { background: var(--success-bg); color: var(--success); }
.status-badge.warning { background: var(--warning-bg); color: var(--warning); }
.status-badge.critical { background: var(--danger-bg); color: var(--danger); }

.metric-value {
  font-size: 2.5rem;
  font-weight: 700;
  margin-bottom: 16px;
}
.metric-value.ok { color: var(--success); }
.metric-value.warning { color: var(--warning); }
.metric-value.critical { color: var(--danger); }

.metric-stats {
  display: flex;
  gap: 24px;
  padding-top: 16px;
  border-top: 1px solid var(--border);
}

.metric-stat-label { font-size: 0.75rem; color: var(--text-secondary); }
.metric-stat-value { font-size: 0.875rem; font-weight: 600; margin-top: 2px; }

/* Chart */
.chart-wrapper {
  margin-top: 16px;
  background: var(--surface);
  border-radius: 8px;
  padding: 16px;
  border: 1px solid var(--border);
}

.chart { width: 100%; height: auto; }
.grid { stroke: var(--border); stroke-width: 1; }
.axis { stroke: var(--text-secondary); stroke-width: 1; opacity: 0.3; }
.axis-label { fill: var(--text-secondary); font-size: 10px; font-family: 'Inter', sans-serif; }
.line { fill: none; stroke-width: 2.5; stroke-linecap: round; stroke-linejoin: round; }

/* Table */
.table-wrapper { margin-top: 16px; border: 1px solid var(--border); border-radius: 8px; overflow: hidden; }
table { width: 100%; border-collapse: collapse; font-size: 0.875rem; }
th, td { padding: 12px 16px; text-align: left; }
th { background: var(--bg); color: var(--text-secondary); font-weight: 600; font-size: 0.75rem; text-transform: uppercase; letter-spacing: 0.5px; }
tr { border-bottom: 1px solid var(--border); }
tr:last-child { border-bottom: none; }
tr:hover { background: var(--bg); }
.num { text-align: right; font-family: 'JetBrains Mono', monospace; }
.ok { color: var(--success); }
.warning { color: var(--warning); font-weight: 600; }
.critical { color: var(--danger); font-weight: 700; }

/* Disk Section */
.disk-section { margin-top: 24px; }
.disk-title { font-weight: 600; margin-bottom: 16px; }

.progress-bar {
  height: 8px;
  background: var(--border);
  border-radius: 4px;
  overflow: hidden;
}
.progress-fill { height: 100%; border-radius: 4px; transition: width 0.3s; }
.progress-fill.ok { background: var(--success); }
.progress-fill.warning { background: var(--warning); }
.progress-fill.critical { background: var(--danger); }

/* Footer */
.footer {
  text-align: center;
  padding: 24px;
  color: var(--text-secondary);
  font-size: 0.875rem;
}

@media (max-width: 768px) {
  body { padding: 16px; }
  .metrics-grid { grid-template-columns: 1fr; }
  .header-content { flex-direction: column; align-items: flex-start; gap: 16px; }
}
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
<div class="server-card">
  <div class="server-header">
    <span class="status-dot ${server_status}"></span>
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
          <div><div class="metric-stat-label">Trend</div><div class="metric-stat-value">$(trend_text "$cpu_trend")</div></div>
        </div>
        <div class="chart-wrapper">$(generate_chart_svg "$cpu_csv" "#3b82f6")</div>
        <div class="table-wrapper">
          <table><thead><tr><th>Date</th><th class="num">Avg</th></tr></thead>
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
          <div><div class="metric-stat-label">Trend</div><div class="metric-stat-value">$(trend_text "$mem_trend")</div></div>
        </div>
        <div class="chart-wrapper">$(generate_chart_svg "$mem_csv" "#8b5cf6")</div>
        <div class="table-wrapper">
          <table><thead><tr><th>Date</th><th class="num">Avg</th></tr></thead>
          <tbody>$(table_rows_from_csv "$mem_csv" "$MEM_WARN_THRESHOLD" "$MEM_CRIT_THRESHOLD")</tbody></table>
        </div>
      </div>
    </div>
    <div class="disk-section">
      <div class="disk-title">Storage</div>
      <div class="table-wrapper">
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

  echo "</tbody></table></div></div></div></div>"
}

#############################################
# Main
#############################################
{
  render_html_header

  cat <<HEADER
<div class="header">
  <div class="header-content">
    <div>
      <h1>Capacity Planning Report</h1>
      <p>Database Infrastructure Monitoring</p>
    </div>
    <div class="badge">Last ${DAYS} Days</div>
  </div>
</div>

<div class="stats-grid">
  <div class="stat-card"><div class="stat-label">Period</div><div class="stat-value">${DAYS} Days</div></div>
  <div class="stat-card"><div class="stat-label">Servers</div><div class="stat-value">${#AGENT_FILTERS[@]}</div></div>
  <div class="stat-card"><div class="stat-label">Generated</div><div class="stat-value">$(date '+%H:%M')</div></div>
  <div class="stat-card"><div class="stat-label">Status</div><div class="stat-value">Active</div></div>
</div>
HEADER

  while IFS=, read -r id desc; do
    [[ -z "$id" ]] && continue
    render_server_section "$id" "$desc"
  done < <( $PSQL -c "$(sql_resolve_agents)" )

  cat <<FOOTER
<div class="footer">
  Capacity Planning Report v5.0 | Generated: $(date '+%Y-%m-%d %H:%M:%S')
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
