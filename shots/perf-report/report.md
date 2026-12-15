# bookq iOS tile UX performance

| metric | n | p50 | p90/value | source |
|---|---:|---:|---:|---|
| `initialGrid.duration_ms` | 4 | 1097.4 | 1735.9 | in-app-jsonl |
| `drilldown.duration_ms` | 3 | 17.9 | 18.5 | xctest-signpost |
| `readerOpen.duration_ms` | 5 | 29.8 | 52.3 | xctest-signpost |
| `coverLoad.duration_ms` | 60 | 2.0 | 4.1 | in-app-jsonl |
| `pageTurn.duration_ms` | 16 | 295.7 | 299.7 | in-app-jsonl |
| `scroll.hitchTimeRatio` | 1 | 0.0 | 0.0 | in-app-jsonl |
| `scroll.p90FrameMs` | 1 | 16.7 | 16.7 | in-app-jsonl |

## Baseline gate

| metric | kind | current | baseline | status |
|---|---|---:|---:|---|
| — | — | — | — | no baseline |

## Warnings

- none

## Sessions

- `cover-load` `cover-load-B0C22924-2FFD-4C76-81DD-88C25A15183D`: 346 events, 2521 frames
- `drilldown` `drilldown-86752DD3-D288-4AEB-AB60-25E079E48E95`: 257 events, 1439 frames
- `initial-grid` `initial-grid-C896E7E2-E807-4704-98BD-5F8A591C8B25`: 73 events, 185 frames
- `initial-grid` `initial-grid-D6296AB3-7E48-4099-8C6C-EE84E4C8BEFA`: 67 events, 183 frames
- `initial-grid` `initial-grid-E309C0E9-ABDF-4597-A032-B9BFE29EE821`: 67 events, 181 frames
- `initial-grid` `initial-grid-F49C5DE4-2B06-43CC-9921-C9B10CA1DA14`: 67 events, 199 frames
- `page-turn` `page-turn-1F90951E-AB44-4DC9-B61C-1987FC07C47B`: 437 events, 2243 frames
- `reader-open` `reader-open-F2C0D0A6-0FE3-4FC2-BD2E-5C27CDF7DF8D`: 461 events, 2397 frames
- `scroll` `scroll-518037C8-6B53-4D14-8B01-6377E75566AE`: 375 events, 2887 frames
