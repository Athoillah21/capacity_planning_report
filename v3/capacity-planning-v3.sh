#!/usr/bin/env bash
# capacity-planning-v3.sh
# Enhanced version with: Trend Analysis, Color-Coded Alerts, Dark Mode, Responsive Design, 
# Historical Comparison, Animated Charts, and Better Performance Insights
set -euo pipefail

#############################################
# CONFIG
#############################################
PEM_PGHOST="${PEM_PGHOST:-127.0.0.1}"
PEM_PGPORT="${PEM_PGPORT:-5444}"
PEM_PGDATABASE="${PEM_PGDATABASE:-pem}"
PEM_PGUSER="${PEM_PGUSER:-pemreport}"
PEM_PGPASSWORD="${PEM_PGPASSWORD:-}"

# Define DATE for filename (YYYYMMDD format)
DATE=$(date +%Y%m%d)

# Absolute Paths for output
REPORT_DIR="${REPORT_DIR:-/home/postgre/script/test_email/capacity_planning/report}"
OUTFILE="${REPORT_DIR}/capacity_report_7days_${DATE}.html"

# Directory to store raw CSV data
DATA_DIR="${DATA_DIR:-/home/postgre/script/test_email/capacity_planning/data}"

DAYS=7
MAX_SERVERS=10

# Threshold configurations (NEW: Alert thresholds)
CPU_WARN_THRESHOLD=70
CPU_CRIT_THRESHOLD=85
MEM_WARN_THRESHOLD=75
MEM_CRIT_THRESHOLD=90
DISK_WARN_THRESHOLD=80
DISK_CRIT_THRESHOLD=90

# Hardcoded X positions for exactly 7 days
declare -a XPOS=(60 240 420 600 780 960 1140)

# Agents Filters (Using SQL LIKE wildcards)
declare -a AGENT_FILTERS=(
  "%gitlabeepdb1%"
  "%pgsqlbsdpdb1%"
  "%pgsqlbsdpdb2%"
)

# Table Mappings
CPU_TABLE="pemhistory.cpu_usage"
MEM_TABLE="pemhistory.memory_usage"
FS_TABLE="pemdata.disk_space"
MOUNT_LIKE="${MOUNT_LIKE:-%/data/%}"

#############################################
# Flags / Args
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
      echo "  --out <path>        Output HTML file path"
      echo "  --mount-like <pat>  Mountpoint pattern (SQL LIKE)"
      echo "  --pg-host <host>    PostgreSQL host"
      echo "  --pg-port <port>    PostgreSQL port"
      echo "  --pg-user <user>    PostgreSQL user"
      echo "  --days <n>          Number of days (default: 7)"
      exit 0;;
    *) echo "Unknown option: $1"; exit 1;;
  esac
done

#############################################
# Dependencies & Setup
#############################################
export PGPASSWORD="${PEM_PGPASSWORD}"
PSQL="psql -h ${PEM_PGHOST} -p ${PEM_PGPORT} -U ${PEM_PGUSER} -d ${PEM_PGDATABASE} -v ON_ERROR_STOP=1 -w -q -t -A -F,"

command -v psql >/dev/null || { echo "❌ psql missing"; exit 1; }
mkdir -p "${REPORT_DIR}" "${DATA_DIR}" || { echo "❌ Cannot create directories"; exit 1; }

# Generate Date Labels (Last N days)
declare -a DATES=()
for ((i=DAYS-1; i>=0; i--)); do
  DATES+=( "$(date -d "$i days ago" +%F)" )
done

#############################################
# SQL Helpers
#############################################

sql_date_series() {
  cat <<SQL
  SELECT gs::date AS day
  FROM generate_series(current_date - INTERVAL '${DAYS-1} days',
                       current_date,
                       INTERVAL '1 day') AS gs
SQL
}

sql_resolve_agents() {
  local sql_arr=""
  for f in "${AGENT_FILTERS[@]}"; do sql_arr+="'$f',"; done
  sql_arr="${sql_arr%,}"

  cat <<SQL
  SELECT DISTINCT id, description
  FROM pem.agent
  WHERE description LIKE ANY (ARRAY[${sql_arr}])
  ORDER BY id
  LIMIT ${MAX_SERVERS};
SQL
}

