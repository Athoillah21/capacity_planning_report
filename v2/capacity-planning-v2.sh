#!/usr/bin/env bash
# generate_pem_capacity_full.sh
# Logic: Fixed 7-day X-axis, Matches User SQL Logic, SAVES DATA (No Delete)
set -euo pipefail

#############################################
# CONFIG
#############################################
PEM_PGHOST="127.0.0.1"
PEM_PGPORT="5444"
PEM_PGDATABASE="pem"
PEM_PGUSER="pemreport"
PEM_PGPASSWORD="${PEM_PGPASSWORD:-}"

# Define DATE for filename (YYYYMMDD format)
DATE=$(date +%Y%m%d)

# Absolute Paths for output (Pre-existing directories)
REPORT_DIR="/home/postgre/script/test_email/capacity_planning/report"
OUTFILE="${REPORT_DIR}/capacity_report_7days_${DATE}.html"

# Directory to store raw CSV data
DATA_DIR="/home/postgre/script/test_email/capacity_planning/data"

DAYS=7
MAX_SERVERS=4

# Hardcoded X positions for exactly 7 days
# 60, 240, 420, 600, 780, 960, 1140
declare -a XPOS=(60 240 420 600 780 960 1140)

# Agents Filters (Using SQL LIKE wildcards)
# Updated to match your example
declare -a AGENT_FILTERS=(
  "%gitlabeepdb1%"
  "%pgsqlbsdpdb1%"
  "%pgsqlbsdpdb2%"
)

# Table Mappings
CPU_TABLE="pemhistory.cpu_usage"
MEM_TABLE="pemhistory.memory_usage"
FS_TABLE="pemdata.disk_space"
MOUNT_LIKE="%/data/%"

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
    *) echo "Unknown option: $1"; exit 1;;
  esac
done

#############################################
# Dependencies & Setup
#############################################
export PGPASSWORD="${PEM_PGPASSWORD}"
# -w prevents hanging on password prompt
PSQL="psql -h ${PEM_PGHOST} -p ${PEM_PGPORT} -U ${PEM_PGUSER} -d ${PEM_PGDATABASE} -v ON_ERROR_STOP=1 -w -q -t -A -F,"

command -v psql >/dev/null || { echo "psql missing"; exit 1; }

# Generate Date Labels (Last 7 days)
declare -a DATES=()
for ((i=DAYS-1; i>=0; i--)); do
  DATES+=( "$(date -d "$i days ago" +%F)" )
done

#############################################
# SQL Helpers
#############################################

# Helper to ensure empty days show as gaps instead of missing data
sql_date_series() {
  cat <<SQL
  SELECT gs::date AS day
  FROM generate_series(current_date - INTERVAL '${DAYS-1} days',
                       current_date,
                       INTERVAL '1 day') AS gs
SQL
}

# 1. Resolve Agent IDs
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

# 2. Daily CPU Usage
# Matches logic: AVG(load_percentage) grouped by day
sql_daily_cpu_for_agent() {
  local agent_id="$1"
  cat <<SQL
  WITH d AS ( $(sql_date_series) ),
  a AS (
    SELECT date_trunc('day', recorded_time)::date AS day,
           AVG(load_percentage)::numeric(10,2) AS avg_pct
    FROM ${CPU_TABLE}
    WHERE agent_id = ${agent_id}
      AND recorded_time >= current_date - interval '${DAYS} days'
    GROUP BY 1
  )
  SELECT d.day, COALESCE(a.avg_pct, NULL) AS avg_pct
  FROM d LEFT JOIN a USING (day) ORDER BY d.day;
SQL
}

# 3. Daily Memory Usage
# Matches logic: (Total - Free) / Total * 100
sql_daily_mem_for_agent() {
  local agent_id="$1"
  cat <<SQL
  WITH d AS ( $(sql_date_series) ),
  a AS (
    SELECT date_trunc('day', recorded_time)::date AS day,
           ROUND(AVG(
             100.0 * (COALESCE(total_ram_memory_mb, 0) - COALESCE(free_ram_memory_mb, 0))
             / NULLIF(COALESCE(total_ram_memory_mb, 0), 0)
           )::numeric, 2) AS avg_pct
    FROM ${MEM_TABLE}
    WHERE agent_id = ${agent_id}
      AND recorded_time >= current_date - interval '${DAYS} days'
    GROUP BY 1
  )
  SELECT d.day, COALESCE(a.avg_pct, NULL) AS avg_pct
  FROM d LEFT JOIN a USING (day) ORDER BY d.day;
SQL
}

