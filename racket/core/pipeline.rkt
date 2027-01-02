#lang racket/base

;; The AI pipeline: download → transcribe (ASR) → translate → summarize.
;; Runs inside jobs so the GUI and the CLI share one implementation; the
;; caller only supplies a progress sink.

(require json
         racket/file
         racket/format
         racket/list
         racket/path
         racket/port
         racket/string
         racket/system
         "config.rkt"
         "http.rkt"
         "library.rkt"
         "openai.rkt"
         "paths.rkt"
         "util.rkt")

;; Raised from the progress sink when the owning job was cancelled. It is an
;; exn:fail? so existing with-handlers still run, but the pipeline marks the
;; stage "cancelled" instead of "error" and re-raises.
(struct job-cancelled exn:fail (job-id) #:transparent)

;; Set in the job thread so an interrupt (break-thread) can be converted
;; into the same terminal "cancelled" state as a checkpoint cancel.
(define current-job-id (make-parameter ""))
(define current-job-cancelled? (make-parameter (lambda () #f)))

(define (check-cancelled!)
  (when ((current-job-cancelled?))
    (raise (job-cancelled "cancelled" (current-continuation-marks)
                          (current-job-id)))))

(provide cfg-snapshot
         ensure-audio!
         ensure-preview-audio!
         run-transcribe!
         transcribe-audio
         run-translate!
         run-summarize!
         run-pipeline!
         estimate-episode
         make-job-manager
         job-start!
         job-get
         job-cancel!
         job-cancelled?
         jobs-active?
         has-ffmpeg?
         asr-limit-bytes)

;; ---- config ----------------------------------------------------------------

;; Flattened settings for openai.rkt (symbol keys).
(define (cfg-snapshot mgr)
  (for/hash ([k (in-list (config-keys))])
    (values (string->symbol k) (config-get mgr k))))

;; ---- audio -------------------------------------------------------------------

(define (asr-limit-bytes) (* 24 1024 1024)) ; provider limit is 25 MiB; keep margin

(define (has-ffmpeg?)
  (and (find-executable-path "ffmpeg") #t))

(define (ext-of url)
  (define m (regexp-match #px"\\.([A-Za-z0-9]{2,5})(?:\\?|$)" url))
  (if m (string-downcase (format ".~a" (list-ref m 1))) ".mp3"))

;; Returns a local audio path for the episode, downloading if needed.
;; on-progress: (done total-or-#f)
(define (ensure-audio! episode on-progress)
  (define cached (hash-ref episode 'downloaded-path #f))
  (if (and cached (file-exists? cached))
      cached
      (let* ([id (hash-ref episode 'id)]
             [url (hash-ref episode 'enclosure-url)]
             [dest (audio-path id (ext-of url))])
        (ensure-audio-dir!)
        (define-values (code written)
          (http-download-file url dest on-progress))
        (unless (= code 200)
          (error 'ensure-audio! "download failed (~a): ~a" code url))
        (episode-set-download! id (path->string dest) written)
        (path->string dest))))

;; Try-before-subscribe playback: fetch an arbitrary enclosure into the
;; audio cache under a stable preview id and return the local path.
;; Idempotent — a cached preview never re-downloads. Nothing is written to
;; the library; the file is only reachable through the audio/ directory.
(define (ensure-preview-audio! enclosure-url)
  (define url (string-trim enclosure-url))
  (unless (non-empty-string? url)
    (error 'ensure-preview-audio! "empty enclosure url"))
  (define dest (audio-path (string-append "preview-" (stable-id url)) (ext-of url)))
  (ensure-audio-dir!)
  (unless (file-exists? dest)
    (define-values (code written)
      (http-download-file url dest))
    (unless (= code 200)
      (error 'ensure-preview-audio! "download failed (~a): ~a" code url)))
  (path->string dest))

;; Split audio into chunks with ffmpeg when it exceeds the ASR limit.
;; Returns (list of paths) — a single-element list when no split was needed.
(define (chunk-audio! cfg audio-path-string)
  (define size (file-size audio-path-string))
  (if (<= size (asr-limit-bytes))
      (list audio-path-string)
      (let ([ffmpeg (find-executable-path "ffmpeg")])
        (unless ffmpeg
          (error 'chunk-audio!
                 "audio is ~a MiB, over the ~a MiB ASR limit; install ffmpeg so PodLens can split it into chunks"
                 (quotient size 1048576)
                 (quotient (asr-limit-bytes) 1048576)))
        (define id (stable-id audio-path-string))
        (define dir (build-path (data-dir) "chunks" id))
        (make-directory* dir)
        (define ext-bytes (path-get-extension audio-path-string))
        (define ext (if ext-bytes (bytes->string/utf-8 ext-bytes) ".mp3"))
        (define pattern (build-path dir (string-append "chunk%03d" ext)))
        (define exit-code
          (system*/exit-code ffmpeg
                             "-y" "-hide_banner" "-loglevel" "error"
                             "-i" audio-path-string
                             "-f" "segment"
                             "-segment_time" (~a (hash-ref cfg 'asr-chunk-seconds 600))
                             "-c" "copy"
                             pattern))
        (unless (= exit-code 0)
          (error 'chunk-audio! "ffmpeg split failed (exit ~a)" exit-code))
        (sort
         (filter (lambda (p) (regexp-match #px"chunk[0-9]+\\." (path->string p)))
                 (directory-list dir #:build? #t))
         string<? #:key path->string))))

;; ---- ASR ---------------------------------------------------------------------

;; Speech-to-text over one audio file with no library state — the step
;; `transcribe` runs on a downloaded episode, also used by the CLI/MCP
;; `transcribe-file` entry for audio the library does not know. Splits the
;; file with ffmpeg when it exceeds the ASR limit and shifts each chunk's
;; segments onto the file timeline.
;; -> {language string, segments [{start end text}]}
;; on-chunk-done is called as (i n) after chunk i of n has been transcribed.
(define (transcribe-audio cfg audio-path-string
                          #:on-chunk-done [on-chunk-done void])
  (define chunks (chunk-audio! cfg audio-path-string))
  (define n-chunks (max 1 (length chunks)))
  (define-values (language all-segments final-offset)
    (for/fold ([language #f]
               [acc '()]
               [offset 0])
              ([chunk (in-list chunks)]
               [i (in-naturals)])
      (define result
        (transcribe-file cfg chunk
                         #:prompt "Podcast transcript. Use punctuation and real spelling for names."))
      (define segs (hash-ref result 'segments '()))
      (define shifted
        (for/list ([s (in-list segs)])
          (hasheq 'start (+ offset (hash-ref s 'start 0))
                  'end (+ offset (hash-ref s 'end 0))
                  'text (string-trim (hash-ref s 'text "")))))
      (on-chunk-done i n-chunks)
      ;; Next chunk's offset: advance by the last segment's end, or by the
      ;; chunk window when the chunk came back silent (e.g. music) — a silent
      ;; chunk still occupies its segment_time slot in the audio timeline.
      (values (hash-ref result 'language language)
              (append acc shifted)
              (+ offset
                 (if (null? segs)
                     (hash-ref cfg 'asr-chunk-seconds 600)
                     (inexact->exact (floor (hash-ref (last segs) 'end 0))))))))
  (hasheq 'language (or language "") 'segments all-segments 'duration-sec final-offset))

(define (run-transcribe! cfg episode on-progress)
  (define id (hash-ref episode 'id))
  (episode-set-status! id 'transcript-status "running")
  (with-handlers
      ([job-cancelled?
        (lambda (e)
          (episode-set-status! id 'transcript-status "cancelled" (exn-message e))
          (raise e))]
       [exn:break?
        (lambda (_e)
          (episode-set-status! id 'transcript-status "cancelled" "cancelled")
          (raise (job-cancelled "cancelled" (current-continuation-marks)
                                (current-job-id))))]
       [exn:fail?
        (lambda (e)
          (if ((current-job-cancelled?))
              (begin
                (episode-set-status! id 'transcript-status "cancelled" "cancelled")
                (raise (job-cancelled "cancelled" (current-continuation-marks)
                                      (current-job-id))))
              (begin
                (episode-set-status! id 'transcript-status "error" (exn-message e))
                (raise e))))])
    (define audio
      (ensure-audio!
       episode
       (lambda (d t)
         (define pct
           (if (and (number? t) (> t 0))
               (inexact->exact (floor (* 30 (/ (min d t) t))))
               0))
         (on-progress (+ 5 pct) "downloading audio"))))
    (on-progress 35 "audio ready")
    (define result
      (transcribe-audio
       cfg audio
       #:on-chunk-done
       (lambda (i n)
         (check-cancelled!)
         (on-progress (+ 35 (quotient (* 55 (add1 i)) n)) "transcribing"))))
    (define language (hash-ref result 'language))
    (define all-segments (hash-ref result 'segments))
    (when (null? all-segments)
      (error 'run-transcribe! "no speech segments recognized"))
    (transcript-save! id
                      (hasheq 'episode-id id
                              'language (or language "")
                              'segments all-segments
                              'translation '()
                              'target-lang ""
                              'summary #f
                              'asr-model (hash-ref cfg 'asr-model)
                              'chat-model (hash-ref cfg 'chat-model)
                              'updated-epoch (now-epoch)))
    (episode-set-status! id 'transcript-status "done")
    (on-progress 100 "transcript ready")
    (length all-segments)))

;; ---- translation ----------------------------------------------------------------

(define (target-name lang)
  (cond
    [(equal? lang "zh") "Simplified Chinese"]
    [(equal? lang "en") "English"]
    [else "English"]))

(define translate-batch-size 25)

(define (run-translate! cfg episode on-progress)
  (define id (hash-ref episode 'id))
  (define t (transcript-load id))
  (unless (and t (pair? (hash-ref t 'segments '())))
    (error 'run-translate! "no transcript for this episode yet — transcribe it first"))
  (episode-set-status! id 'transcript-status "running")
  (with-handlers
      ([job-cancelled?
        (lambda (e)
          (episode-set-status! id 'transcript-status "cancelled" (exn-message e))
          (raise e))]
       [exn:break?
        (lambda (_e)
          (episode-set-status! id 'transcript-status "cancelled" "cancelled")
          (raise (job-cancelled "cancelled" (current-continuation-marks)
                                (current-job-id))))]
       [exn:fail?
        (lambda (e)
          (if ((current-job-cancelled?))
              (begin
                (episode-set-status! id 'transcript-status "cancelled" "cancelled")
                (raise (job-cancelled "cancelled" (current-continuation-marks)
                                      (current-job-id))))
              (begin
                (episode-set-status! id 'transcript-status "error" (exn-message e))
                (raise e))))])
    (define segments (hash-ref t 'segments))
    (define lang (hash-ref cfg 'target-lang))
    (define batches
      (let loop ([xs segments] [acc '()])
        (if (null? xs)
            (reverse acc)
            (let-values ([(take rest) (split-at xs (min translate-batch-size (length xs)))])
              (loop rest (cons take acc))))))
    (define translations
      (for/fold ([acc '()])
                ([batch (in-list batches)]
                 [i (in-naturals)])
        (define numbered
          (string-join
           (for/list ([s (in-list batch)] [n (in-naturals 1)])
             (format "~a. ~a" n (hash-ref s 'text)))
           "\n"))
        (define prompt
          (format "Translate each numbered podcast transcript line into ~a. Keep personal and product names, technical terms and numbers accurate. Match the register of speech, not book language. Reply with JSON: {\"lines\": [\"translation for line 1\", ...]} with exactly ~a entries, same order, no commentary."
                  (target-name lang)
                  (length batch)))
        (define result (chat-completion-json cfg prompt numbered))
        (check-cancelled!)
        (define lines (hash-ref result 'lines #f))
        (unless (and (list? lines) (= (length lines) (length batch)))
          (error 'run-translate! "translation batch ~a returned wrong line count" (add1 i)))
        (on-progress (quotient (* 100 (add1 i)) (length batches)) "translating")
        (define acc* (append acc (map (lambda (s) (string-trim (format "~a" s))) lines)))
        ;; Persist after every batch: translation is billed per sentence, so a
        ;; failure late in a long episode must not cost the finished batches.
        (transcript-save! id
                          (hash-set* t
                                     'translation acc*
                                     'target-lang lang
                                     'updated-epoch (now-epoch)))
        acc*))
    (transcript-save! id
                      (hash-set* t
                                 'translation translations
                                 'target-lang lang
                                 'updated-epoch (now-epoch)))
    (episode-set-status! id 'transcript-status "done")
    (on-progress 100 "translation ready")
    (length translations)))

;; ---- summary ----------------------------------------------------------------------

(define (run-summarize! cfg episode on-progress)
  (define id (hash-ref episode 'id))
  (define t (transcript-load id))
  (unless (and t (pair? (hash-ref t 'segments '())))
    (error 'run-summarize! "no transcript for this episode yet — transcribe it first"))
  (episode-set-status! id 'summary-status "running")
  (with-handlers
      ([job-cancelled?
        (lambda (e)
          (episode-set-status! id 'summary-status "cancelled" (exn-message e))
          (raise e))]
       [exn:break?
        (lambda (_e)
          (episode-set-status! id 'summary-status "cancelled" "cancelled")
          (raise (job-cancelled "cancelled" (current-continuation-marks)
                                (current-job-id))))]
       [exn:fail?
        (lambda (e)
          (if ((current-job-cancelled?))
              (begin
                (episode-set-status! id 'summary-status "cancelled" "cancelled")
                (raise (job-cancelled "cancelled" (current-continuation-marks)
                                      (current-job-id))))
              (begin
                (episode-set-status! id 'summary-status "error" (exn-message e))
                (raise e))))])
    (on-progress 10 "preparing transcript")
    (define full-text
      (string-join (for/list ([s (in-list (hash-ref t 'segments))]) (hash-ref s 'text)) " "))
    (define max-chars
      (let ([v (hash-ref cfg 'max-transcript-chars 40000)])
        (if (number? v) v 40000)))
    (define text
      (if (<= (string-length full-text) max-chars)
          full-text
          (string-append
           (substring full-text 0 (inexact->exact (floor (* 0.6 max-chars))))
           "\n[… omitted for length …]\n"
           (substring full-text (- (string-length full-text) (inexact->exact (floor (* 0.35 max-chars))))))))
    (define lang (hash-ref cfg 'target-lang))
    (define prompt
      (format "You are a podcast analyst. Read the transcript and produce, in ~a, JSON: {\"tldr\": \"2-3 sentence overview\", \"key_points\": [{{\"text\": \"concrete takeaway\", \"start\": 12}}], \"quotes\": [{{\"text\": \"a short memorable quote in its original language\", \"translation\": \"the same quote in ~a\", \"start\": 12}}], \"topics\": [\"3-6 topic tags\"]}. Produce 5-8 key_points and at most 3 quotes; every start is the start time in seconds of the transcript sentence the point or quote is taken from. No commentary outside the JSON."
              (target-name lang) (target-name lang)))
    (on-progress 30 "summarizing")
    (define result (chat-completion-json cfg prompt text #:temperature 0.3))
    (check-cancelled!)
    (unless (and (hash? result) (hash-has-key? result 'tldr))
      (error 'run-summarize! "summary response missing 'tldr'"))
    (transcript-save! id
                      (hash-set* t
                                 'summary (summary-normalize
                                           (hasheq 'tldr (hash-ref result 'tldr "")
                                                   'key-points (hash-ref result 'key_points '())
                                                   'quotes (hash-ref result 'quotes '())
                                                   'topics (hash-ref result 'topics '())))
                                 'updated-epoch (now-epoch)))
    (episode-set-status! id 'summary-status "done")
    (on-progress 100 "summary ready")
    #t))

;; ---- one-click pipeline -----------------------------------------------------
;;
;; "Understand this episode" = download → transcribe → translate → summarize
;; as one job. Finished stages are skipped: a re-run after a failure pays
;; only for what is still missing, and a done episode costs nothing.

;; Returns the stage names that actually RAN (in order) — an empty list
;; means the episode was already fully understood and cost nothing.
(define (run-pipeline! cfg episode on-progress)
  (define id (hash-ref episode 'id))
  (define ran '())
  (define (slice from to)
    (lambda (p m)
      (on-progress (+ from (quotient (* (- to from) (min p 100)) 100)) m)))
  (let ([t (transcript-load id)])
    (unless (and t (pair? (hash-ref t 'segments '())))
      (run-transcribe! cfg episode (slice 0 45))
      (set! ran (cons 'transcribe ran))))
  (let ([t (transcript-load id)])
    (unless (and (pair? (hash-ref t 'translation '()))
                 (equal? (hash-ref t 'target-lang "")
                         (hash-ref cfg 'target-lang)))
      (run-translate! cfg (episode-get id) (slice 45 85))
      (set! ran (cons 'translate ran))))
  (let ([t (transcript-load id)])
    (unless (hash-ref t 'summary #f)
      (run-summarize! cfg (episode-get id) (slice 85 100))
      (set! ran (cons 'summarize ran))))
  (reverse ran))

;; What a "understand this episode" run would cost, for display before the
;; user commits. chars is the translate/summarize input size — the BYOK
;; bill is roughly proportional to it. transcript-known is #f before ASR:
;; sentence counts simply don't exist yet.
(define (estimate-episode cfg episode)
  (define id (hash-ref episode 'id))
  (define t (transcript-load id))
  (hasheq 'durationSec (hash-ref episode 'duration-sec #f)
          'transcriptKnown (and t (pair? (hash-ref t 'segments '())))
          'sentences (and t (length (hash-ref t 'segments '())))
          'chars
          (and t
               (for/sum ([s (in-list (hash-ref t 'segments '()))])
                 (string-length (hash-ref s 'text ""))))
          'targetLang (hash-ref cfg 'target-lang)
          'translated
          (and t
               (pair? (hash-ref t 'translation '()))
               (equal? (hash-ref t 'target-lang "") (hash-ref cfg 'target-lang))
               #t)
          'summarized (and t (hash-ref t 'summary #f) #t)))

;; ---- jobs ---------------------------------------------------------------------------

(struct job-manager (sem jobs emit!))

;; emit! is called as (emit! job-id kind pct message) whenever a running job
;; makes progress or changes state.
(define (make-job-manager emit!)
  (job-manager (make-semaphore 1) (make-hasheq) emit!))

(define (job-cancel-requested? mgr id)
  (with-lock (job-manager-sem mgr)
    (lambda ()
      (define j (hash-ref (job-manager-jobs mgr) id #f))
      (and j (hash-ref j 'cancel #f) #t))))

;; Ask a running job to stop. The job becomes terminal in the manager
;; immediately (so a host never sits at "cancelling"), the running stage is
;; marked cancelled, and any in-flight request is closed/interrupted as a
;; best effort. Late provider responses are discarded by check-cancelled!
;; before they can be written.
(define (mark-stage-cancelled! kind episode-id)
  (with-handlers ([exn:fail? void])
    (define episode (episode-get episode-id))
    (when episode
      (define (mark key)
        (episode-set-status! episode-id key "cancelled" "cancelled"))
      (cond
        [(equal? kind "transcribe") (mark 'transcript-status)]
        [(equal? kind "translate") (mark 'transcript-status)]
        [(equal? kind "summarize") (mark 'summary-status)]
        [(equal? kind "pipeline")
         (cond
           [(equal? (hash-ref episode 'summary-status "") "running")
            (mark 'summary-status)]
           [(equal? (hash-ref episode 'transcript-status "") "running")
            (mark 'transcript-status)])]))))

(define (job-cancel! mgr id)
  (define accepted
    (with-lock (job-manager-sem mgr)
      (lambda ()
        (define j (hash-ref (job-manager-jobs mgr) id #f))
        (and j
             (equal? (hash-ref j 'status) "running")
             (not (hash-ref j 'cancel #f))
             (begin
               (hash-set! j 'cancel #t)
               (hash-set! j 'status "cancelled")
               (hash-set! j 'message "cancelled")
               (list #t
                     (hash-ref j 'kind)
                     (hash-ref j 'episode-id)
                     (hash-ref j 'thread-box #f)
                     (hash-ref j 'request-custodian #f)
                     (hash-ref j 'cancel-hooks #f)))))))
  (when accepted
    (define kind (second accepted))
    (define episode-id (third accepted))
    (define thread-box (fourth accepted))
    (define request-custodian (fifth accepted))
    (define cancel-hooks (sixth accepted))
    (mark-stage-cancelled! kind episode-id)
    ((job-manager-emit! mgr) id kind 0 "cancelled")
    (when cancel-hooks
      (for ([hook (in-list (unbox cancel-hooks))])
        (with-handlers ([exn:fail? void]) (hook))))
    (when request-custodian (custodian-shutdown-all request-custodian))
    (when (and thread-box (unbox thread-box))
      (break-thread (unbox thread-box))))
  (and accepted #t))

(define (job-set! mgr id patch)
  (with-lock (job-manager-sem mgr)
    (lambda ()
      (hash-update! (job-manager-jobs mgr) id
                    ;; patch keys mutate j in place; hash-set! returns void, so
                    ;; the updater must return j itself, never the last set.
                    (lambda (j)
                      (if (and (equal? (hash-ref j 'status) "cancelled")
                               (hash-has-key? patch 'status)
                               (not (equal? (hash-ref patch 'status) "cancelled")))
                          j
                          (begin
                            (for ([k (in-hash-keys patch)])
                              (hash-set! j k (hash-ref patch k)))
                            j)))
                    (make-hasheq)))))

(define (job-start! mgr kind episode-id thunk)
  ;; Check-and-insert runs under the manager lock so two concurrent RPCs
  ;; cannot both start jobs for the same episode (transcribe + translate at
  ;; once would race the episode row and the transcript file).
  (define started
    (with-lock (job-manager-sem mgr)
      (lambda ()
        (define busy?
          (for/or ([j (in-hash-values (job-manager-jobs mgr))])
            (and (equal? (hash-ref j 'episode-id) episode-id)
                 (equal? (hash-ref j 'status) "running"))))
        (if busy?
            #f
            (let* ([id (stable-id (format "~a|~a|~a"
                                          kind episode-id (current-inexact-milliseconds)))]
                   [j (make-hasheq (list (cons 'kind kind)
                                         (cons 'episode-id episode-id)
                                         (cons 'status "running")
                                         (cons 'pct 0)
                                         (cons 'cancel #f)
                                         (cons 'thread-box (box #f))
                                         (cons 'request-custodian (make-custodian))
                                         (cons 'cancel-hooks (box '()))
                                         (cons 'message "")
                                         (cons 'started (now-epoch))))])
              (hash-set! (job-manager-jobs mgr) id j)
              (cons id j))))))
  (unless started
    (error 'job-start! "another job is already running for this episode"))
  (define id (car started))
  (define job (cdr started))
  (define (progress pct [message ""])
    (when (job-cancel-requested? mgr id)
      (raise (job-cancelled "cancelled" (current-continuation-marks) id)))
    (job-set! mgr id (hasheq 'pct pct 'message message))
    ((job-manager-emit! mgr) id kind pct message))
  (define worker
    (thread
     (lambda ()
       (parameterize ([current-job-id id]
                      [current-request-custodian
                       (hash-ref job 'request-custodian)]
                      [current-cancel-hooks (hash-ref job 'cancel-hooks)]
                      [current-job-cancelled?
                       (lambda () (job-cancel-requested? mgr id))])
         (with-handlers
             ([job-cancelled?
               (lambda (e)
                 (job-set! mgr id (hasheq 'status "cancelled" 'message "cancelled"))
                 ((job-manager-emit! mgr) id kind 0 "cancelled"))]
              [exn:break?
               (lambda (_e)
                 (job-set! mgr id (hasheq 'status "cancelled" 'message "cancelled"))
                 ((job-manager-emit! mgr) id kind 0 "cancelled"))]
              [exn:fail?
               (lambda (e)
                 (job-set! mgr id (hasheq 'status "error" 'message (exn-message e)))
                 ((job-manager-emit! mgr) id kind 100 (exn-message e)))])
           ;; A cancel that landed between job-start! and this thread's
           ;; first instruction must still terminate through the handlers.
           (when (job-cancel-requested? mgr id)
             (raise (job-cancelled "cancelled" (current-continuation-marks) id)))
           (thunk progress)
           ;; A cancel request that landed after the final progress sink but
           ;; before the thunk returned still wins over "done".
           (if (job-cancel-requested? mgr id)
               (begin
                 (job-set! mgr id (hasheq 'status "cancelled" 'message "cancelled"))
                 ((job-manager-emit! mgr) id kind 0 "cancelled"))
               (begin
                 (job-set! mgr id (hasheq 'status "done" 'pct 100))
                 ((job-manager-emit! mgr) id kind 100 ""))))))))
  (job-set! mgr id (hasheq 'thread-box (box worker)))
  id)

;; status as jsexpr: {id kind episode-id status pct message}
(define (job-get mgr id)
  (define j (hash-ref (job-manager-jobs mgr) id #f))
  (and j
       (hasheq 'id id
               'kind (hash-ref j 'kind)
               'episode-id (hash-ref j 'episode-id)
               'status (hash-ref j 'status)
               'pct (hash-ref j 'pct)
               'message (hash-ref j 'message))))

(define (jobs-active? mgr)
  (for/or ([j (in-hash-values (job-manager-jobs mgr))])
    (equal? (hash-ref j 'status) "running")))
