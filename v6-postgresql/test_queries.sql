-- ============================================
-- Capacity Planning v6 - Test Queries for pgAdmin
-- ============================================
-- These queries are extracted from capacity-planning-v6-postgresql.sh
-- for manual testing in pgAdmin.
-- Replace variables with actual values before running.
-- ============================================


-- ============================================
-- 1. RESOLVE AGENTS
-- ============================================
-- Purpose: Find agent IDs and descriptions matching the filter patterns
-- Used to: Get list of servers to generate reports for

SELECT DISTINCT id, description 
FROM pem.agent 
WHERE description LIKE ANY (ARRAY[
    '%jabotabekjbrpdb1%',
    '%itjaboslspdb1%'
])
ORDER BY id 
LIMIT 10;


-- ============================================
-- 2. DATE SERIES (Last 7 Days)
-- ============================================
-- Purpose: Generate a series of dates for the reporting period
-- Used to: Create X-axis labels and ensure all days have data

SELECT gs::date AS day 
FROM generate_series(
    current_date - INTERVAL '6 days', 
    current_date, 
    INTERVAL '1 day'
) AS gs;


-- ============================================
-- 3. DAILY CPU USAGE FOR AGENT
-- ============================================
-- Purpose: Get average and max CPU usage per day for a specific agent
-- Replace: ${agent_id} with actual agent ID (e.g., 42)

-- Example: agent_id = 42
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
        MAX(load_percentage)::numeric(10,2) AS max_pct
    FROM pemhistory.cpu_usage 
    WHERE agent_id = 42  -- << REPLACE WITH YOUR AGENT ID
      AND recorded_time >= current_date - INTERVAL '7 days' 
    GROUP BY 1
)
SELECT 
    d.day, 
    COALESCE(a.avg_pct, NULL) AS avg_pct, 
    COALESCE(a.max_pct, NULL) AS max_pct 
FROM d 
LEFT JOIN a USING (day) 
ORDER BY d.day;


-- ============================================
-- 4. DAILY MEMORY USAGE FOR AGENT
-- ============================================
-- Purpose: Get average and max memory usage percentage per day
-- Replace: ${agent_id} with actual agent ID (e.g., 42)
-- Formula: (total_ram - free_ram) / total_ram * 100

-- Example: agent_id = 42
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
        ROUND(
            AVG(100.0 * (
                COALESCE(total_ram_memory_mb, 0) - COALESCE(free_ram_memory_mb, 0)
            ) / NULLIF(COALESCE(total_ram_memory_mb, 0), 0))::numeric, 
            2
        ) AS avg_pct,
        ROUND(
            MAX(100.0 * (
                COALESCE(total_ram_memory_mb, 0) - COALESCE(free_ram_memory_mb, 0)
            ) / NULLIF(COALESCE(total_ram_memory_mb, 0), 0))::numeric, 
            2
        ) AS max_pct
    FROM pemhistory.memory_usage 
    WHERE agent_id = 42  -- << REPLACE WITH YOUR AGENT ID
      AND recorded_time >= current_date - INTERVAL '7 days' 
    GROUP BY 1
)
SELECT 
    d.day, 
    COALESCE(a.avg_pct, NULL) AS avg_pct, 
    COALESCE(a.max_pct, NULL) AS max_pct 
FROM d 
LEFT JOIN a USING (day) 
ORDER BY d.day;


-- ============================================
-- 5. LATEST DISK SPACE / MOUNTPOINTS FOR AGENT
-- ============================================
-- Purpose: Get current disk usage for specific mount points
-- Replace: ${agent_id} with actual agent ID (e.g., 42)
-- Replace: mount pattern if needed (default: %/data/%)

-- Example: agent_id = 42, mount pattern = %/data/%
SELECT 
    mount_point, 
    ROUND(size_mb / 1024.0, 2) AS size_gb, 
    ROUND(space_used_mb / 1024.0, 2) AS used_gb,
    CASE 
        WHEN size_mb > 0 
        THEN ROUND((space_used_mb::numeric / size_mb) * 100, 2) 
        ELSE NULL 
    END AS usage_pct
FROM (
    SELECT DISTINCT ON (mount_point) 
        mount_point, 
        size_mb, 
        space_used_mb 
    FROM pemdata.disk_space
    WHERE agent_id = 42  -- << REPLACE WITH YOUR AGENT ID
      AND mount_point LIKE '%/data/%'  -- << REPLACE WITH YOUR MOUNT PATTERN
    ORDER BY mount_point, recorded_time DESC
) s 
ORDER BY mount_point;


-- ============================================
-- 6. ALL MOUNT POINTS FOR AGENT (No Filter)
-- ============================================
-- Purpose: View all available mount points for an agent
-- Useful for: Discovering what mount patterns to use

SELECT DISTINCT ON (mount_point) 
    mount_point, 
    ROUND(size_mb / 1024.0, 2) AS size_gb,
    ROUND(space_used_mb / 1024.0, 2) AS used_gb,
    ROUND((space_used_mb::numeric / NULLIF(size_mb, 0)) * 100, 2) AS usage_pct,
    recorded_time
FROM pemdata.disk_space
WHERE agent_id = 42  -- << REPLACE WITH YOUR AGENT ID
ORDER BY mount_point, recorded_time DESC;


-- ============================================
-- 7. LIST ALL AGENTS
-- ============================================
-- Purpose: View all available agents in PEM
-- Useful for: Finding agent IDs and patterns to filter

SELECT id, description, active, version
FROM pem.agent
ORDER BY description;


-- ============================================
-- 8. CPU USAGE RAW DATA (Last 24 Hours)
-- ============================================
-- Purpose: View raw CPU data for debugging
-- Replace: ${agent_id} with actual agent ID

SELECT 
    recorded_time,
    load_percentage
FROM pemhistory.cpu_usage
WHERE agent_id = 42  -- << REPLACE WITH YOUR AGENT ID
  AND recorded_time >= current_date - INTERVAL '1 day'
ORDER BY recorded_time DESC
LIMIT 100;


-- ============================================
-- 9. MEMORY USAGE RAW DATA (Last 24 Hours)
-- ============================================
-- Purpose: View raw memory data for debugging
-- Replace: ${agent_id} with actual agent ID

SELECT 
    recorded_time,
    total_ram_memory_mb,
    free_ram_memory_mb,
    ROUND(100.0 * (total_ram_memory_mb - free_ram_memory_mb) / 
          NULLIF(total_ram_memory_mb, 0), 2) AS usage_pct
FROM pemhistory.memory_usage
WHERE agent_id = 42  -- << REPLACE WITH YOUR AGENT ID
  AND recorded_time >= current_date - INTERVAL '1 day'
ORDER BY recorded_time DESC
LIMIT 100;


-- ============================================
-- 10. TABLE STRUCTURE CHECK
-- ============================================
-- Purpose: Verify table and column names exist

-- Check CPU table columns
SELECT column_name, data_type 
FROM information_schema.columns 
WHERE table_schema = 'pemhistory' 
  AND table_name = 'cpu_usage';

-- Check Memory table columns
SELECT column_name, data_type 
FROM information_schema.columns 
WHERE table_schema = 'pemhistory' 
  AND table_name = 'memory_usage';

-- Check Disk table columns
SELECT column_name, data_type 
FROM information_schema.columns 
WHERE table_schema = 'pemdata' 
  AND table_name = 'disk_space';
