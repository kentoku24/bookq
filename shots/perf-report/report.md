# bookq iOS tile UX performance

| metric | n | p50 | p90/value | source |
|---|---:|---:|---:|---|
| `initialGrid.duration_ms` | 4 | 900.3 | 1751.7 | in-app-jsonl |
| `drilldown.duration_ms` | 3 | 22.3 | 25.7 | xctest-signpost |
| `readerOpen.duration_ms` | 5 | 27.3 | 36.5 | xctest-signpost |
| `coverLoad.duration_ms` | 60 | 2.0 | 7.1 | in-app-jsonl |
| `pageTurn.duration_ms` | 16 | 295.8 | 299.2 | in-app-jsonl |
| `scroll.hitchTimeRatio` | 1 | 1.40% | 1.40% | in-app-jsonl |
| `scroll.p90FrameMs` | 1 | 16.7 | 16.7 | in-app-jsonl |

## Baseline gate

| metric | kind | current | baseline | status |
|---|---|---:|---:|---|
| — | — | — | — | no baseline |

## Warnings

- none

## Sessions

- `cover-load` `cover-load-716642F3-C97D-47BE-8CC9-E7FD3C1530EE`: 346 events, 2524 frames
- `drilldown` `drilldown-BB7E04A7-C68F-43FA-8CCF-32DA470E6E1F`: 261 events, 1445 frames
- `initial-grid` `initial-grid-9C8EF40A-F2B8-4BFE-8428-F388D80C2E62`: 65 events, 189 frames
- `initial-grid` `initial-grid-A828084E-E816-4E27-B7DB-0A63EBA269B4`: 67 events, 187 frames
- `initial-grid` `initial-grid-AF70794E-4D13-44F7-8FB7-574AEE0DDAFA`: 67 events, 190 frames
- `initial-grid` `initial-grid-DB93756F-3367-4AC2-8014-E8840DD86A00`: 69 events, 197 frames
- `page-turn` `page-turn-3A8493BD-0ED6-4647-B05A-39400BB9BEE6`: 445 events, 2246 frames
- `reader-open` `reader-open-1FB2702D-CF5F-4CEA-8FF3-AE82E2CD83F7`: 509 events, 2405 frames
- `scroll` `scroll-57B4091E-9BC3-44E6-8AC4-6985C5FFEAA9`: 365 events, 2904 frames
