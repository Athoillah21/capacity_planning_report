#!/usr/bin/env bash
# capacity-planning-v4-telkom.sh
# Telkom Indonesia Theme with Glassmorphism Design
# Colors: Red (#e11d48), White, Blue accents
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
OUTFILE="${REPORT_DIR}/capacity_report_telkom_${DATE}.html"
DATA_DIR="${DATA_DIR:-/home/postgres/script/test_email/capacity_planning_mail/data}"

DAYS=7
MAX_SERVERS=10

# Thresholds
CPU_WARN_THRESHOLD=70
CPU_CRIT_THRESHOLD=85
MEM_WARN_THRESHOLD=75
MEM_CRIT_THRESHOLD=90
DISK_WARN_THRESHOLD=80
DISK_CRIT_THRESHOLD=90

declare -a XPOS=(60 240 420 600 780 960 1140)

declare -a AGENT_FILTERS=(
  "%jabotabekjbrpdb1%"
  "%itjaboslspdb1%"
)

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
# Formatting Helpers
#############################################
y_from_pct() { 
  awk -v val="$1" 'BEGIN{ if(val=="" || val=="NULL") val=0; printf "%.2f", 220 - (val/100.0)*180.0}' 
}

calc_trend() {
  local csv="$1"
  awk -F, '
    NF>=2 && $2!="NULL" && $2!="" { vals[++n]=$2 } 
    END {
      if(n<2) { print "stable"; exit }
      sum_x=0; sum_y=0; sum_xy=0; sum_x2=0
      for(i=1; i<=n; i++) {
        sum_x += i; sum_y += vals[i]; sum_xy += i * vals[i]; sum_x2 += i * i
      }
      slope = (n*sum_xy - sum_x*sum_y) / (n*sum_x2 - sum_x*sum_x)
      if(slope > 2) print "up"
      else if(slope < -2) print "down"
      else print "stable"
    }
  ' "$csv"
}

get_status_class() {
  local val="$1" warn="$2" crit="$3"
  if [[ -z "$val" || "$val" == "NULL" ]]; then echo "status-unknown"
  elif (( $(echo "$val >= $crit" | bc -l) )); then echo "status-critical"
  elif (( $(echo "$val >= $warn" | bc -l) )); then echo "status-warning"
  else echo "status-ok"; fi
}

