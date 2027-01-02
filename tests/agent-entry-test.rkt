#lang racket/base

;; Agent entry contract (issue #102): the one-shot CLI `transcribe-file`
;; command and the stdio MCP server drive the same ASR core over a fixed
;; audio fixture against a local fake provider, so the JSON they answer is
;; deterministic. Also pinned: the operation table is what the doc says,
;; the BYOK key never reaches any output, and the MCP server exits cleanly
;; on stdin EOF.

(require json
         rackunit
         racket/file
         racket/list
         racket/port
         racket/runtime-path
         racket/string
         racket/tcp
         (file "../racket/core/config.rkt")
         (file "../racket/core/library.rkt")
         (file "../racket/core/secrets.rkt")
         (file "../racket/operations.rkt"))

(define-runtime-path here ".")
(define repo-root (build-path here ".."))
(define fixture (build-path here "fixtures" "beep.mp3"))

(define data-dir (path->string (make-temporary-file "podlens-agent~a" 'directory)))
(void (putenv "PODLENS_DATA_DIR" data-dir))
(void (putenv "PODLENS_SECRET_BACKEND" "file"))
(void (library-load!))

;; ---- fake ASR provider ------------------------------------------------------

(define (asr-response)
  (jsexpr->bytes
   (hasheq 'text "hello world"
           'language "en"
           'segments (list (hasheq 'id 0 'start 0.0 'end 1.5 'text "Hello world.")
                           (hasheq 'id 1 'start 1.5 'end 3.0 'text "This is a test.")))))

(define (http-ok body)
  (bytes-append
   (string->bytes/utf-8
    (format "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ~a\r\nConnection: close\r\n\r\n"
            (bytes-length body)))
   body))

(define seen-auth-headers '())

(define (handle in out)
  (with-handlers ([exn:fail? void])
    (define request-line (read-line in 'return-linefeed))
    (define path
      (and (string? request-line)
           (third (regexp-match #px"^([A-Z]+) ([^ ]+) HTTP" request-line))))
    (define content-length
      (let loop ([n 0])
        (define line (read-line in 'return-linefeed))
        (cond
          [(eof-object? line) n]
          [(equal? line "") n]
          [else
           (when (regexp-match? #px"(?i:authorization:)" line)
             (set! seen-auth-headers (cons line seen-auth-headers)))
           (define m (regexp-match #px"(?i:content-length:) *([0-9]+)" line))
           (loop (if m (string->number (second m)) n))])))
    (when (and content-length (> content-length 0))
      (read-bytes content-length in))
    (write-bytes (if (equal? path "/v1/audio/transcriptions")
                     (http-ok (asr-response))
                     (http-ok #"{\"error\":{\"message\":\"not found\"}}"))
                out)
    (close-output-port out)
    (close-input-port in)))

(define listener #f)
(define port #f)
(for ([p (in-range 18632 18732)] #:unless port)
  (with-handlers ([exn:fail? void])
    (set! listener (tcp-listen p 16 #t "127.0.0.1"))
    (set! port p)))
(define server-thread
  (thread
   (lambda ()
     (let loop ()
       (define-values (in out) (tcp-accept listener))
       (thread (lambda () (handle in out)))
       (loop)))))

(define the-key "sk-test-key-must-not-leak-0123456789")
(define mgr (make-config-manager))
(void (config-set! mgr 'api-base (format "http://127.0.0.1:~a/v1" port)))
(void (config-set! mgr 'api-key the-key))

;; ---- subprocess helpers -------------------------------------------------------

(define racket-path (find-executable-path "racket"))
(define cli-path (path->string (simplify-path (build-path repo-root "racket" "cli.rkt"))))
(define mcp-path (path->string (simplify-path (build-path repo-root "racket" "mcp.rkt"))))

(define (child-env)
  (define envs (environment-variables-copy (current-environment-variables)))
  (environment-variables-set! envs #"PODLENS_DATA_DIR" (string->bytes/utf-8 data-dir))
  (environment-variables-set! envs #"PODLENS_SECRET_BACKEND" #"file")
  envs)

(define (run-cli . args)
  (define-values (child stdout stdin stderr)
    (parameterize ([current-environment-variables (child-env)])
      (apply subprocess #f #f #f racket-path cli-path args)))
  (close-output-port stdin)
  (define out (port->string stdout))
  (define err (port->string stderr))
  (close-input-port stdout)
  (close-input-port stderr)
  (subprocess-wait child)
  (values (subprocess-status child) out err))

(define (normalize v)
  (if (hash? v)
      (for/hasheq ([(k x) (in-hash v)] #:unless (member k (list 'path "path" 'audio "audio" 'dataDir "dataDir")))
        (values k (normalize x)))
      v))

;; ---- tests --------------------------------------------------------------------

(test-case "operations table renders the committed doc"
  (define (lf s) (string-replace s "\r\n" "\n"))
  (check-equal? (string-trim (lf (file->string (build-path repo-root "docs" "AGENT-OPERATIONS.md"))))
                (string-trim (lf (operations->markdown)))
                "docs/AGENT-OPERATIONS.md drifted from racket/operations.rkt; regenerate it")
  (check-equal? (map (lambda (t) (hash-ref t 'name)) (mcp-tools))
                '("podlens_list" "podlens_episodes" "podlens_transcribe_file" "podlens_estimate" "podlens_show"
                  "podlens_find" "podlens_config" "podlens_operations")))

(test-case "transcribe-file answers a deterministic transcript and never the key"
  (define-values (code out err) (run-cli "--json" "transcribe-file" (path->string fixture)))
  (check-equal? code 0 (string-append err " | stdout: " out))
  (define js (with-input-from-string (string-trim out) read-json))
  (check-true (hash-ref js 'ok))
  (check-equal? (hash-ref js 'command) "transcribe-file")
  (check-equal? (hash-ref js 'language) "en")
  (check-equal? (hash-ref js 'segments)
                (list (hasheq 'start 0.0 'end 1.5 'text "Hello world.")
                      (hasheq 'start 1.5 'end 3.0 'text "This is a test.")))
  ;; the key reached the provider (Authorization header) and nothing else
  (check-true (and (pair? seen-auth-headers)
                   (string-contains? (car seen-auth-headers) the-key)))
  (check-false (string-contains? out the-key))
  (check-false (string-contains? err the-key))
  ;; --output writes the same document to a file and prints a receipt
  (define tmp (make-temporary-file "podlens-transcript-~a.json"))
  (dynamic-wind
    void
    (lambda ()
      (define-values (code2 out2 _) (run-cli "--json" "transcribe-file" (path->string fixture)
                                             "--output" (path->string tmp)))
      (check-equal? code2 0)
      (define receipt (with-input-from-string (string-trim out2) read-json))
      (check-equal? (hash-ref receipt 'segments) 2)
      (define on-disk (with-input-from-file tmp read-json))
      (check-equal? (hash-ref on-disk 'language) "en")
      (check-false (string-contains? (file->string tmp) the-key)))
    (lambda () (delete-file tmp))))

(test-case "transcribe-file rejects bad usage with the documented exit codes"
  (define-values (c1 o1 e1) (run-cli "--json" "transcribe-file"))
  (check-equal? c1 2)
  (check-false (hash-ref (with-input-from-string (string-trim o1) read-json) 'ok))
  (define-values (c2 o2 e2) (run-cli "--json" "transcribe-file" "/nonexistent/audio.mp3"))
  (check-equal? c2 1)
  (define j2 (with-input-from-string (string-trim o2) read-json))
  (check-false (hash-ref j2 'ok))
  (check-true (string-contains? (hash-ref j2 'error) "not found")))

(test-case "config output masks the BYOK key"
  (define-values (code out _) (run-cli "--json" "config"))
  (check-equal? code 0)
  (check-false (string-contains? out the-key))
  (define js (with-input-from-string (string-trim out) read-json))
  (check-equal? (hash-ref (hash-ref js 'config) 'api-key) secret-value-mask))

;; ---- MCP over stdio -------------------------------------------------------------

(define (mcp-session messages)
  ;; messages: list of jsexpr to send; returns (exit-code list-of-parsed-replies)
  (define-values (child stdout stdin stderr)
    (parameterize ([current-environment-variables (child-env)])
      (subprocess #f #f #f racket-path mcp-path)))
  (for ([m (in-list messages)])
    (write-json m stdin)
    (newline stdin))
  (flush-output stdin)
  (close-output-port stdin)
  (define out (port->string stdout))
  (define err (port->string stderr))
  (close-input-port stdout)
  (close-input-port stderr)
  (subprocess-wait child)
  (values (subprocess-status child)
          (for/list ([line (in-list (string-split out "\n"))] #:when (non-empty-string? line))
            (with-input-from-string line read-json))
          err))

(test-case "MCP: initialize, tools/list, tools/call, errors, EOF"
  (define-values (code replies err)
    (mcp-session
     (list (hasheq 'jsonrpc "2.0" 'id 1 'method "initialize" 'params (hasheq))
           (hasheq 'jsonrpc "2.0" 'method "notifications/initialized")
           (hasheq 'jsonrpc "2.0" 'id 2 'method "tools/list")
           (hasheq 'jsonrpc "2.0" 'id 3 'method "tools/call"
                   'params (hasheq 'name "podlens_operations" 'arguments (hasheq 'args '())))
           (hasheq 'jsonrpc "2.0" 'id 4 'method "tools/call"
                   'params (hasheq 'name "podlens_config" 'arguments (hasheq 'args '())))
           (hasheq 'jsonrpc "2.0" 'id 5 'method "tools/call"
                   'params (hasheq 'name "podlens_transcribe_file"
                                   'arguments (hasheq 'args (list (path->string fixture)))
                                   '_meta (hasheq 'progressToken "t1")))
           (hasheq 'jsonrpc "2.0" 'id 6 'method "tools/call"
                   'params (hasheq 'name "podlens_no_such_tool" 'arguments (hasheq 'args '())))
           (hasheq 'jsonrpc "2.0" 'id 7 'method "bogus/method"))))
  (check-equal? code 0 "stdin EOF ends the server with exit 0")
  (define by-id
    (for/hash ([r (in-list replies)] #:when (hash-has-key? r 'id))
      (values (hash-ref r 'id) r)))
  (define init (hash-ref by-id 1))
  (check-equal? (hash-ref (hash-ref init 'result) 'protocolVersion) "2024-11-05")
  (define tools (map (lambda (t) (hash-ref t 'name)) (hash-ref (hash-ref (hash-ref by-id 2) 'result) 'tools)))
  (check-not-false (member "podlens_transcribe_file" tools))
  (define ops (hash-ref (hash-ref (hash-ref by-id 3) 'result) 'structuredContent))
  (check-true (hash-ref ops 'ok))
  (check-true (pair? (hash-ref ops 'operations)))
  (define r4 (hash-ref (hash-ref by-id 4) 'result))
  (check-false (hash-ref r4 'isError #f) (jsexpr->string r4))
  (define cfg (hash-ref r4 'structuredContent))
  (check-false (string-contains? (jsexpr->string cfg) the-key))
  (check-equal? (hash-ref (hash-ref cfg 'config) 'api-key) secret-value-mask)
  (define r5 (hash-ref (hash-ref by-id 5) 'result))
  (check-false (hash-ref r5 'isError #f) (jsexpr->string r5))
  (define tr (hash-ref r5 'structuredContent))
  (check-equal? (hash-ref tr 'language) "en")
  (check-equal? (map (lambda (s) (hash-ref s 'text)) (hash-ref tr 'segments))
                '("Hello world." "This is a test."))
  ;; progress notifications arrived between the call and its reply
  (define progress
    (filter (lambda (r) (equal? (hash-ref r 'method #f) "notifications/progress")) replies))
  (check-true (pair? progress))
  (check-equal? (hash-ref (hash-ref (car progress) 'params) 'progressToken) "t1")
  (check-equal? (hash-ref (hash-ref by-id 6) 'error) (hasheq 'code -32602 'message "unknown tool podlens_no_such_tool"))
  (check-equal? (hash-ref (hash-ref (hash-ref by-id 7) 'error) 'code) -32601)
  (check-false (string-contains? err the-key)))

(test-case "MCP: a request without id gets no reply"
  (define-values (code replies _) (mcp-session (list (hasheq 'jsonrpc "2.0" 'method "ping"))))
  (check-equal? code 0)
  (check-equal? replies '()))

(kill-thread server-thread)
(tcp-close listener)
