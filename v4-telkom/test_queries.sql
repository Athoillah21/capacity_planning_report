-- ============================================================
-- PEM Capacity Planning - Raw SQL Queries for Testing
-- Test these in pgAdmin before running the full script
-- ============================================================

-- ============================================================
-- 1. RESOLVE AGENTS
-- Gets the list of monitored servers/agents
-- Modify the LIKE patterns to match your server names
-- ============================================================

SELECT DISTINCT id, description
FROM pem.agent
WHERE description LIKE ANY (ARRAY[
    '%gitlabeepdb1%',
    '%pgsqlbsdpdb1%',
    '%pgsqlbsdpdb2%'
])
ORDER BY id
LIMIT 10;


-- ============================================================
-- 2. DATE SERIES (Helper for generating 7 days)
-- This generates a series of dates from 6 days ago to today
-- ============================================================

SELECT gs::date AS day
FROM generate_series(
    current_date - INTERVAL '6 days',
    current_date,
    INTERVAL '1 day'
) AS gs;


-- ============================================================
-- 3. DAILY CPU USAGE FOR A SPECIFIC AGENT
-- Replace <AGENT_ID> with actual agent ID from query #1
-- Shows average, max, min CPU load per day for last 7 days
-- ============================================================

WITH d AS (
    SELECT gs::date AS day
    FROM generate_series(
        current_date - INTERVAL '6 days',
        current_date,
        INTERVAL '1 day'
    ) AS gs
),
a AS (
    SELECT 
        date_trunc('day', recorded_time)::date AS day,
        AVG(load_percentage)::numeric(10,2) AS avg_pct,
        MAX(load_percentage)::numeric(10,2) AS max_pct,
        MIN(load_percentage)::numeric(10,2) AS min_pct
    FROM pemhistory.cpu_usage
    WHERE agent_id = <AGENT_ID>  -- << REPLACE WITH ACTUAL AGENT ID
      AND recorded_time >= current_date - interval '7 days'
    GROUP BY 1
)
SELECT 
    d.day, 
    COALESCE(a.avg_pct, NULL) AS avg_pct,
    COALESCE(a.max_pct, NULL) AS max_pct,
    COALESCE(a.min_pct, NULL) AS min_pct
FROM d 
LEFT JOIN a USING (day) 
ORDER BY d.day;


-- ============================================================
-- 4. DAILY MEMORY USAGE FOR A SPECIFIC AGENT
-- Replace <AGENT_ID> with actual agent ID from query #1
-- Calculates memory usage as: (Total - Free) / Total * 100
-- ============================================================

WITH d AS (
    SELECT gs::date AS day
    FROM generate_series(
        current_date - INTERVAL '6 days',
        current_date,
        INTERVAL '1 day'
    ) AS gs
),
a AS (
    SELECT 
        date_trunc('day', recorded_time)::date AS day,
        ROUND(AVG(
            100.0 * (COALESCE(total_ram_memory_mb, 0) - COALESCE(free_ram_memory_mb, 0))
            / NULLIF(COALESCE(total_ram_memory_mb, 0), 0)
        )::numeric, 2) AS avg_pct,
        ROUND(MAX(
            100.0 * (COALESCE(total_ram_memory_mb, 0) - COALESCE(free_ram_memory_mb, 0))
            / NULLIF(COALESCE(total_ram_memory_mb, 0), 0)
        )::numeric, 2) AS max_pct
    FROM pemhistory.memory_usage
    WHERE agent_id = <AGENT_ID>  -- << REPLACE WITH ACTUAL AGENT ID
      AND recorded_time >= current_date - interval '7 days'
    GROUP BY 1
)
SELECT 
    d.day, 
    COALESCE(a.avg_pct, NULL) AS avg_pct,
    COALESCE(a.max_pct, NULL) AS max_pct
FROM d 
LEFT JOIN a USING (day) 
ORDER BY d.day;


-- ============================================================
-- 5. LATEST MOUNTPOINT/DISK SPACE FOR A SPECIFIC AGENT
-- Replace <AGENT_ID> with actual agent ID from query #1
-- Replace mount_point pattern if needed (default: %/data/%)
-- ============================================================

SELECT 
    mount_point,
    ROUND(size_mb/1024.0, 2) AS total_gb,
    ROUND(space_used_mb/1024.0, 2) AS used_gb,
    CASE 
        WHEN size_mb > 0 THEN ROUND((space_used_mb::numeric/size_mb)*100, 2)
        ELSE NULL 
    END AS used_pct
FROM (
    SELECT DISTINCT ON (mount_point)
        mount_point, 
        size_mb, 
        space_used_mb, 
        recorded_time
    FROM pemdata.disk_space
    WHERE agent_id = <AGENT_ID>  -- << REPLACE WITH ACTUAL AGENT ID
      AND mount_point LIKE '%/data/%'  -- << MODIFY PATTERN AS NEEDED
    ORDER BY mount_point, recorded_time DESC
) s
ORDER BY mount_point;


-- ============================================================
-- QUICK TEST QUERIES
-- Run these first to verify tables exist and have data
-- ============================================================

-- Check if tables exist and row counts
SELECT 'pem.agent' AS table_name, COUNT(*) AS row_count FROM pem.agent
UNION ALL
SELECT 'pemhistory.cpu_usage', COUNT(*) FROM pemhistory.cpu_usage
UNION ALL
SELECT 'pemhistory.memory_usage', COUNT(*) FROM pemhistory.memory_usage
UNION ALL
SELECT 'pemdata.disk_space', COUNT(*) FROM pemdata.disk_space;

-- Check recent data availability (last 7 days)
SELECT 
    'cpu_usage' AS metric,
    MIN(recorded_time) AS oldest,
    MAX(recorded_time) AS newest,
    COUNT(*) AS records
FROM pemhistory.cpu_usage
WHERE recorded_time >= current_date - interval '7 days'
UNION ALL
SELECT 
    'memory_usage',
    MIN(recorded_time),
    MAX(recorded_time),
    COUNT(*)
FROM pemhistory.memory_usage
WHERE recorded_time >= current_date - interval '7 days';

-- List all agents
SELECT id, description, active 
FROM pem.agent 
ORDER BY id;

-- List all unique mount points for an agent
SELECT DISTINCT mount_point 
FROM pemdata.disk_space 
WHERE agent_id = <AGENT_ID>  -- << REPLACE WITH ACTUAL AGENT ID
ORDER BY mount_point;
