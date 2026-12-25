#lang racket/base

;; Transport-neutral PodLens application operations.
;; Rows are positional strings (Fulcrum style); ids are stable hex strings
;; from racket/core/library.rkt.
;;
;;   feed-list row    = (id title author artwork-url episode-count
;;                       latest-title latest-pub unplayed-count)
;;   episode-list row = (id title pub-display duration-sec downloaded
;;                       transcript-status summary-status position-sec done
;;                       has-translation description)
;;   episode-recent row = (feed-id feed-title feed-artwork <episode-list row…>)
;;   catalog-list row = (id category title description url homepage added
;;                       artwork-url)
;;   transcript row   = (start end text translation)
;;   chapters row     = (start-sec title)
;;   resume-last row  = (feed-id episode-id position-sec) or empty
;;   episode-summary  = JSON string {tldr key-points quotes topics}, where
;;                      key-points = [{text start}] and quotes =
;;                      [{text translation start}]; start is sentence seconds
;;                      or false (legacy summaries without an anchor)
;;
;; Runtime parameters are initialized once for each host.

(require json
         racket/format
         racket/file
         racket/list
         racket/match
         racket/set
         racket/string
         "core/catalog.rkt"
         "core/chapters.rkt"
         "core/config.rkt"
         "core/feed.rkt"
         "core/i18n.rkt"
         "core/itunes.rkt"
         "core/library.rkt"
         "core/openai.rkt"
         "core/paths.rkt"
         "core/pipeline.rkt"
         "core/secrets.rkt"
         "core/util.rkt"
         "version.rkt"
         (prefix-in upd: "update.rkt"))

(provide start-direct! direct-call init-runtime!
         current-event-sink
         app-version
         domain:health
         domain:feed-add
         domain:feed-remove
         domain:feed-list
         domain:feed-refresh
         domain:feed-refresh-all
         domain:catalog-list
         domain:catalog-search
         domain:feed-peek
         domain:preview-audio
         domain:episode-list
         domain:episode-recent
         domain:episode-download
         domain:episode-transcribe
         domain:episode-translate
         domain:episode-summarize
         domain:episode-remove-audio
         domain:episode-pipeline
         domain:episode-estimate
         domain:episode-set-done
         domain:resume-last
         domain:episode-chapters
         domain:episode-transcript
         domain:episode-summary
         domain:position-save
         domain:job-status
         domain:job-cancel
         domain:settings-list
         domain:security-status
         domain:ai-test
         domain:settings-set
         domain:update-check
         domain:start-download
         domain:update-state
         domain:open-releases)

;; ---- managers --------------------------------------------------------------