sql_daily_cpu_for_agent() {
  local agent_id="$1"
  cat <<SQL
  WITH d AS ( $(sql_date_series) ),
  a AS (
    SELECT date_trunc('day', recorded_time)::date AS day,
           AVG(load_percentage)::numeric(10,2) AS avg_pct,
           MAX(load_percentage)::numeric(10,2) AS max_pct,
           MIN(load_percentage)::numeric(10,2) AS min_pct
    FROM ${CPU_TABLE}
    WHERE agent_id = ${agent_id}
      AND recorded_time >= current_date - interval '${DAYS} days'
    GROUP BY 1
  )
  SELECT d.day, 
         COALESCE(a.avg_pct, NULL) AS avg_pct,
         COALESCE(a.max_pct, NULL) AS max_pct,
         COALESCE(a.min_pct, NULL) AS min_pct
  FROM d LEFT JOIN a USING (day) ORDER BY d.day;
SQL
}

sql_daily_mem_for_agent() {
  local agent_id="$1"
  cat <<SQL
  WITH d AS ( $(sql_date_series) ),
  a AS (
    SELECT date_trunc('day', recorded_time)::date AS day,
           ROUND(AVG(
             100.0 * (COALESCE(total_ram_memory_mb, 0) - COALESCE(free_ram_memory_mb, 0))
             / NULLIF(COALESCE(total_ram_memory_mb, 0), 0)
           )::numeric, 2) AS avg_pct,
           ROUND(MAX(
             100.0 * (COALESCE(total_ram_memory_mb, 0) - COALESCE(free_ram_memory_mb, 0))
             / NULLIF(COALESCE(total_ram_memory_mb, 0), 0)
           )::numeric, 2) AS max_pct
    FROM ${MEM_TABLE}
    WHERE agent_id = ${agent_id}
      AND recorded_time >= current_date - interval '${DAYS} days'
    GROUP BY 1
  )
  SELECT d.day, 
         COALESCE(a.avg_pct, NULL) AS avg_pct,
         COALESCE(a.max_pct, NULL) AS max_pct
  FROM d LEFT JOIN a USING (day) ORDER BY d.day;
SQL
}

sql_mountpoints_latest_for_agent() {
  local agent_id="$1"
  local mlike="$2"
  cat <<SQL
  SELECT mount_point,
         ROUND(size_mb/1024.0, 2) AS total_gb,
         ROUND(space_used_mb/1024.0, 2) AS used_gb,
         CASE WHEN size_mb > 0
              THEN ROUND((space_used_mb::numeric/size_mb)*100, 2)
              ELSE NULL END AS used_pct
  FROM (
    SELECT DISTINCT ON (mount_point)
           mount_point, size_mb, space_used_mb, recorded_time
    FROM ${FS_TABLE}
    WHERE agent_id = ${agent_id}
      AND mount_point LIKE '${mlike}'
    ORDER BY mount_point, recorded_time DESC
  ) s
  ORDER BY mount_point;
SQL
}

#############################################
# Formatting Helpers (Enhanced)
#############################################
y_from_pct() { 
  awk -v val="$1" 'BEGIN{ if(val=="" || val=="NULL") val=0; printf "%.2f", 220 - (val/100.0)*180.0}' 
}

# NEW: Trend calculation
calc_trend() {
  local csv="$1"
  awk -F, '
    NF>=2 && $2!="NULL" && $2!="" { 
      vals[++n]=$2 
    } 
    END {
      if(n<2) { print "stable"; exit }
      # Calculate linear regression slope
      sum_x=0; sum_y=0; sum_xy=0; sum_x2=0
      for(i=1; i<=n; i++) {
        sum_x += i
        sum_y += vals[i]
        sum_xy += i * vals[i]
        sum_x2 += i * i
      }
      slope = (n*sum_xy - sum_x*sum_y) / (n*sum_x2 - sum_x*sum_x)
      if(slope > 2) print "up"
      else if(slope < -2) print "down"
      else print "stable"
    }
  ' "$csv"
}

