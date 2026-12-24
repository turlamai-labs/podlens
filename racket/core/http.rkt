#lang racket/base

;; Minimal HTTP(S) client over net/http-client: byte GETs, JSON POSTs,
;; streamed downloads with progress, and multipart uploads (ASR). Redirects
;; are followed manually so every hop keeps the User-Agent the feeds/CDNs
;; and the GitHub API require.

(require net/http-client
         json
         racket/file
         racket/format
         racket/list
         racket/match
         racket/port
         racket/path
         racket/string)

(provide current-request-custodian
         current-cancel-hooks
         register-cancel-hook!
         http-get-bytes
         http-get-string
         http-post-json-bytes
         http-post-bytes
         http-download-file
         split-url
         http-user-agent
         headers->strings
         content-length-or-#f
         status-code)

(define http-user-agent "PodLens/1.0 (+https://github.com/turlamai-labs/podlens)")

;; Job-scoped custodian for sockets only. Closing it on cancel unblocks a
;; read without closing the job's file ports (status/transcript writes).
(define current-request-custodian (make-parameter #f))

;; Per-job list of functions that close the current connection. Closing the
;; socket from the cancelling RPC thread is the portable way to unblock a
;; recv; custodian/thread interrupts alone did not on Windows.
(define current-cancel-hooks (make-parameter #f))

(define (register-cancel-hook! thunk)
  (define box (current-cancel-hooks))
  (when box (set-box! box (cons thunk (unbox box)))))

(define (request-custodian)
  (or (current-request-custodian) (current-custodian)))

;; ---- URL splitting (no net/url dependency; feeds are plain http(s)) ------

;; → (values ssl? host port path)
(define (split-url u)
  (define m
    (regexp-match #rx"^https?://([^/:?#]+)(:([0-9]+))?(/[^?#]*)?(\\?.*)?$" u))
  (unless m
    (raise-argument-error 'split-url "absolute http(s) URL" u))
  (define ssl? (string-prefix? u "https://"))
  (define host (list-ref m 1))
  (define port
    (cond
      [(list-ref m 3) (string->number (list-ref m 3))]
      [ssl? 443]
      [else 80]))
  (define path
    (string-append
     (or (list-ref m 4) "/")
     (or (list-ref m 5) "")))
  (values ssl? host port path))

;; ---- request core ----------------------------------------------------------

;; header lines arrive as byte strings; normalize once
(define (headers->strings headers)
  (map (lambda (h) (if (bytes? h) (bytes->string/utf-8 h) h)) headers))

(define (header-value headers name)
  (define m
    (findf (lambda (h)
             (regexp-match (format "(?i:^~a:)" (regexp-quote name)) h))
           headers))
  (and m
       (string-trim
        (second (regexp-match (format "(?i:^~a:\\s*(.*)$)" (regexp-quote name)) m)))))

(define (content-length-or-#f headers)
  (define v (header-value headers "content-length"))
  (and v (string->number (string-trim v))))

;; One request, no redirects. → (values status headers body-bytes)
;;
;; Bodies are read to EOF with Connection: close. Some podcast CDNs (NPR)
;; advertise a wrong Content-Length and keep streaming past it — trusting
;; the header truncated large feeds mid-document.
(define (request-once method url-string headers [data #f])
  (define-values (ssl? host port path) (split-url url-string))
  (define conn
    (parameterize ([current-custodian (request-custodian)])
      (http-conn-open host #:ssl? ssl? #:port port)))
  (define all-headers
    (append (list (format "User-Agent: ~a" http-user-agent)
                  "Accept: */*"
                  "Connection: close")
            headers))
  (define (close-conn)
    (with-handlers ([exn:fail? void]) (http-conn-close! conn)))
  (register-cancel-hook! close-conn)
  ;; dynamic-wind so an interrupt (job cancellation) closes the socket even
  ;; when http-conn-sendrecv! is blocked waiting for the provider.
  (dynamic-wind
   void
   (lambda ()
     (define-values (status resp-headers body-port)
       (if data
           (http-conn-sendrecv! conn path
                                #:method method
                                #:headers all-headers
                                #:data data)
           (http-conn-sendrecv! conn path
                                #:method method
                                #:headers all-headers)))
     (define resp-headers* (headers->strings resp-headers))
     (define body (port->bytes body-port))
     (close-input-port body-port)
     (values (status-code status) resp-headers* body))
   close-conn))

;; status line like "HTTP/1.1 200 OK" → 200
(define (status-code status)
  (define s (if (bytes? status) (bytes->string/utf-8 status) status))
  (define m (regexp-match #px"HTTP/[0-9.]+ +([0-9]+)" s))
  (and m (string->number (second m))))

;; GET with up to 8 redirects. A 30x that points back at the SAME url is a
;; transient "retry me" (Podscribe's attribution edge does this under load),
;; so it is retried a few times with a beat in between and does not spend
;; the cross-host hop budget. → (values code headers body-bytes)
(define redirect-hop-limit 8)
(define same-url-retry-limit 8)

(define (http-get-bytes url-string [extra-headers '()])
  (let loop ([url url-string] [hops 0] [same-url-retries 0])
    (define-values (code headers body)
      (request-once "GET" url extra-headers))
    (if (and (member code '(301 302 303 307 308)) (< hops redirect-hop-limit))
        (let ([location (header-value headers "location")])
          (unless location
            (error 'http-get-bytes "redirect without Location from ~a" url))
          (if (and (string=? location url) (< same-url-retries same-url-retry-limit))
              (begin
                (sleep 0.3)
                (loop url hops (add1 same-url-retries)))
              (loop location (add1 hops) 0)))
        (values code headers body))))

(define (http-get-string url-string [extra-headers '()])
  (define-values (code headers body) (http-get-bytes url-string extra-headers))
  (values code headers (bytes->string/utf-8 body)))

;; POST a JSON body. → (values status headers body-bytes)
(define (http-post-bytes url-string body content-type headers)
  (request-once "POST" url-string
                (append (list (format "Content-Type: ~a" content-type)) headers)
                body))

(define (http-post-json-bytes url-string json-bytes headers)
  (http-post-bytes url-string json-bytes "application/json" headers))

;; Stream a download to dest-path. on-progress is called as
;; (on-progress done-bytes total-bytes-or-#f) at most every 256 KiB.
;; Returns (values code bytes-written). Raises on network failure only;
;; non-200 responses still write nothing and return the code.
(define (http-download-file url-string dest-path [on-progress (lambda (_a _b) (void))])
  ;; Stage on the destination filesystem. A cancelled or failed request
  ;; must never expose partial bytes under the final cache/installer name.
  (define dest (path->complete-path dest-path))
  (define tmp (make-temporary-file "podlens-download-~a.part" #f (path-only dest)))
  (dynamic-wind
   void
   (lambda ()
     (define-values (code written)
       (http-download-to-temp url-string tmp on-progress))
     (when (equal? code 200)
       (rename-file-or-directory tmp dest #t))
     (values code written))
   (lambda ()
     (when (file-exists? tmp) (delete-file tmp)))))

(define (http-download-to-temp url-string dest-path on-progress)
  ;; release assets answer with a 30x to their CDN — chase up to
  ;; redirect-hop-limit hops, mirroring http-get-bytes; a 30x back to the
  ;; same url (Podscribe's attribution edge) is retried, not chased
  (let download-loop ([url url-string] [hops 0] [same-url-retries 0])
    (define-values (ssl? host port path) (split-url url))
    (define conn
      (parameterize ([current-custodian (request-custodian)])
        (http-conn-open host #:ssl? ssl? #:port port)))
    (define (close-conn)
      (with-handlers ([exn:fail? void]) (http-conn-close! conn)))
    (register-cancel-hook! close-conn)
    (dynamic-wind
     void
     (lambda ()
       (define-values (status resp-headers body-port)
         (http-conn-sendrecv! conn path
                              #:method "GET"
                              #:headers (list (format "User-Agent: ~a" http-user-agent)
                                              "Accept: */*"
                                              "Connection: close")))
       (define code (status-code status))
       (define resp-headers-strs (headers->strings resp-headers))
       (cond
         [(and (member code '(301 302 303 307 308)) (< hops redirect-hop-limit))
          (define location (header-value resp-headers-strs "location"))
          (close-input-port body-port)
          (with-handlers ([exn:fail? void]) (http-conn-close! conn))
          (unless location
            (error 'http-download-file "redirect without Location from ~a" url))
          (if (and (string=? location url) (< same-url-retries same-url-retry-limit))
              (begin
                (sleep 0.3)
                (download-loop url hops (add1 same-url-retries)))
              (download-loop location (add1 hops) 0))]
         [else
          (download-into! conn code resp-headers-strs body-port dest-path on-progress)]))
     close-conn)))

(define (download-into! conn code resp-headers-strs body-port dest-path on-progress)
  (define total (content-length-or-#f resp-headers-strs))
  (define written 0)
  (define last-reported 0)
  (if (not (= code 200))
      (begin (close-input-port body-port)
             (with-handlers ([exn:fail? void]) (http-conn-close! conn))
             (values code 0))
      (begin
        ;; binary mode is load-bearing: a text-mode port on Windows turns
        ;; every 0x0A into 0x0D 0x0A, which would corrupt downloads (audio,
        ;; update archives) and fail every byte-exact checksum
        (with-output-to-file dest-path
          (lambda ()
            (let copy ([chunk (read-bytes 262144 body-port)])
              (unless (eof-object? chunk)
                (write-bytes chunk)
                (set! written (+ written (bytes-length chunk)))
                (when (or (>= (- written last-reported) 262144)
                          (and total (>= written total)))
                  (set! last-reported written)
                  (on-progress written total))
                (copy (read-bytes 262144 body-port)))))
          #:exists 'truncate
          #:mode 'binary)
        (close-input-port body-port)
        (with-handlers ([exn:fail? void]) (http-conn-close! conn))
        (when (and (exact-nonnegative-integer? total) (< written total))
          (error 'http-download-file "incomplete download: received ~a of ~a bytes" written total))
        (when (> written last-reported)
          (on-progress written total))
        (values code written))))