build_points_from_csv() {
  local csv="$1" pts="" i=0
  # Chart area: x from 80 to 460, y from 20 (100%) to 160 (0%)
  local chart_width=380  # 460-80
  local chart_height=140 # 160-20
  local x_start=80
  local y_bottom=160
  
  mapfile -t lines < "$csv"
  local total=${#lines[@]}
  [[ $total -eq 0 ]] && total=1
  local x_step=$((chart_width / (total > 1 ? total - 1 : 1)))
  
  for line in "${lines[@]}"; do
    IFS=, read -r day val rest <<< "$line"
    if [[ -z "$val" || "$val" == "NULL" ]]; then val="0"; fi
    local x=$((x_start + i * x_step))
    local y; y=$(awk -v val="$val" -v h="$chart_height" -v b="$y_bottom" 'BEGIN{ printf "%.0f", b - (val/100.0)*h }')
    pts+="${x},${y} "
    ((i++)) || true
  done
  echo "${pts% }"
}

# Build area polygon points (for fill under line)
build_area_from_csv() {
  local csv="$1"
  local pts="80,160 "  # Start at bottom-left
  pts+="$(build_points_from_csv "$csv") "
  # Get last x position
  local last_x=460
  mapfile -t lines < "$csv"
  local total=${#lines[@]}
  if [[ $total -gt 0 ]]; then
    last_x=$((80 + (total - 1) * (380 / (total > 1 ? total - 1 : 1))))
  fi
  pts+="${last_x},160"  # End at bottom-right
  echo "$pts"
}

# Generate chart SVG with axes
generate_chart_svg() {
  local csv="$1"
  local color="$2"
  local title="$3"
  
  local points; points="$(build_points_from_csv "$csv")"
  local area_points; area_points="$(build_area_from_csv "$csv")"
  
  # Get date labels from CSV
  local date_labels=""
  local i=0
  local total=0
  mapfile -t lines < "$csv"
  total=${#lines[@]}
  [[ $total -eq 0 ]] && total=1
  local x_step=$((380 / (total > 1 ? total - 1 : 1)))
  
  for line in "${lines[@]}"; do
    IFS=, read -r day val rest <<< "$line"
    local x=$((80 + i * x_step))
    local short_date; short_date=$(echo "$day" | sed 's/^[0-9]*-//' | sed 's/-/\//')
    date_labels+="<text class=\"chart-label\" x=\"${x}\" y=\"180\" text-anchor=\"middle\">${short_date}</text>"
    ((i++)) || true
  done
  
  # Generate data point circles
  local circles=""
  i=0
  for line in "${lines[@]}"; do
    IFS=, read -r day val rest <<< "$line"
    if [[ -z "$val" || "$val" == "NULL" ]]; then val="0"; fi
    local x=$((80 + i * x_step))
    local y; y=$(awk -v val="$val" 'BEGIN{ printf "%.0f", 160 - (val/100.0)*140 }')
    circles+="<circle class=\"chart-dot\" cx=\"${x}\" cy=\"${y}\" r=\"5\" fill=\"#0f0f23\" stroke=\"${color}\" stroke-width=\"2\"/>"
    ((i++)) || true
  done

  cat <<SVG
<svg width="100%" height="200" viewBox="0 0 500 200" preserveAspectRatio="xMidYMid meet">
  <!-- Grid Lines -->
  <line class="chart-grid" x1="50" y1="20" x2="480" y2="20"/>
  <line class="chart-grid" x1="50" y1="55" x2="480" y2="55"/>
  <line class="chart-grid" x1="50" y1="90" x2="480" y2="90"/>
  <line class="chart-grid" x1="50" y1="125" x2="480" y2="125"/>
  <line class="chart-grid" x1="50" y1="160" x2="480" y2="160"/>
  <!-- Axes -->
  <line class="chart-axis" x1="50" y1="20" x2="50" y2="160"/>
  <line class="chart-axis" x1="50" y1="160" x2="480" y2="160"/>
  <!-- Y-Axis Labels -->
  <text class="chart-label" x="45" y="24" text-anchor="end">100%</text>
  <text class="chart-label" x="45" y="59" text-anchor="end">75%</text>
  <text class="chart-label" x="45" y="94" text-anchor="end">50%</text>
  <text class="chart-label" x="45" y="129" text-anchor="end">25%</text>
  <text class="chart-label" x="45" y="164" text-anchor="end">0%</text>
  <!-- X-Axis Labels -->
  ${date_labels}
  <!-- Area Fill -->
  <polygon class="chart-area" fill="${color}" points="${area_points}"/>
  <!-- Data Line -->
  <polyline class="chart-line" stroke="${color}" points="${points}"/>
  <!-- Data Points -->
  ${circles}
</svg>
SVG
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
  local csv="$1" warn="$2" crit="$3"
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
# HTML Generation - TELKOM INDONESIA THEME
#############################################
render_html_header() {
cat <<'HTML'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8"/>
<meta name="viewport" content="width=device-width, initial-scale=1"/>
<title>PEM Capacity Planning - Telkom Indonesia</title>
<link href="https://fonts.googleapis.com/css2?family=Plus+Jakarta+Sans:wght@400;500;600;700;800&display=swap" rel="stylesheet">
<style>
  :root { 
    /* Telkom Indonesia Primary Colors */
    --telkom-red: #e11d48;
    --telkom-red-dark: #be123c;
    --telkom-red-light: #fb7185;
    --telkom-blue: #0ea5e9;
    --telkom-blue-dark: #0284c7;
    --telkom-yellow: #fbbf24;
    --telkom-gray: #64748b;
    
    /* Theme */
    --bg-gradient: linear-gradient(135deg, #0f0f23 0%, #1a1a2e 25%, #16213e 50%, #1a1a2e 75%, #0f0f23 100%);
    --glass-bg: rgba(255, 255, 255, 0.03);
    --glass-border: rgba(255, 255, 255, 0.08);
    --glass-highlight: rgba(255, 255, 255, 0.1);
    --card-shadow: 0 8px 32px rgba(225, 29, 72, 0.15);
    
    --text: #f8fafc;
    --text-muted: #94a3b8;
    --grid: rgba(148, 163, 184, 0.08);
    
    --ok: #22c55e;
    --ok-glow: rgba(34, 197, 94, 0.25);
    --warning: #fbbf24;
    --warning-glow: rgba(251, 191, 36, 0.25);
    --critical: #ef4444;
    --critical-glow: rgba(239, 68, 68, 0.25);
  }
  
  * { box-sizing: border-box; margin: 0; padding: 0; }
  
  body { 
    background: var(--bg-gradient);
    background-attachment: fixed;
    color: var(--text); 
    font-family: 'Plus Jakarta Sans', -apple-system, BlinkMacSystemFont, sans-serif;
    min-height: 100vh;
    padding: 30px;
    position: relative;
    overflow-x: hidden;
  }
  
  /* Animated background orbs */
  body::before, body::after {
    content: '';
    position: fixed;
    border-radius: 50%;
    filter: blur(100px);
    opacity: 0.4;
    z-index: -1;
    animation: float 20s ease-in-out infinite;
  }
  body::before {
    width: 600px;
    height: 600px;
    background: radial-gradient(circle, var(--telkom-red) 0%, transparent 70%);
    top: -200px;
    right: -200px;
  }
  body::after {
    width: 500px;
    height: 500px;
    background: radial-gradient(circle, var(--telkom-blue) 0%, transparent 70%);
    bottom: -150px;
    left: -150px;
    animation-delay: -10s;
  }
  
  @keyframes float {
    0%, 100% { transform: translate(0, 0) scale(1); }
    33% { transform: translate(30px, -30px) scale(1.05); }
    66% { transform: translate(-20px, 20px) scale(0.95); }
  }
  
  .container { max-width: 1600px; margin: 0 auto; position: relative; z-index: 1; }
  
  /* Glass Card Base */
  .glass-card {
    background: var(--glass-bg);
    backdrop-filter: blur(20px);
    -webkit-backdrop-filter: blur(20px);
    border: 1px solid var(--glass-border);
    border-radius: 24px;
    box-shadow: var(--card-shadow), inset 0 1px 0 var(--glass-highlight);
  }
  
  /* Header */
  .header { 
    text-align: center; 
    margin-bottom: 40px; 
    padding: 40px;
    position: relative;
    overflow: hidden;
  }
  .header::before {
    content: '';
    position: absolute;
    top: 0;
    left: 50%;
    transform: translateX(-50%);
    width: 200px;
    height: 4px;
    background: linear-gradient(90deg, transparent, var(--telkom-red), transparent);
    border-radius: 2px;
  }
  
  .logo-section {
    display: flex;
    align-items: center;
    justify-content: center;
    gap: 16px;
    margin-bottom: 16px;
  }
  .logo-icon {
    width: 56px;
    height: 56px;
    background: linear-gradient(135deg, var(--telkom-red), var(--telkom-red-dark));
    border-radius: 16px;
    display: flex;
    align-items: center;
    justify-content: center;
    font-size: 28px;
    box-shadow: 0 8px 24px rgba(225, 29, 72, 0.4);
  }
  
  h1 { 
    font-size: 2.8em; 
    font-weight: 800;
    background: linear-gradient(135deg, #ffffff 0%, var(--telkom-red-light) 50%, var(--telkom-red) 100%);
    -webkit-background-clip: text;
    -webkit-text-fill-color: transparent;
    background-clip: text;
    letter-spacing: -0.02em;
  }
  .subtitle { 
    color: var(--text-muted); 
    font-size: 1em; 
    margin-top: 8px;
    font-weight: 500;
  }
  
  /* Summary Cards */
  .summary-grid {
    display: grid;
    grid-template-columns: repeat(auto-fit, minmax(180px, 1fr));
    gap: 20px;
    margin-bottom: 40px;
  }
  .summary-card {
    padding: 24px;
    text-align: center;
    transition: all 0.4s cubic-bezier(0.4, 0, 0.2, 1);
    position: relative;
    overflow: hidden;
  }
  .summary-card::before {
    content: '';
    position: absolute;
    top: 0;
    left: 0;
    right: 0;
    height: 3px;
    background: var(--telkom-red);
    transform: scaleX(0);
    transition: transform 0.4s ease;
  }
  .summary-card:hover::before { transform: scaleX(1); }
  .summary-card:hover {
    transform: translateY(-8px);
    box-shadow: 0 20px 50px rgba(225, 29, 72, 0.25);
  }
  .summary-icon { font-size: 2em; margin-bottom: 12px; }
  .summary-value { 
    font-size: 2.8em; 
    font-weight: 800; 
    background: linear-gradient(135deg, #fff, var(--telkom-red-light));
    -webkit-background-clip: text;
    -webkit-text-fill-color: transparent;
    background-clip: text;
  }
  .summary-label { 
    color: var(--text-muted); 
    font-size: 0.8em; 
    text-transform: uppercase; 
    letter-spacing: 1.5px;
    font-weight: 600;
    margin-top: 8px;
  }
  
  /* Server Cards */
  .server { 
    padding: 32px; 
    margin-bottom: 32px;
    position: relative;
  }
  .server::before {
    content: '';
    position: absolute;
    left: 0;
    top: 32px;
    bottom: 32px;
    width: 4px;
    background: linear-gradient(to bottom, var(--telkom-red), var(--telkom-blue));
    border-radius: 2px;
  }
  
  .server-header {
    display: flex;
    align-items: center;
    gap: 16px;
    margin-bottom: 28px;
    padding-left: 16px;
  }
  .server-status {
    width: 14px;
    height: 14px;
    border-radius: 50%;
    position: relative;
  }
  .server-status::after {
    content: '';
    position: absolute;
    inset: -4px;
    border-radius: 50%;
    animation: pulse-ring 2s ease-out infinite;
  }
  .server-status.ok { background: var(--ok); }
  .server-status.ok::after { border: 2px solid var(--ok); }
  .server-status.warning { background: var(--warning); }
  .server-status.warning::after { border: 2px solid var(--warning); }
  .server-status.critical { background: var(--critical); }
  .server-status.critical::after { border: 2px solid var(--critical); }
  
  @keyframes pulse-ring {
    0% { transform: scale(1); opacity: 1; }
    100% { transform: scale(2); opacity: 0; }
  }
  
  .server-name { 
    font-size: 1.6em;
    font-weight: 700;
    letter-spacing: -0.01em;
  }
  
  /* Metrics Grid */
  .metrics-grid {
    display: grid;
    grid-template-columns: repeat(auto-fit, minmax(320px, 1fr));
    gap: 24px;
    margin-bottom: 24px;
  }
  
  .metric-card {
    background: rgba(15, 15, 35, 0.6);
    border-radius: 20px;
    padding: 24px;
    border: 1px solid var(--glass-border);
    position: relative;
    overflow: hidden;
  }
  .metric-card::before {
    content: '';
    position: absolute;
    top: 0;
    right: 0;
    width: 150px;
    height: 150px;
    background: radial-gradient(circle at top right, var(--telkom-red), transparent 70%);
    opacity: 0.1;
  }
  
  .metric-header {
    display: flex;
    justify-content: space-between;
    align-items: center;
    margin-bottom: 20px;
  }
  .metric-title { 
    font-weight: 700; 
    font-size: 1.1em;
    display: flex;
    align-items: center;
    gap: 10px;
  }
  .metric-badge {
    padding: 6px 14px;
    border-radius: 20px;
    font-size: 0.7em;
    font-weight: 700;
    letter-spacing: 0.5px;
    text-transform: uppercase;
  }
  .metric-badge.ok { background: var(--ok-glow); color: var(--ok); border: 1px solid var(--ok); }
  .metric-badge.warning { background: var(--warning-glow); color: var(--warning); border: 1px solid var(--warning); }
  .metric-badge.critical { background: var(--critical-glow); color: var(--critical); border: 1px solid var(--critical); }
  
  .metric-value { 
    font-size: 3.5em; 
    font-weight: 800; 
    line-height: 1;
    margin: 16px 0;
  }
  .metric-value.ok { color: var(--ok); text-shadow: 0 0 40px var(--ok-glow); }
  .metric-value.warning { color: var(--warning); text-shadow: 0 0 40px var(--warning-glow); }
  .metric-value.critical { color: var(--critical); text-shadow: 0 0 40px var(--critical-glow); }
  
  .metric-stats {
    display: flex;
    gap: 24px;
    margin-top: 20px;
    padding-top: 20px;
    border-top: 1px solid var(--grid);
  }
  .stat { flex: 1; }
  .stat-label { 
    font-size: 0.7em; 
    color: var(--text-muted); 
    text-transform: uppercase;
    letter-spacing: 1px;
    font-weight: 600;
  }
  .stat-value { 
    font-size: 1.2em; 
    font-weight: 700; 
    margin-top: 6px;
    color: var(--text);
  }
  
  /* Charts */
  .chart-container { 
    margin-top: 20px;
    padding: 20px;
    background: rgba(0,0,0,0.3);
    border-radius: 16px;
  }
  svg { max-width: 100%; height: auto; }
  .chart-grid { stroke: rgba(148, 163, 184, 0.15); stroke-width: 1; }
  .chart-axis { stroke: rgba(148, 163, 184, 0.4); stroke-width: 1; }
  .chart-label { fill: #94a3b8; font-size: 11px; font-family: 'Plus Jakarta Sans', sans-serif; }
  .chart-area { opacity: 0.15; }
  .chart-line { 
    fill: none; 
    stroke-width: 3;
    stroke-linecap: round;
    stroke-linejoin: round;
    filter: drop-shadow(0 0 6px currentColor);
  }
  .chart-dot { transition: r 0.2s; }
  .chart-dot:hover { r: 8; }
  
  /* Tables */
  table { width: 100%; border-collapse: collapse; font-size: 0.9em; }
  th, td { padding: 14px 16px; text-align: left; }
  th { 
    background: rgba(225, 29, 72, 0.1);
    color: var(--telkom-red-light);
    font-weight: 700;
    font-size: 0.75em;
    text-transform: uppercase;
    letter-spacing: 1px;
    border-bottom: 2px solid var(--telkom-red);
  }
  tr { 
    border-bottom: 1px solid var(--grid); 
    transition: all 0.2s;
  }
  tr:hover { background: rgba(225, 29, 72, 0.05); }
  .num { text-align: right; font-family: 'JetBrains Mono', 'Consolas', monospace; font-weight: 600; }
  
  /* Status colors */
  .status-ok { color: var(--ok); }
  .status-warning { color: var(--warning); font-weight: 700; }
  .status-critical { color: var(--critical); font-weight: 800; }
  .status-unknown { color: var(--text-muted); }
  
  /* Progress Bars */
  .progress-bar {
    height: 10px;
    background: rgba(255, 255, 255, 0.1);
    border-radius: 5px;
    overflow: hidden;
    margin-top: 8px;
  }
  .progress-fill {
    height: 100%;
    border-radius: 5px;
    transition: width 0.5s cubic-bezier(0.4, 0, 0.2, 1);
    position: relative;
    overflow: hidden;
  }
  .progress-fill::after {
    content: '';
    position: absolute;
    inset: 0;
    background: linear-gradient(90deg, transparent, rgba(255,255,255,0.3), transparent);
    animation: shimmer 2s infinite;
  }
  @keyframes shimmer {
    0% { transform: translateX(-100%); }
    100% { transform: translateX(100%); }
  }
  .progress-fill.ok { background: linear-gradient(90deg, #16a34a, #22c55e, #4ade80); }
  .progress-fill.warning { background: linear-gradient(90deg, #d97706, #f59e0b, #fbbf24); }
  .progress-fill.critical { background: linear-gradient(90deg, #dc2626, #ef4444, #f87171); }
  
  /* Scroll table */
  .table-scroll { 
    max-height: 220px; 
    overflow-y: auto; 
    border-radius: 12px;
    border: 1px solid var(--grid);
    margin-top: 16px;
  }
  .table-scroll::-webkit-scrollbar { width: 6px; }
  .table-scroll::-webkit-scrollbar-track { background: transparent; }
  .table-scroll::-webkit-scrollbar-thumb { 
    background: var(--telkom-red); 
    border-radius: 3px;
  }
  
  /* Disk Section */
  .disk-section {
    margin-top: 24px;
    background: rgba(15, 15, 35, 0.6);
    border-radius: 20px;
    padding: 24px;
    border: 1px solid var(--glass-border);
  }
  .disk-header {
    display: flex;
    align-items: center;
    gap: 12px;
    margin-bottom: 20px;
    font-size: 1.1em;
    font-weight: 700;
  }
  
  /* Footer */
  .footer {
    text-align: center;
    padding: 30px;
    color: var(--text-muted);
    font-size: 0.85em;
  }
  .footer-logo {
    display: inline-flex;
    align-items: center;
    gap: 8px;
    margin-bottom: 8px;
    font-weight: 700;
    color: var(--telkom-red-light);
  }
  
  /* Responsive */
  @media (max-width: 768px) {
    body { padding: 16px; }
    h1 { font-size: 1.8em; }
    .metric-value { font-size: 2.5em; }
    .metrics-grid { grid-template-columns: 1fr; }
    .summary-grid { grid-template-columns: repeat(2, 1fr); }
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
<div class="server glass-card">
  <div class="server-header">
    <span class="server-status ${server_status}"></span>
    <span class="server-name">${agent_name}</span>
  </div>
  
  <div class="metrics-grid">
    <div class="metric-card">
      <div class="metric-header">
        <span class="metric-title">🖥️ CPU Load</span>
        <span class="metric-badge ${cpu_status}">${cpu_status}</span>
      </div>
      <div class="metric-value ${cpu_status}">${cpu_avg}%</div>
      <div class="metric-stats">
        <div class="stat">
          <div class="stat-label">Peak Usage</div>
          <div class="stat-value">${cpu_max}%</div>
        </div>
        <div class="stat">
          <div class="stat-label">7-Day Trend</div>
          <div class="stat-value">$(trend_icon "$cpu_trend")</div>
        </div>
      </div>
      <div class="chart-container">
$(generate_chart_svg "$cpu_csv" "#e11d48" "CPU")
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
        <span class="metric-title">💾 Memory</span>
        <span class="metric-badge ${mem_status}">${mem_status}</span>
      </div>
      <div class="metric-value ${mem_status}">${mem_avg}%</div>
      <div class="metric-stats">
        <div class="stat">
          <div class="stat-label">Peak Usage</div>
          <div class="stat-value">${mem_max}%</div>
        </div>
        <div class="stat">
          <div class="stat-label">7-Day Trend</div>
          <div class="stat-value">$(trend_icon "$mem_trend")</div>
        </div>
      </div>
      <div class="chart-container">
$(generate_chart_svg "$mem_csv" "#0ea5e9" "Memory")
      </div>
      <div class="table-scroll">
        <table>
          <thead><tr><th>Date</th><th class="num">Avg %</th></tr></thead>
          <tbody>$(table_rows_from_csv "$mem_csv" "$MEM_WARN_THRESHOLD" "$MEM_CRIT_THRESHOLD")</tbody>
        </table>
      </div>
    </div>
  </div>

  <div class="disk-section">
    <div class="disk-header">💿 Disk Storage</div>
    <table>
      <thead>
        <tr><th>Mount Point</th><th class="num">Capacity</th><th class="num">Used</th><th class="num">%</th><th style="width:220px">Utilization</th></tr>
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
      <td><code>${mnt}</code></td>
      <td class="num">${tot} GB</td>
      <td class="num">${used} GB</td>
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
  
  cat <<HEADER
<div class="header glass-card">
  <div class="logo-section">
    <div class="logo-icon">📊</div>
    <div>
      <h1>Capacity Planning</h1>
      <p class="subtitle">Database Infrastructure Monitoring Dashboard</p>
    </div>
  </div>
  <p class="subtitle" style="margin-top: 16px;">Report Period: Last ${DAYS} Days • Generated: $(date '+%Y-%m-%d %H:%M:%S %Z')</p>
</div>

<div class="summary-grid">
  <div class="summary-card glass-card">
    <div class="summary-icon">📅</div>
    <div class="summary-value">${DAYS}</div>
    <div class="summary-label">Days Analyzed</div>
  </div>
  <div class="summary-card glass-card">
    <div class="summary-icon">🖥️</div>
    <div class="summary-value">${#AGENT_FILTERS[@]}</div>
    <div class="summary-label">Servers Monitored</div>
  </div>
  <div class="summary-card glass-card">
    <div class="summary-icon">⏱️</div>
    <div class="summary-value">$(date '+%H:%M')</div>
    <div class="summary-label">Last Update</div>
  </div>
  <div class="summary-card glass-card">
    <div class="summary-icon">🔄</div>
    <div class="summary-value">Live</div>
    <div class="summary-label">Status</div>
  </div>
</div>
HEADER
  
  while IFS=, read -r id desc; do
    [[ -z "$id" ]] && continue
    render_server_section "$id" "$desc"
  done < <( $PSQL -c "$(sql_resolve_agents)" )

  cat <<FOOTER
<div class="footer">
  <div class="footer-logo">
    <span>🔴</span> Powered by PEM Capacity Planning v4.0
  </div>
  <p>Telkom Indonesia Theme • Data stored in ${DATA_DIR}</p>
</div>
</div>
</body>
</html>
FOOTER
} > "$OUTFILE"

echo "✅ Report generated: $OUTFILE"
echo "📂 Raw data saved in: $DATA_DIR"
echo "🎨 Theme: Telkom Indonesia Glassmorphism"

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
echo "Telkom Indonesia"
) | mailx -s "$SUBJECT" -a "$OUTFILE" -r "$FROM_EMAIL" "$TO_EMAIL"

echo "📧 Email sent to: $TO_EMAIL"