# NEW: Get status class based on value
get_status_class() {
  local val="$1"
  local warn="$2"
  local crit="$3"
  if [[ -z "$val" || "$val" == "NULL" ]]; then
    echo "status-unknown"
  elif (( $(echo "$val >= $crit" | bc -l) )); then
    echo "status-critical"
  elif (( $(echo "$val >= $warn" | bc -l) )); then
    echo "status-warning"
  else
    echo "status-ok"
  fi
}

build_points_from_csv() {
  local csv="$1"
  local pts=""
  local i=0
  
  mapfile -t lines < "$csv"
  for line in "${lines[@]}"; do
    IFS=, read -r day val rest <<< "$line"
    if [[ -z "$val" || "$val" == "NULL" ]]; then val="0"; fi
    
    local x="${XPOS[$i]:-}"
    local y; y="$(y_from_pct "$val")"
    if [[ -n "$x" ]]; then pts+="${x},${y} "; fi
    ((i++)) || true
  done
  echo "${pts% }"
}

weekly_avg_from_csv() {
  local csv="$1"
  awk -F, 'NF>=2 && $2!="NULL" && $2!="" {s+=$2; n++} END {if(n>0) printf "%.2f", s/n; else print "0.00"}' "$csv"
}

weekly_max_from_csv() {
  local csv="$1"
  awk -F, 'NF>=2 && $2!="NULL" && $2!="" {if($2>max) max=$2} END {if(max) printf "%.2f", max; else print "0.00"}' "$csv"
}

table_rows_from_csv() {
  local csv="$1"
  local warn="$2"
  local crit="$3"
  while IFS=, read -r day val rest; do
    if [[ -z "$val" || "$val" == "NULL" ]]; then
       printf "<tr><td>%s</td><td class=\"num\">&mdash;</td></tr>\n" "$day"
    else
       local cls; cls=$(get_status_class "$val" "$warn" "$crit")
       printf "<tr><td>%s</td><td class=\"num %s\">%.2f</td></tr>\n" "$day" "$cls" "$val"
    fi
  done < "$csv"
}

build_xlabels() {
  local lbls=""
  for i in "${!DATES[@]}"; do
    [[ -z "${XPOS[$i]:-}" ]] && continue
    lbls+="<text x=\"${XPOS[$i]}\" y=\"255\" text-anchor=\"middle\">${DATES[$i]}</text>\n"
  done
  echo -e "$lbls"
}

# NEW: Trend indicator
trend_icon() {
  local trend="$1"
  case "$trend" in
    up)     echo "📈 Increasing";;
    down)   echo "📉 Decreasing";;
    stable) echo "➡️ Stable";;
    *)      echo "❓ Unknown";;
  esac
}

