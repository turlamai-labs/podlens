#lang racket/base

;; Online update support for PodLens, built on glaze/update — the family
;; pattern for the glaze carrier (infra-first): the backend verifies and
;; downloads the signed update artifact; the host owns installation. A check
;; fetches and verifies the Ed25519-signed channel manifest (the signed
;; wrapper in glaze docs/release-and-updates.md); the artifact download runs
;; on a background thread with progress published to a state box that hosts
;; poll through the `update-state` RPC.
;;
;; PodLens-specific rules (docs/UPDATE.md): the 4-hour silent-check
;; throttle lives in the host — this module only persists the sticky rollout
;; bucket. Downloads land under <data-dir>/updates/ and config.json /
;; library.json / audio are never touched.
;;
;; Note on crypto: glaze/update verifies through the pure Racket ed25519
;; package and file/sha1, so an installed application needs no developer
;; toolchain and no PATH dependence (the earlier rivet/distribution line
;; pinned a libcrypto FFI factory for the same reason). Only release-side
;; signing uses the OpenSSL 3 CLI, which never runs inside the product.

(require glaze/update
         json
         net/base64
         racket/file
         racket/list
         racket/path
         racket/port
         racket/random
         racket/string
         "core/paths.rkt"
         "version.rkt")

(provide app-version
         app-build
         app-identifier
         app-channel
         app-display-name
         update-key-id
         update-public-key-b64
         default-update-base-url
         github-update-base-url
         current-update-base-url
         releases-page
         github-release-base
         edge-release-base
         artifact-url-on
         update-configured?
         platform-symbol
         architecture-symbol
         arch-symbol
         payload-extension
         manifest-url
         destination-path
         update-state-snapshot
         reset-update-state!
         set-update-error!
         current-candidate
         set-candidate!
         set-update-data-dir-override!
         perform-check!
         start-download!
         rollout-bucket)

