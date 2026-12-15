# bookq iOS tile UX performance

| metric | n | p50 | p90/value | source |
|---|---:|---:|---:|---|
| `initialGrid.duration_ms` | 4 | 1056.5 | 1945.2 | in-app-jsonl |
| `drilldown.duration_ms` | 3 | 22.2 | 22.3 | xctest-signpost |
| `readerOpen.duration_ms` | 5 | 25.3 | 27.9 | xctest-signpost |
| `coverLoad.duration_ms` | 60 | 2.1 | 6.9 | in-app-jsonl |
| `pageTurn.duration_ms` | 16 | 293.9 | 298.7 | in-app-jsonl |
| `scroll.hitchTimeRatio` | 1 | 1.98% | 1.98% | in-app-jsonl |
| `scroll.p90FrameMs` | 1 | 16.7 | 16.7 | in-app-jsonl |

## Baseline gate

| metric | kind | current | baseline | status |
|---|---|---:|---:|---|
| — | — | — | — | no baseline |

## Warnings

- none

## Sessions

- `cover-load` `cover-load-0B303052-4593-47E3-B2CA-0C644F2A661B`: 352 events, 2486 frames
- `drilldown` `drilldown-54432F89-4920-449E-83F7-33C72970264B`: 255 events, 1444 frames
- `initial-grid` `initial-grid-5C0BDE14-DB1C-47F3-9E4E-911CEEB4739C`: 65 events, 179 frames
- `initial-grid` `initial-grid-8237A7BD-272B-4FB5-8C19-537534C10E0A`: 69 events, 173 frames
- `initial-grid` `initial-grid-9577D447-C7BA-4EA9-8BB0-8F2D07CCF9BA`: 61 events, 185 frames
- `initial-grid` `initial-grid-D9CF4DC4-7C41-4B06-9E4B-1237240E6FA9`: 79 events, 200 frames
- `page-turn` `page-turn-361861A7-E183-4FEB-8AC2-6B42F0CE6BC6`: 463 events, 2249 frames
- `reader-open` `reader-open-5BEC13E7-240F-4827-AD7F-247ADDF5B3BB`: 479 events, 2417 frames
- `scroll` `scroll-C133B7E9-109E-43F6-A7BB-3079083E3603`: 373 events, 2940 frames
