# PodLens agent operations

Generated from `racket/operations.rkt` — edit the table, not this file.

Two entry points, one core:

- **CLI** — `racket racket/cli.rkt --json <command> …`. One JSON object on stdout (`ok` first), progress and errors on stderr. Exit codes 0 ok · 1 failed · 2 usage error. Feed and episode ids accept the full id or an unambiguous prefix. Data lives in the same `~/.podlens` directory as the desktop app (`PODLENS_DATA_DIR` overrides), so the CLI works while the desktop instance is running; the library is one SQLite file with its own locking.
- **MCP** — `racket racket/mcp.rkt`, stdio JSON-RPC 2.0 (newline-delimited). Methods `initialize`, `tools/list`, `tools/call`, `ping`; `notifications/progress` during long tools; unknown methods answer `-32601`, bad JSON `-32700`; closes with exit 0 on stdin EOF. Write operations are CLI-only for now (see the table).

BYOK keys come from the same settings as the app and are never printed: `config` masks `api-key`, and transcription/translation/summarising only report counts and text.

| Use case | Entry | Permission | Inputs | Output |
|---|---|---|---|---|
| `subscribe` | `cli: add <rss-url>` | network | <rss-url> | {ok, feedId, title} |
| `list-subscriptions` | `cli: list · mcp: podlens_list` | read | none | {ok, feeds: [{id, title, author, url, episodeCount}]} |
| `list-episodes` | `cli: episodes <feed-id> · mcp: podlens_episodes` | read | <feed-id> | {ok, episodes: [{id, title, pubDate, durationSec, downloaded, transcript, positionSec}]} |
| `refresh-feeds` | `cli: refresh [feed-id]…` | network | [feed-id]… | {ok, newEpisodes} |
| `catalog` | `cli: catalog [category]` | read | [category] | {ok, catalog: [{id, category, name, url, added}]} |
| `search-directory` | `cli: search <terms>` | network | <terms> | {ok, results: [{id, title, artist, genre, feedUrl, homepage}]} |
| `peek-feed` | `cli: peek <rss-url>` | network | <rss-url> | {ok, feed, episodes} |
| `preview-episode` | `cli: preview <rss-url>` | network+write | <rss-url> | {ok, title, path} |
| `download-audio` | `cli: download <episode-id>` | network+write | <episode-id> | {ok, path} |
| `transcribe-episode` | `cli: transcribe <episode-id>` | network+write | <episode-id> | {ok, segments} |
| `transcribe-file` | `cli: transcribe-file <audio> [--output <json>] · mcp: podlens_transcribe_file` | network | <audio path> [--output <json>] | {ok, command, audio, language, duration-sec, segments: [{start, end, text}], path?} — library untouched |
| `translate-episode` | `cli: translate <episode-id>` | network+write | <episode-id> | {ok, segments} |
| `summarize-episode` | `cli: summarize <episode-id>` | network+write | <episode-id> | {ok, summarized} |
| `run-pipeline` | `cli: pipeline <episode-id>` | network+write | <episode-id> | {ok, stages} |
| `estimate-episode` | `cli: estimate <episode-id> · mcp: podlens_estimate` | read | <episode-id> | {ok, estimate} |
| `show-episode` | `cli: show <episode-id> · mcp: podlens_show` | read | <episode-id> | {ok, episode, transcript, summary} |
| `export-markdown` | `cli: export <episode-id> [file]` | read+file-write | <episode-id> [file] | {ok, path} |
| `search-transcripts` | `cli: find <terms>… · mcp: podlens_find` | read | <terms>… | {ok, total, matches} |
| `mark-played` | `cli: done <episode-id> [0|1]` | write | <episode-id> [0|1] | {ok, id, done} |
| `save-position` | `cli: position <episode-id> <s>` | write | <episode-id> <s> | {ok, positionSec} |
| `read-settings` | `cli: config [key] · mcp: podlens_config` | read | [key] | {ok, config} — api-key is always masked |
| `write-setting` | `cli: config <key> <value>` | write | <key> <value> | {ok, <key>: value} — api-key is always masked |
| `health` | `cli: doctor` | read | none | {ok, dataDir, dataWritable, apiConfigured, secretBackend, secretSecure, ffmpeg} |
| `check-updates` | `cli: check-updates` | network | none | {ok, status} |
| `operation-table` | `cli: help · mcp: podlens_operations` | read | none | this table (help text / JSON) |