# 4. Current Mountpoint Data
# Matches logic: DISTINCT ON (mount_point) ... ORDER BY recorded_time DESC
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
  awk -v val="$1" 'BEGIN{ if(val=="") val=0; printf "%.2f", 220 - (val/100.0)*180.0}' 
}

build_points_from_csv() {
  local csv="$1"
  local pts=""
  local i=0
  
  mapfile -t lines < "$csv"
  for line in "${lines[@]}"; do
    IFS=, read -r day val <<< "$line"
    if [[ -z "$val" || "$val" == "NULL" ]]; then val="0"; fi
    
    local x="${XPOS[$i]}"
    local y; y="$(y_from_pct "$val")"
    if [[ -n "$x" ]]; then pts+="${x},${y} "; fi
    ((i++))
  done
  echo "${pts% }"
}

weekly_avg_from_csv() {
  local csv="$1"
  awk -F, 'NF==2 && $2!="NULL" {s+=$2; n++} END {if(n>0) printf "%.2f", s/n; else print "0.00"}' "$csv"
}

table_rows_from_csv() {
  local csv="$1"
  while IFS=, read -r day val; do
    if [[ -z "$val" || "$val" == "NULL" ]]; then
       printf "<tr><td>%s</td><td class=\"num\">&mdash;</td></tr>\n" "$day"
    else
       printf "<tr><td>%s</td><td class=\"num\">%.2f</td></tr>\n" "$day" "$val"
    fi
  done < "$csv"
}

build_xlabels() {
  local lbls=""
  for i in "${!DATES[@]}"; do
    [[ -z "${XPOS[$i]}" ]] && continue
    lbls+="<text x=\"${XPOS[$i]}\" y=\"255\" text-anchor=\"middle\">${DATES[$i]}</text>\n"
  done
  echo -e "$lbls"
}

