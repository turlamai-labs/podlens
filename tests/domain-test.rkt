#lang racket/base

(require json rackunit racket/file racket/list racket/match racket/path
         racket/string racket/tcp
         (prefix-in domain: "../racket/domain.rkt"))

(define scratch (make-temporary-file "podlens-domain-~a" 'directory))
(putenv "PODLENS_DATA_DIR" (path->string scratch))
;; Never touch a real OS vault in tests.
(putenv "PODLENS_SECRET_BACKEND" "file")
(domain:start-direct! (lambda (_event) (void)))
(define (call-rpc name . arguments)
  (apply domain:direct-call name arguments))

;; ---- fake feed server -------------------------------------------------------
;; Serves one RSS feed with two episodes and their audio, so feed-peek and
;; preview-audio run over real HTTP with no network. racket/tcp has no
;; listener-port accessor; probe for a free port instead.

(define fake-listener #f)
(define fake-port #f)
(for ([p (in-range 18632 18692)] #:unless fake-port)
  (with-handlers ([exn:fail? void])
    (set! fake-listener (tcp-listen p 4 #t "127.0.0.1"))
    (set! fake-port p)))
(when fake-listener
  (define feed-xml
    (string->bytes/utf-8
     (format
      (string-append
       "<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>Peeked</title>"
       "<author>Author</author>"
       "<item><title>New</title><pubDate>Tue, 04 Jul 2023 08:00:00 +0000</pubDate>"
       "<enclosure url=\"http://127.0.0.1:~a/audio.mp3\" type=\"audio/mpeg\"/></item>"
       "<item><title>Old</title><pubDate>Mon, 03 Jul 2023 08:00:00 +0000</pubDate>"
       "<enclosure url=\"http://127.0.0.1:~a/audio2.mp3\" type=\"audio/mpeg\"/></item>"
       "</channel></rss>")
      fake-port fake-port)))
  (define audio-bytes (make-bytes 4096 66))
  (define (fake-handle in out)
    (with-handlers ([exn:fail? void])
      (define request-line (read-line in 'return-linefeed))
      (define path (and (string? request-line)
                        (second (regexp-match #px"^GET ([^ ]+) HTTP" request-line))))
      (define body (cond [(equal? path "/feed.xml") feed-xml]
                         [(member path '("/audio.mp3" "/audio2.mp3")) audio-bytes]
                         [else #"missing"]))
      (write-bytes
       (bytes-append
        (string->bytes/utf-8
         (format "HTTP/1.1 200 OK\r\nContent-Length: ~a\r\nConnection: close\r\n\r\n"
                 (bytes-length body)))
        body)
       out)
      (close-output-port out)
      (close-input-port in)))
  (thread
   (lambda ()
     (let loop ()
       (with-handlers ([exn:fail? void])
         (define-values (in out) (tcp-accept fake-listener))
         (thread (lambda () (fake-handle in out))))
       (loop)))))

(define (fake-url path) (format "http://127.0.0.1:~a~a" fake-port path))

(dynamic-wind
 void
 (lambda ()
   (define-values (health health-error) (call-rpc "health"))
   (check-false health-error)
   (check-true (regexp-match? #rx"^podlens [0-9]" health))

   (define-values (rows rows-error) (call-rpc "settings-list"))
   (check-false rows-error)
   (check-true
    (for/or ([row (in-list rows)]) (equal? (car row) "chat-model")))
   ;; internal keys never surface, and echoing one back is swallowed
   ;; instead of erroring after the user's fields were already saved (#20)
   (check-false
    (for/or ([row (in-list rows)]) (equal? (car row) "last-update-check")))
   (define-values (ignored ignore-error)
     (call-rpc "settings-set" "last-update-check" "0"))
   (check-false ignore-error)
   (check-equal? ignored #t)

   (define-values (saved save-error)
     (call-rpc "settings-set" "chat-model" "acceptance-model"))
   (check-false save-error)
   (check-equal? saved #t)
   (define config (call-with-input-file (build-path scratch "config.json") read-json))
   (check-equal? (hash-ref config 'chat-model) "acceptance-model")

   ;; The credential never crosses the wire and never lands in config.json.
   (define-values (saved-key key-error)
     (call-rpc "settings-set" "api-key" "sk-domain-secret"))
   (check-false key-error)
   (check-equal? saved-key #t)
   (define-values (masked-rows masked-error) (call-rpc "settings-list"))
   (check-false masked-error)
   (define key-row (for/first ([row (in-list masked-rows)]
                               #:when (equal? (car row) "api-key"))
                     row))
   (check-not-false key-row)
   (check-equal? (list-ref key-row 1) "••••••••")
   (define config-after-key
     (call-with-input-file (build-path scratch "config.json") read-json))
   (check-false (hash-has-key? config-after-key 'api-key))
   (check-true (hash-has-key? config-after-key 'api-key-ref))

   ;; Echoing the mask back (old host save loops) is a no-op, not a write.
   (define-values (mask-echo mask-echo-error)
     (call-rpc "settings-set" "api-key" "••••••••"))
   (check-false mask-echo-error)
   (check-equal? mask-echo #t)
   (define config-after-echo
     (call-with-input-file (build-path scratch "config.json") read-json))
   (check-true (hash-has-key? config-after-echo 'api-key-ref))

   (define-values (security-json security-error) (call-rpc "security-status"))
   (check-false security-error)
   (define security (string->jsexpr security-json))
   (check-true (hash-ref security 'configured))
   (check-equal? (hash-ref security 'backend) "file")

   (define-values (cancelled cancel-error) (call-rpc "job-cancel" "no-such-job"))
   (check-false cancel-error)
   (check-equal? cancelled #f)

   ;; ---- preview: feed-peek + preview-audio ---------------------------------
   ;; Peeking and previewing must leave the library untouched: feed-list
   ;; stays empty after both.
   (when fake-listener
     (define-values (peek peek-error) (call-rpc "feed-peek" (fake-url "/feed.xml")))
     (check-false peek-error)
     (check-equal? (length peek) 2)
     (check-equal? (list-ref (car peek) 0) "Peeked")
     (check-equal? (list-ref (car peek) 4) "New")
     (check-true (string-contains? (list-ref (car peek) 3) "/audio.mp3"))

     (define-values (audio audio-error) (call-rpc "preview-audio" (list-ref (car peek) 3)))
     (check-false audio-error)
     (check-true (file-exists? audio))
     (check-true (string-contains? audio "preview-"))

     (define-values (feeds _) (call-rpc "feed-list"))
     (check-equal? feeds '()))
   )
 (lambda ()
   (when fake-listener (tcp-close fake-listener))
   (delete-directory/files scratch)))