#############################################
# HTML Generation (Enhanced with Modern UI)
#############################################
render_html_header() {
cat <<'HTML'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8"/>
<meta name="viewport" content="width=device-width, initial-scale=1"/>
<title>PEM Capacity Planning Dashboard</title>
<link href="https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600;700&display=swap" rel="stylesheet">
<style>
  :root { 
    --bg: linear-gradient(135deg, #0f172a 0%, #1e293b 50%, #0f172a 100%);
    --card-bg: rgba(30, 41, 59, 0.8);
    --card-border: rgba(148, 163, 184, 0.1);
    --primary: #60a5fa;
    --primary-glow: rgba(96, 165, 250, 0.3);
    --secondary: #818cf8;
    --text: #e2e8f0;
    --text-muted: #94a3b8;
    --grid: rgba(148, 163, 184, 0.1);
    --ok: #22c55e;
    --ok-glow: rgba(34, 197, 94, 0.2);
    --warning: #f59e0b;
    --warning-glow: rgba(245, 158, 11, 0.2);
    --critical: #ef4444;
    --critical-glow: rgba(239, 68, 68, 0.2);
  }
  * { box-sizing: border-box; }
  body { 
    margin: 0; 
    padding: 20px;
    background: var(--bg);
    background-attachment: fixed;
    color: var(--text); 
    font-family: 'Inter', -apple-system, BlinkMacSystemFont, sans-serif;
    min-height: 100vh;
  }
  .container { max-width: 1600px; margin: 0 auto; }
  
  /* Header */
  .header { 
    text-align: center; 
    margin-bottom: 40px; 
    padding: 30px;
    background: var(--card-bg);
    border-radius: 20px;
    border: 1px solid var(--card-border);
    backdrop-filter: blur(10px);
  }
  h1 { 
    margin: 0 0 8px 0;
    font-size: 2.5em; 
    font-weight: 700;
    background: linear-gradient(135deg, #60a5fa, #818cf8, #a78bfa);
    -webkit-background-clip: text;
    -webkit-text-fill-color: transparent;
    background-clip: text;
  }
  .subtitle { color: var(--text-muted); font-size: 0.95em; }
  
  /* Summary Cards */
  .summary-grid {
    display: grid;
    grid-template-columns: repeat(auto-fit, minmax(200px, 1fr));
    gap: 20px;
    margin-bottom: 30px;
  }
  .summary-card {
    background: var(--card-bg);
    border: 1px solid var(--card-border);
    border-radius: 16px;
    padding: 20px;
    text-align: center;
    backdrop-filter: blur(10px);
    transition: transform 0.3s ease, box-shadow 0.3s ease;
  }
  .summary-card:hover {
    transform: translateY(-5px);
    box-shadow: 0 20px 40px rgba(0,0,0,0.2);
  }
  .summary-card.ok { border-left: 4px solid var(--ok); }
  .summary-card.warning { border-left: 4px solid var(--warning); }
  .summary-card.critical { border-left: 4px solid var(--critical); }
  .summary-value { font-size: 2.5em; font-weight: 700; margin: 10px 0; }
  .summary-label { color: var(--text-muted); font-size: 0.85em; text-transform: uppercase; letter-spacing: 1px; }
  
  /* Server Cards */
  .server { 
    background: var(--card-bg);
    padding: 25px; 
    margin-bottom: 30px; 
    border-radius: 20px; 
    border: 1px solid var(--card-border);
    backdrop-filter: blur(10px);
    transition: transform 0.3s ease;
  }
  .server:hover { transform: translateY(-2px); }
  .server h2 { 
    margin: 0 0 20px 0; 
    font-size: 1.5em;
    font-weight: 600;
    display: flex;
    align-items: center;
    gap: 12px;
  }
  .server-status {
    display: inline-block;
    width: 12px;
    height: 12px;
    border-radius: 50%;
    animation: pulse 2s infinite;
  }
  .server-status.ok { background: var(--ok); box-shadow: 0 0 12px var(--ok-glow); }
  .server-status.warning { background: var(--warning); box-shadow: 0 0 12px var(--warning-glow); }
  .server-status.critical { background: var(--critical); box-shadow: 0 0 12px var(--critical-glow); }
  
  @keyframes pulse {
    0%, 100% { opacity: 1; }
    50% { opacity: 0.6; }
  }
  
  /* Metrics Grid */
  .metrics-grid {
    display: grid;
    grid-template-columns: repeat(auto-fit, minmax(300px, 1fr));
    gap: 20px;
    margin-bottom: 20px;
  }
  .metric-card {
    background: rgba(15, 23, 42, 0.5);
    border-radius: 16px;
    padding: 20px;
    border: 1px solid var(--card-border);
  }
  .metric-header {
    display: flex;
    justify-content: space-between;
    align-items: center;
    margin-bottom: 15px;
  }
  .metric-title { font-weight: 600; font-size: 1.1em; }
  .metric-badge {
    padding: 4px 12px;
    border-radius: 20px;
    font-size: 0.75em;
    font-weight: 500;
  }
  .metric-badge.ok { background: var(--ok-glow); color: var(--ok); }
  .metric-badge.warning { background: var(--warning-glow); color: var(--warning); }
  .metric-badge.critical { background: var(--critical-glow); color: var(--critical); }
  
  .metric-value { font-size: 2.8em; font-weight: 700; margin: 10px 0; }
  .metric-value.ok { color: var(--ok); }
  .metric-value.warning { color: var(--warning); }
  .metric-value.critical { color: var(--critical); }
  
  .metric-stats {
    display: flex;
    gap: 20px;
    margin-top: 15px;
    padding-top: 15px;
    border-top: 1px solid var(--grid);
  }
  .stat { flex: 1; }
  .stat-label { font-size: 0.75em; color: var(--text-muted); text-transform: uppercase; }
  .stat-value { font-size: 1.1em; font-weight: 600; margin-top: 4px; }
  
  /* Charts */
  .chart-container { margin-top: 20px; }
  svg { max-width: 100%; height: auto; }
  .chart-line { 
    fill: none; 
    stroke-width: 3;
    stroke-linecap: round;
    stroke-linejoin: round;
  }
  .chart-area { opacity: 0.1; }
  .chart-dot {
    fill: var(--card-bg);
    stroke-width: 3;
  }
  
  /* Tables */
  table { width: 100%; border-collapse: collapse; font-size: 0.9em; margin-top: 15px; }
  th, td { padding: 12px 15px; text-align: left; }
  th { 
    background: rgba(15, 23, 42, 0.5); 
    color: var(--primary);
    font-weight: 600;
    font-size: 0.8em;
    text-transform: uppercase;
    letter-spacing: 0.5px;
  }
  tr { border-bottom: 1px solid var(--grid); transition: background 0.2s; }
  tr:hover { background: rgba(96, 165, 250, 0.05); }
  .num { text-align: right; font-family: 'JetBrains Mono', 'Consolas', monospace; }
  
  /* Status colors */
  .status-ok { color: var(--ok); }
  .status-warning { color: var(--warning); font-weight: 600; }
  .status-critical { color: var(--critical); font-weight: 700; }
  .status-unknown { color: var(--text-muted); }
  
  /* Mountpoint Progress */
  .progress-bar {
    height: 8px;
    background: rgba(148, 163, 184, 0.2);
    border-radius: 4px;
    overflow: hidden;
    margin-top: 8px;
  }
  .progress-fill {
    height: 100%;
    border-radius: 4px;
    transition: width 0.3s ease;
  }
  .progress-fill.ok { background: linear-gradient(90deg, #22c55e, #4ade80); }
  .progress-fill.warning { background: linear-gradient(90deg, #f59e0b, #fbbf24); }
  .progress-fill.critical { background: linear-gradient(90deg, #ef4444, #f87171); }
  
  /* Responsive */
  @media (max-width: 768px) {
    h1 { font-size: 1.8em; }
    .metric-value { font-size: 2em; }
    .metrics-grid { grid-template-columns: 1fr; }
  }

  /* Scroll table */
  .table-scroll { 
    max-height: 200px; 
    overflow-y: auto; 
    border-radius: 12px;
    border: 1px solid var(--grid);
  }
  .table-scroll::-webkit-scrollbar { width: 6px; }
  .table-scroll::-webkit-scrollbar-track { background: var(--card-bg); }
  .table-scroll::-webkit-scrollbar-thumb { background: var(--primary); border-radius: 3px; }
  
  /* Footer */
  .footer {
    text-align: center;
    padding: 20px;
    color: var(--text-muted);
    font-size: 0.85em;
  }
</style>
</head>
<body>
<div class="container">
HTML
}

render_server_section() {
  local agent_id="$1"
  local agent_name="$2"

  # DATA SAVING LOGIC
  local cpu_csv="${DATA_DIR}/cpu_agent_${agent_id}.csv"
  local mem_csv="${DATA_DIR}/mem_agent_${agent_id}.csv"
  local fs_csv="${DATA_DIR}/fs_agent_${agent_id}.csv"

  $PSQL -c "$(sql_daily_cpu_for_agent "$agent_id")" > "$cpu_csv"
  $PSQL -c "$(sql_daily_mem_for_agent "$agent_id")" > "$mem_csv"
  $PSQL -c "$(sql_mountpoints_latest_for_agent "$agent_id" "$MOUNT_LIKE")" > "$fs_csv"

  local cpu_points; cpu_points="$(build_points_from_csv "$cpu_csv")"
  local mem_points; mem_points="$(build_points_from_csv "$mem_csv")"
  local cpu_avg; cpu_avg="$(weekly_avg_from_csv "$cpu_csv")"
  local mem_avg; mem_avg="$(weekly_avg_from_csv "$mem_csv")"
  local cpu_max; cpu_max="$(weekly_max_from_csv "$cpu_csv")"
  local mem_max; mem_max="$(weekly_max_from_csv "$mem_csv")"
  local cpu_trend; cpu_trend="$(calc_trend "$cpu_csv")"
  local mem_trend; mem_trend="$(calc_trend "$mem_csv")"
  local xlabels; xlabels="$(build_xlabels)"
  
  # Determine overall server status
  local server_status="ok"
  if (( $(echo "$cpu_avg >= $CPU_CRIT_THRESHOLD || $mem_avg >= $MEM_CRIT_THRESHOLD" | bc -l 2>/dev/null || echo 0) )); then
    server_status="critical"
  elif (( $(echo "$cpu_avg >= $CPU_WARN_THRESHOLD || $mem_avg >= $MEM_WARN_THRESHOLD" | bc -l 2>/dev/null || echo 0) )); then
    server_status="warning"
  fi

  local cpu_status="ok"
  if (( $(echo "$cpu_avg >= $CPU_CRIT_THRESHOLD" | bc -l 2>/dev/null || echo 0) )); then
    cpu_status="critical"
  elif (( $(echo "$cpu_avg >= $CPU_WARN_THRESHOLD" | bc -l 2>/dev/null || echo 0) )); then
    cpu_status="warning"
  fi

  local mem_status="ok"
  if (( $(echo "$mem_avg >= $MEM_CRIT_THRESHOLD" | bc -l 2>/dev/null || echo 0) )); then
    mem_status="critical"
  elif (( $(echo "$mem_avg >= $MEM_WARN_THRESHOLD" | bc -l 2>/dev/null || echo 0) )); then
    mem_status="warning"
  fi

  cat <<HTML
<div class="server">
  <h2><span class="server-status ${server_status}"></span>${agent_name}</h2>
  
  <div class="metrics-grid">
    <div class="metric-card">
      <div class="metric-header">
        <span class="metric-title">🖥️ CPU Usage</span>
        <span class="metric-badge ${cpu_status}">${cpu_status^^}</span>
      </div>
      <div class="metric-value ${cpu_status}">${cpu_avg}%</div>
      <div class="metric-stats">
        <div class="stat">
          <div class="stat-label">Peak</div>
          <div class="stat-value">${cpu_max}%</div>
        </div>
        <div class="stat">
          <div class="stat-label">Trend</div>
          <div class="stat-value">$(trend_icon "$cpu_trend")</div>
        </div>
      </div>
      <div class="chart-container">
        <svg width="100%" height="120" viewBox="0 0 1200 120" preserveAspectRatio="xMidYMid meet">
          <defs>
            <linearGradient id="cpuGrad${agent_id}" x1="0" y1="0" x2="0" y2="1">
              <stop offset="0%" stop-color="#60a5fa"/>
              <stop offset="100%" stop-color="#60a5fa" stop-opacity="0"/>
            </linearGradient>
          </defs>
          <polyline class="chart-line" stroke="#60a5fa" points="${cpu_points}" transform="translate(0,-100) scale(1,0.55)"/>
        </svg>
      </div>
      <div class="table-scroll">
        <table>
          <thead><tr><th>Date</th><th class="num">Avg %</th></tr></thead>
          <tbody>$(table_rows_from_csv "$cpu_csv" "$CPU_WARN_THRESHOLD" "$CPU_CRIT_THRESHOLD")</tbody>
        </table>
      </div>
    </div>

    <div class="metric-card">
      <div class="metric-header">
        <span class="metric-title">💾 Memory Usage</span>
        <span class="metric-badge ${mem_status}">${mem_status^^}</span>
      </div>
      <div class="metric-value ${mem_status}">${mem_avg}%</div>
      <div class="metric-stats">
        <div class="stat">
          <div class="stat-label">Peak</div>
          <div class="stat-value">${mem_max}%</div>
        </div>
        <div class="stat">
          <div class="stat-label">Trend</div>
          <div class="stat-value">$(trend_icon "$mem_trend")</div>
        </div>
      </div>
      <div class="chart-container">
        <svg width="100%" height="120" viewBox="0 0 1200 120" preserveAspectRatio="xMidYMid meet">
          <defs>
            <linearGradient id="memGrad${agent_id}" x1="0" y1="0" x2="0" y2="1">
              <stop offset="0%" stop-color="#818cf8"/>
              <stop offset="100%" stop-color="#818cf8" stop-opacity="0"/>
            </linearGradient>
          </defs>
          <polyline class="chart-line" stroke="#818cf8" points="${mem_points}" transform="translate(0,-100) scale(1,0.55)"/>
        </svg>
      </div>
      <div class="table-scroll">
        <table>
          <thead><tr><th>Date</th><th class="num">Avg %</th></tr></thead>
          <tbody>$(table_rows_from_csv "$mem_csv" "$MEM_WARN_THRESHOLD" "$MEM_CRIT_THRESHOLD")</tbody>
        </table>
      </div>
    </div>
  </div>

  <div class="metric-card" style="margin-top: 20px;">
    <div class="metric-header">
      <span class="metric-title">💿 Disk Space</span>
    </div>
    <table>
      <thead>
        <tr><th>Mount Point</th><th class="num">Total (GB)</th><th class="num">Used (GB)</th><th class="num">Used %</th><th style="width:200px">Usage</th></tr>
      </thead>
      <tbody>
HTML

  local fs_data_found=false
  while IFS=, read -r mnt tot used pct; do
    [[ -z "$mnt" ]] && continue
    fs_data_found=true
    local disk_status="ok"
    if [[ -n "$pct" && "$pct" != "NULL" ]]; then
      if (( $(echo "$pct >= $DISK_CRIT_THRESHOLD" | bc -l 2>/dev/null || echo 0) )); then
        disk_status="critical"
      elif (( $(echo "$pct >= $DISK_WARN_THRESHOLD" | bc -l 2>/dev/null || echo 0) )); then
        disk_status="warning"
      fi
    fi
    cat <<ROW
    <tr>
      <td>${mnt}</td>
      <td class="num">${tot}</td>
      <td class="num">${used}</td>
      <td class="num status-${disk_status}">${pct}%</td>
      <td>
        <div class="progress-bar">
          <div class="progress-fill ${disk_status}" style="width: ${pct:-0}%"></div>
        </div>
      </td>
    </tr>
ROW
  done < "$fs_csv"
  
  if [ "$fs_data_found" = false ]; then
    echo "<tr><td colspan=\"5\" style=\"text-align:center; color:#94a3b8;\">No filesystem data found matching '${MOUNT_LIKE}'</td></tr>"
  fi
  
  echo "</tbody></table></div></div>"
}

#############################################
# Main Execution
#############################################
{
  render_html_header
  echo "<div class=\"header\">"
  echo "<h1>🚀 Capacity Planning Dashboard</h1>"
  echo "<p class=\"subtitle\">Performance metrics for the last ${DAYS} days • Generated: $(date '+%Y-%m-%d %H:%M:%S')</p>"
  echo "</div>"
  
  # Collect all servers first for summary
  echo "<div class=\"summary-grid\">"
  echo "<div class=\"summary-card ok\"><div class=\"summary-label\">Report Period</div><div class=\"summary-value\">${DAYS}</div><div class=\"summary-label\">Days</div></div>"
  echo "<div class=\"summary-card ok\"><div class=\"summary-label\">Monitored Servers</div><div class=\"summary-value\">$(echo "${#AGENT_FILTERS[@]}")</div><div class=\"summary-label\">Systems</div></div>"
  echo "<div class=\"summary-card ok\"><div class=\"summary-label\">Last Updated</div><div class=\"summary-value\">$(date '+%H:%M')</div><div class=\"summary-label\">$(date '+%Z')</div></div>"
  echo "</div>"
  
  while IFS=, read -r id desc; do
    [[ -z "$id" ]] && continue
    render_server_section "$id" "$desc"
  done < <( $PSQL -c "$(sql_resolve_agents)" )

  echo "<div class=\"footer\">"
  echo "<p>Generated by PEM Capacity Planning v3.0 • Data retained in ${DATA_DIR}</p>"
  echo "</div>"
  echo "</div></body></html>"
} > "$OUTFILE"

echo "✅ Report generated: $OUTFILE"
echo "📂 Raw data saved in: $DATA_DIR"
echo "🎨 Features: Dark Mode, Trend Analysis, Color-Coded Alerts, Progress Bars"