(define current-config (make-parameter #f))
(define direct-context (box #f))
(define current-event-sink (make-parameter #f))
(define (emit-event name data)
  (define sink (current-event-sink))
  (when sink (sink (list name data))))

(define (nullable value) (if value value (void)))
(define current-jobs (make-parameter #f))

(define (config!)
  (define c (current-config))
  (unless c (error 'backend "config is not initialized; start was not called"))
  c)

(define (lang!) (config-get (config!) 'ui-lang))

;; openai-ready settings snapshot for the pipeline
(define (cfg!)
  (cfg-snapshot (config!)))

;; ---- feeds -------------------------------------------------------------------

(define (domain:health)
  (format "podlens ~a feeds=~a episodes=~a"
          app-version
          (length (feed-all))
          (length (episode-all))))

(define (domain:feed-add url)
  (define parsed (fetch-feed (string-trim url)))
  (define id (feed-add! (string-trim url) parsed))
  (emit-event "episodes-changed" id)
  id)

(define (domain:feed-remove id)
  (and (feed-get id) (feed-remove! id)))

(define (domain:feed-list)
  (for/list ([f (in-list (feed-all))])
    (define eps (episodes-for-feed (hash-ref f 'id)))
    (define latest (and (pair? eps) (car eps)))
    (list (hash-ref f 'id)
          (hash-ref f 'title)
          (hash-ref f 'author)
          (hash-ref f 'artwork-url "")
          (format "~a" (length eps))
          (if latest (hash-ref latest 'title "") "")
          (if latest (hash-ref latest 'pub-date-display "") "")
          (format "~a" (feed-unplayed-count (hash-ref f 'id))))))

(define (domain:feed-refresh id)
  (define f (feed-get id))
  (unless f (error 'feed-refresh "no such feed: ~a" id))
  (define before (length (episodes-for-feed id)))
  (define parsed (fetch-feed (hash-ref f 'url)))
  (feed-add! (hash-ref f 'url) parsed)
  (define added (- (length (episodes-for-feed id)) before))
  (emit-event "episodes-changed" id)
  added)

(define (domain:feed-refresh-all)
  (for/sum ([f (in-list (feed-all))])
    (domain:feed-refresh (hash-ref f 'id))))

;; Curated discovery catalog. Rows:
;;   (id category title description url homepage added)
;; `added` is "1" when a subscription with the same feed URL already
;; exists, so hosts can gray the entry out. The catalog never
;; auto-subscribes; adding goes through the normal feed-add.
(define (domain:catalog-list)
  (define subscribed-urls
    (list->set (map (lambda (f) (string-trim (hash-ref f 'url ""))) (feed-all))))
  (for/list ([e (in-list (catalog-entries))])
    (list (catalog-entry-id e)
          (catalog-entry-category e)
          (catalog-entry-name e)
          (catalog-entry-description e (lang!))
          (catalog-entry-url e)
          (catalog-entry-homepage e)
          (if (set-member? subscribed-urls (catalog-entry-url e)) "1" "0")
          (catalog-entry-artwork e))))

;; Full-directory search over the iTunes Search API (free, no key; results
;; carry Apple's authoritative feedUrl). Row shape matches catalog-list so
;; hosts can render both with one component:
;;   (id category title description url homepage added artwork-url)
;;   id is "itunes:<trackId>"; category slot = genre; description = artist.
;; Adding a result goes through the normal feed-add, like the catalog.
(define (domain:catalog-search query)
  (define subscribed-urls
    (list->set (map (lambda (f) (string-trim (hash-ref f 'url ""))) (feed-all))))
  (define results
    (itunes-search-podcasts (string-trim query)
                            (config-number (config!) 'search-limit)))
  (for/list ([r (in-list results)])
    (list (hash-ref r 'id)
          (hash-ref r 'genre "")
          (hash-ref r 'title)
          (hash-ref r 'artist "")
          (hash-ref r 'feed-url)
          (hash-ref r 'homepage "")
          (if (set-member? subscribed-urls (hash-ref r 'feed-url)) "1" "0")
          (hash-ref r 'artwork ""))))

;; Try before you subscribe: fetch a feed WITHOUT adding it to the library
;; and return its newest episodes for one-click preview playback. Row shape
;; comes from racket/core/feed.rkt peek-rows:
;;   (feed-title author artwork-url enclosure-url episode-title
;;    pub-display duration-sec)
;; Newest first, capped at peek-limit rows; enclosure-url is what
;; preview-audio downloads.
(define (domain:feed-peek url)
  (peek-rows (fetch-feed (string-trim url))))

;; Download one preview enclosure into the audio cache (id preview-<sha>)
;; and return the absolute local path — the playback source for feed-peek
;; previews. Blocks until the transfer finishes; hosts call it on a worker
;; and show a busy state. Repeated calls hit the cache.
(define (domain:preview-audio enclosure-url)
  (ensure-preview-audio! enclosure-url))

;; ---- episodes -------------------------------------------------------------------

;; The shared episode-list projection; episode-recent prepends feed context.
(define (episode-row e)
  (define t (transcript-load (hash-ref e 'id)))
  (list (hash-ref e 'id)
        (hash-ref e 'title)
        (hash-ref e 'pub-date-display)
        (format "~a" (or (hash-ref e 'duration-sec #f) ""))
        (if (hash-ref e 'downloaded-path #f) "1" "0")
        (hash-ref e 'transcript-status "none")
        (hash-ref e 'summary-status "none")
        (format "~a" (hash-ref e 'position-sec 0))
        (if (hash-ref e 'done #f) "1" "0")
        (if (and t (pair? (hash-ref t 'translation '()))) "1" "0")
        (hash-ref e 'description "")))

(define (domain:episode-list feed-id)
  (for/list ([e (in-list (episodes-for-feed feed-id))])
    (episode-row e)))

;; The newest episodes across every subscription — the home page's
;; recent lane and the library's Recently Updated list. Each row is the
;; episode-list projection prefixed with the owning feed's identity (the
;; episode id stays inside the episode-list portion) so hosts can brand
;; cards with show title and artwork in one round trip:
;;   (feed-id feed-title feed-artwork <episode-list row…>)
(define (domain:episode-recent)
  (for/list ([e (in-list (recent-episodes))])
    (define f (feed-get (hash-ref e 'feed-id)))
    (list* (hash-ref e 'feed-id "")
           (if f (hash-ref f 'title "") "")
           (if f (feed-artwork-of f) "")
           (episode-row e))))

(define (domain:episode-download id)
  (define e (episode-get id))
  (unless e (error 'episode-download "no such episode: ~a" id))
  (job-start! (current-jobs) "download" id
              (lambda (progress)
                (ensure-audio! e (lambda (d t) (progress 50 "downloading"))))))

(define (domain:episode-transcribe id)
  (define e (episode-get id))
  (unless e (error 'episode-transcribe "no such episode: ~a" id))
  (job-start! (current-jobs) "transcribe" id
              (lambda (progress)
                (define n (run-transcribe! (cfg!) e
                                           (lambda (p m) (progress p m))))
                (emit-event "notify" (tr (lang!) 'transcribed n)))))

(define (domain:episode-translate id)
  (define e (episode-get id))
  (unless e (error 'episode-translate "no such episode: ~a" id))
  (job-start! (current-jobs) "translate" id
              (lambda (progress)
                (define n (run-translate! (cfg!) e
                                          (lambda (p m) (progress p m))))
                (emit-event "notify" (tr (lang!) 'translated n)))))

(define (domain:episode-summarize id)
  (define e (episode-get id))
  (unless e (error 'episode-summarize "no such episode: ~a" id))
  (job-start! (current-jobs) "summarize" id
              (lambda (progress)
                (run-summarize! (cfg!) e (lambda (p m) (progress p m)))
                (emit-event "notify" (tr (lang!) 'summarized)))))

(define (domain:episode-remove-audio id)
  (define e (episode-get id))
  (and e
       (let ([p (hash-ref e 'downloaded-path #f)])
         (when (and p (file-exists? p))
           (with-handlers ([exn:fail? void]) (delete-file p)))
         (episode-set-download! id #f #f)
         #t)))

;; One-click "understand this episode": download → transcribe → translate →
;; summarize as a single job; finished stages are skipped, so re-running
;; after a failure only pays for the missing pieces.
(define (domain:episode-pipeline id)
  (define e (episode-get id))
  (unless e (error 'episode-pipeline "no such episode: ~a" id))
  (job-start! (current-jobs) "pipeline" id
              (lambda (progress)
                (run-pipeline! (cfg!) e (lambda (p m) (progress p m)))
                (emit-event "notify" (tr (lang!) 'pipelined)))))

;; What a pipeline run would cost (sentence/char counts for the BYOK bill).
;; Returns a JSON object; empty string when the episode does not exist.
(define (domain:episode-estimate id)
  (define e (episode-get id))
  (if e
      (jsexpr->string (estimate-episode (cfg!) e))
      ""))

;; Mark played / unplayed. Unplayed also resets the position, matching what
;; a listener expects from "mark as new".
(define (domain:episode-set-done id done)
  (and (episode-get id)
       (let ([done? (member (string-trim done) '("1" "true"))])
         (episode-set-done! id done?)
         (unless done? (episode-set-position! id 0))
         #t)))

;; The episode to reopen at launch: whichever episode last saved a real
;; playback position. Empty row when there is nothing to resume.
(define (domain:resume-last)
  (define last (last-episode-get))
  (if last
      (let ([e (episode-get (hash-ref last 'episode-id))])
        (if e
            (list (hash-ref e 'feed-id)
                  (hash-ref e 'id)
                  (format "~a" (hash-ref e 'position-sec 0)))
            '()))
      '()))

;; Chapter marks for the slider (Podcasting 2.0 chapters JSON), cached on
;; disk; empty when the episode carries no chapters pointer.
(define (domain:episode-chapters id)
  (for/list ([c (in-list (chapters-load! id))])
    (list (format "~a" (hash-ref c 'start))
          (hash-ref c 'title ""))))

(define (domain:episode-transcript id)
  (define t (transcript-load id))
  (if t
      (let ([segs (hash-ref t 'segments '())]
            [trans (hash-ref t 'translation '())])
        (for/list ([s (in-list segs)] [i (in-naturals)])
          (list (format "~a" (hash-ref s 'start 0))
                (format "~a" (hash-ref s 'end 0))
                (hash-ref s 'text "")
                (if (< i (length trans)) (list-ref trans i) ""))))
      '()))

(define (domain:episode-summary id)
  (define t (transcript-load id))
  (define s (and t (summary-normalize (hash-ref t 'summary #f))))
  (if s
      (jsexpr->string s)
      ""))

(define (domain:position-save id seconds done)
  (and (episode-get id)
       (begin
         (episode-set-position! id (or (string->number seconds) 0))
         (episode-set-done! id (member (string-trim done) '("1" "true")))
         #t)))

;; ---- jobs -----------------------------------------------------------------------

(define (domain:job-status job-id)
  (define j (job-get (current-jobs) job-id))
  (if j (jsexpr->string j) ""))

;; Cancel sets the checkpoint flag and interrupts the job worker, so an
;; in-flight provider request is abandoned instead of leaving the job at
;; "cancelling" forever. The stage records "cancelled" and no further batch
;; is billed.
(define (domain:job-cancel job-id)
  (and (job-cancel! (current-jobs) job-id) #t))

;; ---- settings ----------------------------------------------------------------------

;; Settings rows for the host forms. `api-key` is always masked: a host
;; never needs the credential itself, and an old host that echoes the mask
;; back on save is a no-op rather than an accidental overwrite.
(define (settings-row key)
  (define c (config!)
        )
  (cond
    [(equal? key "api-key")
     (list key
           (if (config-api-configured? c) secret-value-mask "")
           (format "~a — stored in ~a, never synced"
                   (config-description 'api-key)
                   (config-secret-storage-label c)))]
    [else
     (list key
           (format "~a" (config-get c key))
           (config-description key))]))

(define (domain:settings-list)
  (for/list ([key (in-list (config-user-keys))])
    (settings-row key)))

;; Where the credential actually lives, so the UI can be honest about a
;; file fallback instead of calling every store "secure".
(define (domain:security-status)
  (define c (config!)
        )
  (define backend (config-secret-backend c))
  (jsexpr->string
   (hasheq 'backend (symbol->string backend)
           'label (config-secret-storage-label c)
           'secure (and (secret-backend-secure? backend) #t)
           'configured (and (config-api-configured? c) #t))))

;; Settings "Test connection": lists models without billing tokens.
(define (domain:ai-test)
  (jsexpr->string (probe-provider (cfg!))))

(define (domain:settings-set key value)
  (define c (config!))
  (unless (member key (config-keys))
    (error 'settings-set "unknown setting: ~a" key))
  ;; hosts echo every row settings-list gave them; if an internal key
  ;; still comes back (stale host build), swallowing it beats a contract
  ;; error pasted under a successful save
  (unless (member key (config-user-keys))
    #t)
  ;; The mask is a placeholder, not a new credential: an old host that
  ;; echoes every listed row back must not overwrite the real key with
  ;; bullets.
  (if (and (equal? key "api-key") (equal? value secret-value-mask))
      #t
      (begin
        (config-set! c key value)
        #t)))

;; ---- updates ---------------------------------------------------------------------------
;; Family pattern (docs/UPDATE.md): this backend verifies and downloads the
;; signed artifact; hosts own installation and the silent 4-hour throttle
;; (last-update-check config key). update-check returns a typed UpdateCheck
;; record so hosts never parse localized strings; start-download runs the
;; transfer on a backend worker thread and hosts poll update-state.

(define (update-check->fields result)
  (define (opt key) (nullable (hash-ref result key #f)))
  (list
   (hash-ref result 'status "error")
   (opt 'message)
   (hash-ref result 'currentVersion app-version)
   (opt 'availableVersion)
   (opt 'build)
   (opt 'publishedAt)
   (opt 'installer)
   (opt 'sizeBytes)))

;; Never raises: network/manifest failures surface as status "error" so a
;; headless check can't take the host down with it.
(define (domain:update-check)
  (with-handlers
      ([exn:fail?
        (lambda (e)
          (list "error" (nullable (exn-message e)) app-version
                       (void) (void) (void) (void) (void)))])
    (define result (upd:perform-check!))
    (when (equal? (hash-ref result 'status #f) "available")
      (emit-event "update-available" (hash-ref result 'availableVersion app-version)))
    (update-check->fields result)))

;; Runs on a backend worker thread; the host follows progress via
;; update-state. Never raises: failures surface through the state's phase.
(define (domain:start-download)
  (with-handlers
      ([exn:fail? (lambda (e) (upd:set-update-error! (exn-message e)))])
    (upd:start-download! (data-dir)))
  (void))

(define (domain:update-state)
  (define s (upd:update-state-snapshot))
  (list
   (hash-ref s 'phase "idle")
   (hash-ref s 'percent 0)
   (nullable (hash-ref s 'message #f))
   (nullable (hash-ref s 'downloadedPath #f))
   (nullable (hash-ref s 'availableVersion #f))))

(define (domain:open-releases)
  (emit-event "open-url" upd:releases-page)
  (void))

;; ---- lifecycle --------------------------------------------------------------------------

(define (init-runtime!)
  (ensure-data-dir!)
  (define mgr (make-config-manager))
  (define jobs (make-job-manager
                (lambda (job-id kind pct message)
                  (emit-event "job-progress" (list job-id kind (~a pct) message)))))
  (library-load!)
  (current-config mgr)
  (current-jobs jobs))

;; Direct host runtime: capture initialized parameters once; every request
;; and its worker threads inherit the same library/config/job context.
(define direct-lock (make-semaphore 1))
(define (start-direct! sink)
  (call-with-semaphore direct-lock
    (lambda ()
      (unless (unbox direct-context)
        (parameterize ([current-event-sink sink])
          (init-runtime!)
          (set-box! direct-context (current-parameterization)))))))

(define (direct-call name . args)
  (with-handlers ([exn:fail? (lambda (e) (values #f (exn-message e)))])
    (call-with-semaphore direct-lock
      (lambda ()
        (unless (unbox direct-context) (error 'direct-call "runtime not initialized"))
        (call-with-parameterization (unbox direct-context)
          (lambda ()
            (define result
              (case (if (symbol? name) name (string->symbol name))
                [(health) (apply domain:health args)]
                [(feed-add) (apply domain:feed-add args)]
                [(feed-remove) (apply domain:feed-remove args)]
                [(feed-list) (apply domain:feed-list args)]
                [(feed-refresh) (apply domain:feed-refresh args)]
                [(feed-refresh-all) (apply domain:feed-refresh-all args)]
                [(catalog-list) (apply domain:catalog-list args)]
                [(catalog-search) (apply domain:catalog-search args)]
                [(feed-peek) (apply domain:feed-peek args)]
                [(preview-audio) (apply domain:preview-audio args)]
                [(episode-list) (apply domain:episode-list args)]
                [(episode-recent) (apply domain:episode-recent args)]
                [(episode-download) (apply domain:episode-download args)]
                [(episode-transcribe) (apply domain:episode-transcribe args)]
                [(episode-translate) (apply domain:episode-translate args)]
                [(episode-summarize) (apply domain:episode-summarize args)]
                [(episode-remove-audio) (apply domain:episode-remove-audio args)]
                [(episode-pipeline) (apply domain:episode-pipeline args)]
                [(episode-estimate) (apply domain:episode-estimate args)]
                [(episode-set-done) (apply domain:episode-set-done args)]
                [(resume-last) (apply domain:resume-last args)]
                [(episode-chapters) (apply domain:episode-chapters args)]
                [(episode-transcript) (apply domain:episode-transcript args)]
                [(episode-summary) (apply domain:episode-summary args)]
                [(position-save) (apply domain:position-save args)]
                [(job-status) (apply domain:job-status args)]
                [(job-cancel) (apply domain:job-cancel args)]
                [(settings-list) (apply domain:settings-list args)]
                [(security-status) (apply domain:security-status args)]
                [(ai-test) (apply domain:ai-test args)]
                [(settings-set) (apply domain:settings-set args)]
                [(update-check) (apply domain:update-check args)]
                [(start-download) (apply domain:start-download args)]
                [(update-state) (apply domain:update-state args)]
                [(open-releases) (apply domain:open-releases args)]
                [else (error 'direct-call "unknown operation")]))
            ;; Domain operations return plain values, including ordered update DTO fields.
            (values result #f)))))))
