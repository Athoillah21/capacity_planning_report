# Capacity Planning Scripts

PostgreSQL Enterprise Manager (PEM) capacity planning report generators with modern HTML output.

## Folder Structure

```
capacity-planning/
├── v2/                        # Original version
│   └── capacity-planning-v2.sh
├── v3/                        # Enhanced dark theme
│   └── capacity-planning-v3.sh
├── v4-telkom/                 # Telkom Indonesia branding
│   ├── capacity-planning-v4-telkom.sh
│   └── test_queries.sql
├── v5-elegant/                # Clean light theme
│   └── capacity-planning-v5-elegant.sh
├── v5-telkom-modern/          # Telkom theme refined
│   ├── capacity-planning-v5-telkom-modern.sh
│   └── sample_modern_preview.html
├── v6-postgresql/             # PostgreSQL theme with toggle
│   ├── capacity-planning-v6-postgresql.sh
│   └── sample_postgresql_preview.html
└── samples/                   # Preview HTML samples
    ├── sample_output_preview.html
    └── sample_telkom_theme.html
```

## Version Comparison

| Feature | v2 | v3 | v4-Telkom | v5-Modern | v6-PostgreSQL |
|---------|----|----|-----------|-----------|---------------|
| Theme | Light | Dark | Telkom Red/Blue | Telkom (no emoji) | PostgreSQL Blue |
| Light/Dark Toggle | - | - | - | - | ✓ |
| Trend Analysis | - | ✓ | ✓ | ✓ | ✓ |
| Status Alerts | - | ✓ | ✓ | ✓ | ✓ |
| Chart Axis Labels | - | - | ✓ | ✓ | ✓ |
| Gradient Charts | - | - | ✓ | ✓ | ✓ |
| Expandable Tables | - | - | - | - | ✓ |
| Animated Orbs | - | - | ✓ | ✓ | ✓ |
| Shimmer Bars | - | - | ✓ | ✓ | ✓ |
| Email Sending | - | - | ✓ | ✓ | ✓ |

## Recommended Version

**v6-postgresql** - Latest version with:
- PostgreSQL themed colors (blue)
- Light/Dark theme toggle
- Expandable data tables (chart always visible)
- No `bc` dependency (uses `awk`)
- Modern minimalist design

## Usage

```bash
# Run the script
cd v6-postgresql
./capacity-planning-v6-postgresql.sh

# With options
./capacity-planning-v6-postgresql.sh --pg-host 192.168.1.10 --days 14

# Available options
./capacity-planning-v6-postgresql.sh --help
```

## Configuration

Edit the script to set thresholds:

```bash
CPU_WARN_THRESHOLD=70
CPU_CRIT_THRESHOLD=85
MEM_WARN_THRESHOLD=75
MEM_CRIT_THRESHOLD=90
DISK_WARN_THRESHOLD=75
DISK_CRIT_THRESHOLD=90
```

## Dependencies

- `psql` - PostgreSQL client
- `awk` - Text processing (available on all Linux)
- `mailx` - Email sending (optional)

## Sample Outputs

Open HTML files in each version folder or `samples/` to preview designs.