#############################################
# HTML Generation
#############################################
render_html_header() {
cat <<'HTML'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8"/>
<meta name="viewport" content="width=device-width, initial-scale=1"/>
<title>PEM Capacity Planning</title>
<style>
  :root { 
    --bg:#f7fbff; --primary:#336791; --text:#222; --grid:#d6e4f3; --card-bg:#ffffff;
  }
  body { margin:20px; background:var(--bg); color:var(--text); font-family:"Segoe UI", Arial, sans-serif; }
  h1, h2, h3 { color:var(--primary); }
  h1 { text-align:center; margin-bottom:5px; }
  p.stamp { text-align:center; color:#666; font-size:0.9em; margin-top:0; margin-bottom:30px; }
  .server { 
    background:var(--card-bg); padding:20px; margin-bottom:30px; 
    border-radius:8px; box-shadow:0 2px 5px rgba(0,0,0,0.08); border: 1px solid #e1e4e8;
  }
  .server h2 { margin-top:0; border-bottom:1px solid var(--grid); padding-bottom:10px; }
  .row { display:flex; flex-wrap:wrap; gap:20px; margin-bottom:20px; }
  .panel { flex:1 1 500px; min-width: 300px; }
  .panel h3 { margin-top:0; font-size:1.1em; }
  table { width:100%; border-collapse:collapse; font-size:0.9em; }
  th, td { border:1px solid var(--grid); padding:8px; }
  th { background:#e9f2fb; text-align:left; color:var(--primary); font-weight:600; }
  .num { text-align:right; font-family: "Consolas", monospace; }
  .table-scroll { height:150px; overflow-y:auto; margin-top:10px; border:1px solid var(--grid); }
  .table-scroll table { border:none; }
  .table-scroll th { position:sticky; top:0; }
</style>
</head>
<body>
HTML
}

render_server_section() {
  local agent_id="$1"
  local agent_name="$2"

  # DATA SAVING LOGIC: Save to specific named files in DATA_DIR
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
  local cpu_avg_y; cpu_avg_y="$(y_from_pct "$cpu_avg")"
  local mem_avg_y; mem_avg_y="$(y_from_pct "$mem_avg")"
  local xlabels; xlabels="$(build_xlabels)"

  local grad_cpu="grad_${agent_id}_CPU"
  local grad_mem="grad_${agent_id}_MEM"

  generate_svg() {
      cat <<SVG
      <div class="panel">
         <h3>$1</h3>
         <svg width="100%" height="280" viewBox="0 0 1200 280">
            <defs>
               <linearGradient id="$2" x1="0" y1="0" x2="0" y2="1">
                  <stop offset="0%" stop-color="#eaf3fb"/><stop offset="100%" stop-color="#ffffff"/>
               </linearGradient>
            </defs>
            <rect x="40" y="40" width="1120" height="180" fill="url(#$2)"/>
            <g stroke="#e5eef7" stroke-width="1">
                <line x1="40" y1="40" x2="1160" y2="40"/>
                <line x1="40" y1="85" x2="1160" y2="85"/>
                <line x1="40" y1="130" x2="1160" y2="130"/>
                <line x1="40" y1="175" x2="1160" y2="175"/>
            </g>
            <g font-size="12" fill="#4b6f91" text-anchor="end">
                <text x="36" y="44">100%</text><text x="36" y="134">50%</text><text x="36" y="220">0%</text>
            </g>
            <g font-size="12" fill="#4b6f91" text-anchor="middle">${xlabels}</g>
            <line x1="40" y1="220" x2="1160" y2="220" stroke="#99b4d1"/>
            <line x1="40" y1="40" x2="40" y2="220" stroke="#99b4d1"/>
            <polyline fill="none" stroke="$6" stroke-width="3" points="$3"/>
            <line x1="40" y1="$4" x2="1160" y2="$4" stroke="$6" stroke-width="2" stroke-dasharray="8,6"/>
            <text x="1155" y="$4" dy="-5" text-anchor="end" fill="$6" font-size="12">Avg: $5%</text>
         </svg>
         <div class="table-scroll">
           <table><thead><tr><th>Date</th><th class="num">Val (%)</th></tr></thead>
           <tbody>$(table_rows_from_csv "$7")</tbody></table>
         </div>
      </div>
SVG
  }

  echo "<div class=\"server\"><h2>Server: ${agent_name}</h2><div class=\"row\">"
  generate_svg "CPU Load" "$grad_cpu" "$cpu_points" "$cpu_avg_y" "$cpu_avg" "#336791" "$cpu_csv"
  generate_svg "Memory Usage" "$grad_mem" "$mem_points" "$mem_avg_y" "$mem_avg" "#2b5d8f" "$mem_csv"
  echo "</div>"

  echo "<h3>Mountpoints</h3><table><thead><tr><th>Mount</th><th class=\"num\">Size(GB)</th><th class=\"num\">Used(GB)</th><th class=\"num\">Used(%)</th></tr></thead><tbody>"
  
  local fs_data_found=false
  while IFS=, read -r mnt tot used pct; do
      fs_data_found=true
      echo "<tr><td>$mnt</td><td class=\"num\">$tot</td><td class=\"num\">$used</td><td class=\"num\">$pct</td></tr>"
  done < "$fs_csv"
  
  if [ "$fs_data_found" = false ]; then
      echo "<tr><td colspan=\"4\" style=\"text-align:center; color:#777;\">No filesystem data found matching '${MOUNT_LIKE}'</td></tr>"
  fi
  echo "</tbody></table></div>"

  # NOTE: No 'rm' here. Files persist in $DATA_DIR.
}

#############################################
# Main Execution
#############################################
{
  render_html_header
  echo "<h1>Capacity Report (Last ${DAYS} Days)</h1>"
  echo "<p class=\"stamp\">Generated: $(date '+%Y-%m-%d %H:%M')</p>"
  
  while IFS=, read -r id desc; do
    [[ -z "$id" ]] && continue
    render_server_section "$id" "$desc"
  done < <( $PSQL -c "$(sql_resolve_agents)" )

  echo "</body></html>"
} > "$OUTFILE"

echo "✅ Report generated: $OUTFILE"
echo "📂 Raw data saved in: $DATA_DIR"