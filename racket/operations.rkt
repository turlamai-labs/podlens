#lang racket/base

;; The agent operation table: every use case reachable without the desktop
;; window, with its command, inputs, output and permission. Two entry
;; points share it — the one-shot CLI (`racket racket/cli.rkt`, JSON with
;; `--json`) and the stdio MCP server (`racket racket/mcp.rkt`).
;; docs/AGENT-OPERATIONS.md is rendered from this file
;; (`racket racket/operations.rkt`); CI fails on drift and
;; tests/agent-entry-test.rkt pins the contract.
;;
;; permission: "network" calls a remote service (feed, directory, ASR/LLM);
;; "read" only reads the local library; "write" changes the local library or
;; settings; 'file-write additionally writes a file the user named.

(require racket/format
         racket/string)

(provide agent-operations
         operations->markdown
         mcp-tools)

(define (op name entry permission inputs output)
  (hasheq 'name name 'entry entry 'permission permission 'inputs inputs 'output output))

(define (agent-operations)
  (list
   ;; -- subscriptions
   (op "subscribe" "cli: add <rss-url>" "network" "<rss-url>" "{ok, feedId, title}")
   (op "list-subscriptions" "cli: list · mcp: podlens_list" "read" "none" "{ok, feeds: [{id, title, author, url, episodeCount}]}")
   (op "list-episodes" "cli: episodes <feed-id> · mcp: podlens_episodes" "read" "<feed-id>" "{ok, episodes: [{id, title, pubDate, durationSec, downloaded, transcript, positionSec}]}")
   (op "refresh-feeds" "cli: refresh [feed-id]…" "network" "[feed-id]…" "{ok, newEpisodes}")
   (op "catalog" "cli: catalog [category]" "read" "[category]" "{ok, catalog: [{id, category, name, url, added}]}")
   (op "search-directory" "cli: search <terms>" "network" "<terms>" "{ok, results: [{id, title, artist, genre, feedUrl, homepage}]}")
   (op "peek-feed" "cli: peek <rss-url>" "network" "<rss-url>" "{ok, feed, episodes}")
   (op "preview-episode" "cli: preview <rss-url>" "network+write" "<rss-url>" "{ok, title, path}")
   ;; -- pipeline
   (op "download-audio" "cli: download <episode-id>" "network+write" "<episode-id>" "{ok, path}")
   (op "transcribe-episode" "cli: transcribe <episode-id>" "network+write" "<episode-id>" "{ok, segments}")
   (op "transcribe-file" "cli: transcribe-file <audio> [--output <json>] · mcp: podlens_transcribe_file"
       "network" "<audio path> [--output <json>]"
       "{ok, command, audio, language, duration-sec, segments: [{start, end, text}], path?} — library untouched")
   (op "translate-episode" "cli: translate <episode-id>" "network+write" "<episode-id>" "{ok, segments}")
   (op "summarize-episode" "cli: summarize <episode-id>" "network+write" "<episode-id>" "{ok, summarized}")
   (op "run-pipeline" "cli: pipeline <episode-id>" "network+write" "<episode-id>" "{ok, stages}")
   (op "estimate-episode" "cli: estimate <episode-id> · mcp: podlens_estimate" "read" "<episode-id>" "{ok, estimate}")
   (op "show-episode" "cli: show <episode-id> · mcp: podlens_show" "read" "<episode-id>" "{ok, episode, transcript, summary}")
   (op "export-markdown" "cli: export <episode-id> [file]" "read+file-write" "<episode-id> [file]" "{ok, path}")
   (op "search-transcripts" "cli: find <terms>… · mcp: podlens_find" "read" "<terms>…" "{ok, total, matches}")
   ;; -- library state
   (op "mark-played" "cli: done <episode-id> [0|1]" "write" "<episode-id> [0|1]" "{ok, id, done}")
   (op "save-position" "cli: position <episode-id> <s>" "write" "<episode-id> <s>" "{ok, positionSec}")
   ;; -- settings and health
   (op "read-settings" "cli: config [key] · mcp: podlens_config" "read" "[key]" "{ok, config} — api-key is always masked")
   (op "write-setting" "cli: config <key> <value>" "write" "<key> <value>" "{ok, <key>: value} — api-key is always masked")
   (op "health" "cli: doctor" "read" "none" "{ok, dataDir, dataWritable, apiConfigured, secretBackend, secretSecure, ffmpeg}")
   (op "check-updates" "cli: check-updates" "network" "none" "{ok, status}")
   (op "operation-table" "cli: help · mcp: podlens_operations" "read" "none" "this table (help text / JSON)")))

;; MCP tools are the read-only use cases plus the library-free transcription
;; and the table itself; everything that writes the library stays CLI-only
;; until the desktop instance owns a cross-process lock.
(define (mcp-tools)
  (for/list ([o (in-list (agent-operations))]
             #:when (regexp-match? #rx"mcp:" (hash-ref o 'entry)))
    (define mcp-name
      (cadr (regexp-match #rx"mcp: ([a-z_]+)" (hash-ref o 'entry))))
    (hasheq 'name mcp-name
            'description (hash-ref o 'name)
            'permission (hash-ref o 'permission)
            'inputs (hash-ref o 'inputs)
            'output (hash-ref o 'output))))

(define (operations->markdown)
  (define rows
    (for/list ([o (in-list (agent-operations))])
      (format "| `~a` | `~a` | ~a | ~a | ~a |"
              (hash-ref o 'name)
              (hash-ref o 'entry)
              (hash-ref o 'permission)
              (hash-ref o 'inputs)
              (hash-ref o 'output))))
  (string-append
   "# PodLens agent operations\n\n"
   "Generated from `racket/operations.rkt` — edit the table, not this file.\n\n"
   "Two entry points, one core:\n\n"
   "- **CLI** — `racket racket/cli.rkt --json <command> …`. One JSON object on stdout "
   "(`ok` first), progress and errors on stderr. Exit codes 0 ok · 1 failed · 2 usage error. "
   "Feed and episode ids accept the full id or an unambiguous prefix. Data lives in the same "
   "`~/.podlens` directory as the desktop app (`PODLENS_DATA_DIR` overrides), so the CLI works "
   "while the desktop instance is running; the library is one SQLite file with its own locking.\n"
   "- **MCP** — `racket racket/mcp.rkt`, stdio JSON-RPC 2.0 (newline-delimited). Methods "
   "`initialize`, `tools/list`, `tools/call`, `ping`; `notifications/progress` during long "
   "tools; unknown methods answer `-32601`, bad JSON `-32700`; closes with exit 0 on stdin EOF. "
   "Write operations are CLI-only for now (see the table).\n\n"
   "BYOK keys come from the same settings as the app and are never printed: `config` masks "
   "`api-key`, and transcription/translation/summarising only report counts and text.\n\n"
   "| Use case | Entry | Permission | Inputs | Output |\n"
   "|---|---|---|---|---|\n"
   (string-join rows "\n")
   "\n"))

(module+ main
  (display (operations->markdown)))