;; Release identity: the version comes from racket/version.rkt (the single
;; source scripts/check-release-version.sh pins to VERSION); the rest are
;; product identity literals, which the packaged app cannot read from repo
;; metadata at runtime.
(define app-build 1)
(define app-identifier "site.jrtx.podlens")
(define app-channel 'stable)
(define app-display-name "PodLens")

(define update-key-id "podlens-2026-10")

;; Ed25519 public key, base64 of the raw 32 bytes (scripts/update-keys.sh).
;; The private half lives outside the repository and never ships. Rotate by
;; shipping a build that trusts the next key before signing releases
;; exclusively with it.
(define update-public-key-b64
  "CRJhkEfo79/a7lgRkLhWSvVGviGcLNL2obvE2k7bFZI=")

;; Where the updater looks for the signed manifest. The release pipeline
;; pins artifact URLs to the concrete tag; the manifest itself is always
;; fetched from the moving "latest" location. Tests parameterize this at
;; an unreachable local URL instead of touching the network.
;;
;; dl.jrtx.site is a Cloudflare worker in front of the GitHub release: the
;; same signed manifest and the same artifacts, served from a node that is
;; reachable from mainland China. The edge is tried first and GitHub remains
;; the fallback; nothing about trust changes, because the manifest signature
;; and the artifact SHA-256 are verified whichever host delivered the bytes.
(define default-update-base-url
  "https://dl.jrtx.site/turlamai-labs/podlens/releases/latest/download")

(define github-update-base-url
  "https://github.com/turlamai-labs/podlens/releases/latest/download")

(define current-update-base-url (make-parameter #f))

;; Human-facing releases page; the open-releases RPC sends hosts here.
(define releases-page
  "https://github.com/turlamai-labs/podlens/releases/latest")

;; The artifact URL named by the signed manifest, served by BASE (the edge
;; or GitHub release base) when it is a release asset of this repository.
;; Any other URL is kept as it is, so the feed is never rewritten for a
;; host it does not name.
(define github-release-base "https://github.com/turlamai-labs/podlens/releases")
(define edge-release-base "https://dl.jrtx.site/turlamai-labs/podlens/releases")

(define (artifact-url-on base url)
  (define prefix (string-append github-release-base "/download/"))
  (if (and base
           (string? url)
           (string-prefix? url prefix))
      (string-append base "/download/" (substring url (string-length prefix)))
      url))

;; The same candidate with its artifact fetched from the host that served
;; the manifest. Size and SHA-256 still come from the signed manifest.
(define (candidate-on-base candidate base)
  (define artifact (update-candidate-artifact candidate))
  (update-candidate
   (update-candidate-manifest candidate)
   (struct-copy update-artifact artifact
                [url (artifact-url-on base (update-artifact-url artifact))])))

(define maximum-download-bytes (* 800 1024 1024))

;; ---------- public key ----------

;; glaze/update verifies with the raw 32-byte Ed25519 public key (pure Racket
;; ed25519); the SPKI DER form is only needed by release-side tooling.
(define (b64->bytes s)
  (base64-decode (string->bytes/utf-8 s)))

(define (update-configured?)
  (and (string? update-public-key-b64)
       (let ([raw (b64->bytes update-public-key-b64)])
         (= 32 (bytes-length raw)))))

(define embedded-key-path-box (box #f))

(define (embedded-public-key)
  ;; glaze's verifier reads the public key from a path (PEM or 44-byte DER
  ;; file); the embedded base64 raw key is materialized once per process as
  ;; a PEM temp file. No toolchain needed — just the pure Racket verifier.
  (or (unbox embedded-key-path-box)
      (let ([p (make-temporary-file "podlens-update-pub-~a.pem")])
        (define der
          (bytes-append (bytes #x30 #x2a #x30 #x05 #x06 #x03 #x2b #x65 #x70
                               #x03 #x21 #x00)
                        (b64->bytes update-public-key-b64)))
        (display-to-file
         (string-append "-----BEGIN PUBLIC KEY-----\n"
                        (bytes->string/utf-8 (base64-encode der #"\n"))
                        "-----END PUBLIC KEY-----\n")
         p #:exists 'truncate/replace)
        (set-box! embedded-key-path-box p)
        p)))

;; ---------- platform identity ----------

;; glaze/update consumes plain platform/architecture symbols in manifests
;; and updater-config; the carrier does not export identity helpers, so the
;; product owns these two mappings (same symbols the release pipeline emits).
(define (platform-symbol)
  (case (system-type 'os)
    [(macosx) 'macos]
    [(windows) 'windows]
    [else 'linux]))

;; Racket reports macOS arm64 as 'arm64 but Linux aarch64 as 'aarch64; both
;; map to the release pipeline's arm64 symbol. Without the aarch64 alias the
;; else-branch offered Linux arm64 hosts the x64 payload (published-upgrade
;; qualification run 44943194176 downloaded the x64 tarball on arm64).
(define (arch-symbol raw)
  (case raw
    [(arm64 aarch64) 'arm64]
    [else 'x64]))

(define (architecture-symbol)
  (arch-symbol (system-type 'arch)))

;; payload-extension stays local on purpose: it answers "what extension does
;; THIS platform's PodLens update payload carry" (portable feed artifacts).
(define (payload-extension)
  (case (system-type 'os)
    [(macosx) ".zip"]
    [(windows) ".zip"]
    [else ".tar.gz"]))

(define (manifest-url)
  (string-append
   (string-trim (or (current-update-base-url) default-update-base-url)
                "/" #:right? #t)
   "/update-manifest.json"))

;; Fetch and verify the signed manifest: the edge first, GitHub when the edge
;; cannot be reached or answers something that does not verify. With the
;; test seam set there is one attempt. Answers the manifest and the release
;; base it came from (#f when the seam was set).
(define (fetch-verified-manifest)
  (define (fetch url)
    (fetch-update-manifest url (embedded-public-key) #:key-id update-key-id))
  (if (current-update-base-url)
      (cons (fetch (manifest-url)) #f)
      (with-handlers
          ([exn:fail?
            (lambda (_)
              (cons (fetch (string-append github-update-base-url "/update-manifest.json"))
                    github-release-base))])
        (cons (fetch (manifest-url)) edge-release-base))))

;; ---------- shared update state (UI-visible) ----------

;; phase: idle | checking | downloading | downloaded | error
(define update-state
  (box (hasheq 'phase "idle"
               'percent 0
               'message #f
               'downloadedPath #f
               'availableVersion #f)))

(define candidate-box (box #f))
(define worker-thread-box (box #f))

;; Download watchdog bounds. glaze's copy loop waits on read-bytes-avail!
;; with no timeout, so a connection that stalls without RST/FIN parks the
;; worker thread forever — visibly "stuck at 100%" (all bytes had arrived;
;; the loop was still waiting for EOF). Two finite bounds keep the phase
;; machine honest: no byte progress for the stall limit, or wall clock
;; past the total limit, breaks the worker (glaze's partial-file cleanup
;; runs, and the worker reports phase=error itself) so the host always
;; gets a terminal state.
(define download-stall-limit-seconds 120)
(define download-total-limit-seconds (* 30 60))
(define last-progress-seconds (box 0))
(define last-progress-bytes (box 0))

(define (state-set! key value)
  (set-box! update-state (hash-set (unbox update-state) key value)))

(define (update-state-snapshot)
  (unbox update-state))

(define (reset-update-state!)
  (set-box! candidate-box #f)
  (set-box! update-state
            (hasheq 'phase "idle"
                    'percent 0
                    'message #f
                    'downloadedPath #f
                    'availableVersion #f)))

;; Pre-spawn download failures (already running, no candidate) surface
;; through the state instead of an RPC error, so host UIs have a single
;; failure channel.
(define (set-update-error! message)
  (state-set! 'phase "error")
  (state-set! 'message message))

;; The candidate stashed by the last successful check: an update-candidate
;; struct or #f. The backend maps it onto the UpdateCheck record's
;; optional fields.
(define (current-candidate) (unbox candidate-box))

;; Test seam: install a candidate without a network check so the download
;; can be driven against a local HTTP server.
(define (set-candidate! candidate) (set-box! candidate-box candidate))

;; ---------- updater state (rollout bucket persistence) ----------

;; Exactly these keys may exist in updater-state.json — the updater's own
;; tiny store, kept out of the user-facing config.json schema. Values are
;; integers (0-99 for the bucket).
(define updater-state-keys '(rollout-bucket))

;; RPC handlers run on serve threads where a parameterization from the
;; calling thread is invisible, so the tests' data-dir redirect is a box
;; (the same pattern the family uses), read at call time.
(define data-dir-override-box (box #f))

(define (set-update-data-dir-override! path)
  (set-box! data-dir-override-box path))

(define (update-data-dir)
  (or (unbox data-dir-override-box) (data-dir)))

(define (updater-state-path)
  (build-path (update-data-dir) "updater-state.json"))

(define (read-updater-state)
  (define path (updater-state-path))
  (if (file-exists? path)
      (with-handlers ([exn:fail? (lambda (_) (hasheq))])
        (define doc (with-input-from-file path read-json))
        (if (hash? doc) doc (hasheq)))
      (hasheq)))

(define (write-updater-state! doc)
  ;; Whitelist on write: unknown keys are dropped, so a corrupt or
  ;; hand-edited file can never grow product data into the updater store.
  (define clean
    (for/fold ([acc (hasheq)])
              ([key (in-list updater-state-keys)])
      (define value (hash-ref doc key #f))
      (if (exact-integer? value)
          (hash-set acc key value)
          acc)))
  (define path (updater-state-path))
  (define dir (path-only path))
  (when dir (make-directory* dir))
  (with-output-to-file path
    #:exists 'truncate/replace
    (lambda () (write-json clean))))

;; ---------- rollout bucket ----------

;; Stable random 0..99 assigned on first check so staged rollouts are
;; sticky per installation. Persisted as an integer in updater-state.json;
;; crypto-random-bytes, not `random`: racket/base's PRNG has a fixed seed,
;; which would put every fresh install in the same lockstep bucket.
(define (rollout-bucket)
  (define existing (hash-ref (read-updater-state) 'rollout-bucket #f))
  (if (and existing (exact-integer? existing) (<= 0 existing 99))
      existing
      (let ([bucket
             (modulo (integer-bytes->integer (crypto-random-bytes 4) #t #t)
                     100)])
        (write-updater-state!
         (hash-set (read-updater-state) 'rollout-bucket bucket))
        bucket)))

;; ---------- check ----------

;; Returns a plain hasheq describing the outcome; the backend maps it onto
;; the typed UpdateCheck record. Throttling is the host's job
;; (docs/UPDATE.md). fetch-update-manifest accepts only #:key-id and
;; #:maximum-bytes — capped HTTPS-only redirection following (GitHub
;; release assets answer with a 302) is built into glaze's transport.
(define (perform-check!)
  (reset-update-state!)
  (state-set! 'phase "checking")
  (with-handlers
      ([exn:fail?
        (lambda (e)
          (state-set! 'phase "error")
          (state-set! 'message (exn-message e))
          (hasheq 'status "error" 'message (exn-message e)))])
    (define fetched (fetch-verified-manifest))
    (define manifest (car fetched))
    (define config
      (updater-config app-identifier
                      app-version
                      app-channel
                      (platform-symbol)
                      (architecture-symbol)
                      (embedded-public-key)
                      update-key-id
                      (rollout-bucket)
                      maximum-download-bytes))
    ;; The artifact is fetched from the host that served the manifest.
    (define selected (select-update config manifest))
    (define candidate (and selected (candidate-on-base selected (cdr fetched))))
    (cond
      [candidate
       (set-box! candidate-box candidate)
       (define artifact (update-candidate-artifact candidate))
       (state-set! 'phase "idle")
       (state-set! 'availableVersion
                   (update-manifest-version
                    (update-candidate-manifest candidate)))
       (hasheq 'status "available"
               'currentVersion app-version
               'availableVersion
               (update-manifest-version
                (update-candidate-manifest candidate))
               'build (update-manifest-build
                       (update-candidate-manifest candidate))
               'publishedAt
               (update-manifest-published-at
                (update-candidate-manifest candidate))
               'installer (symbol->string (update-artifact-installer artifact))
               'sizeBytes (update-artifact-size artifact))]
      [else
       (state-set! 'phase "idle")
       (state-set! 'availableVersion #f)
       (hasheq 'status "up-to-date" 'currentVersion app-version)])))

;; ---------- download ----------

;; The download lands in <data-dir>/updates/ under a self-describing name;
;; hosts learn the exact path from update-state's downloadedPath and never
;; parse the name themselves.
(define (destination-path data-dir candidate [extension (payload-extension)])
  (define version
    (update-manifest-version (update-candidate-manifest candidate)))
  (build-path data-dir
              "updates"
              (string-append app-display-name "-" version extension)))

(define (download-with-progress! config candidate destination)
  ;; glaze's downloader bounds the stream to the signed size, verifies
  ;; size + SHA-256 against the signed manifest before the file is
  ;; trusted, and swaps the .partial into place atomically. It exposes no
  ;; progress callback; the watchdog below derives integer percent from
  ;; the .partial file size and feeds its stall clock on every growth.
  (download-update config candidate destination))

;; Runs on a backend worker thread; the host follows progress via the
;; update-state RPC. Never raises: failures surface through the phase.
(define (start-download! data-dir)
  (define worker (unbox worker-thread-box))
  (when (and worker (thread-running? worker))
    (error 'start-download! "an update download is already running"))
  (define candidate (unbox candidate-box))
  (unless candidate
    (error 'start-download! "no update is available; run a check first"))
  (state-set! 'phase "downloading")
  (state-set! 'percent 0)
  (state-set! 'message #f)
  (define config
    (updater-config app-identifier
                    app-version
                    app-channel
                    (platform-symbol)
                    (architecture-symbol)
                    (embedded-public-key)
                    update-key-id
                    (rollout-bucket)
                    maximum-download-bytes))
  (define destination (destination-path data-dir candidate))
  (set-box! last-progress-seconds (current-seconds))
  (set-box! last-progress-bytes 0)
  (define worker-thread
    (thread
     (lambda ()
       ;; The watchdog breaks a stalled worker; exn:break is not an
       ;; exn:fail, so it needs its own arm — either way glaze's partial
       ;; cleanup removes the .partial and the phase lands on error
       ;; (never mid-flight).
       (with-handlers
           ([(lambda (e) (or (exn:fail? e) (exn:break? e)))
             (lambda (e)
               (state-set! 'phase "error")
               (state-set! 'message
                           (if (exn:break? e)
                               "update download stalled or timed out"
                               (exn-message e))))])
         (define path
           (download-with-progress! config candidate destination))
         (state-set! 'phase "downloaded")
         (state-set! 'percent 100)
         (state-set! 'downloadedPath (path->string path))))))
  (set-box! worker-thread-box worker-thread)
  ;; Watchdog: exits once the worker finishes on its own; otherwise a stall
  ;; (no byte progress) or the total wall-clock limit breaks the worker so
  ;; phase never rests on "downloading" indefinitely. Percent is derived
  ;; from the .partial size because glaze's downloader has no progress
  ;; callback; every growth also feeds the stall clock.
  (define download-started (current-seconds))
  (thread
   (lambda ()
     (let loop ()
       (cond
         [(sync/timeout 1 (thread-dead-evt worker-thread)) (void)]
         [else
          (define partial (path-add-extension destination #".partial"))
          (define done
            (cond
              [(file-exists? partial) (file-size partial)]
              [(file-exists? destination) (file-size destination)]
              [else 0]))
          (define total
            (update-artifact-size (update-candidate-artifact candidate)))
          (when (> done (unbox last-progress-bytes))
            (set-box! last-progress-bytes done)
            (set-box! last-progress-seconds (current-seconds)))
          (state-set! 'percent
                      (if (> total 0)
                          (min 100 (quotient (* done 100) total))
                          0))
          (cond
            [(> (- (current-seconds) (unbox last-progress-seconds))
                download-stall-limit-seconds)
             (break-thread worker-thread)]
            [(> (- (current-seconds) download-started)
                download-total-limit-seconds)
             (break-thread worker-thread)]
            [else (loop)])]))))
  (void))
