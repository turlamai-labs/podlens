#lang racket/base

;; Config validation and persistence against a temp data dir.

(require json
         rackunit
         racket/file
         racket/string
         (file "../racket/core/config.rkt")
         (file "../racket/core/paths.rkt")
         (file "../racket/core/secrets.rkt"))

(putenv "PODLENS_DATA_DIR" (path->string (make-temporary-file "podlens-test~a" 'directory)))
;; Never touch a real OS vault in tests.
(putenv "PODLENS_SECRET_BACKEND" "file")

(define mgr (make-config-manager))

(test-case "defaults"
  (check-equal? (config-get mgr 'api-base) "https://api.openai.com/v1")
  (check-equal? (config-get mgr 'target-lang) "zh")
  (check-equal? (config-get mgr 'asr-model) "whisper-1")
  (check-equal? (config-get mgr 'appearance) "system")
  (check-equal? (config-get mgr 'follow-transcript) "true"))

(test-case "set + persist"
  (config-set! mgr 'api-key "sk-test")
  (config-set! mgr 'target-lang "en")
  ;; a fresh manager sees the same values (file-backed)
  (define mgr2 (make-config-manager))
  (check-equal? (config-get mgr2 'api-key) "sk-test")
  (check-equal? (config-get mgr2 'target-lang) "en"))

(test-case "validation"
  (check-exn exn:fail:contract? (lambda () (config-set! mgr 'target-lang "fr")))
  (check-exn exn:fail:contract? (lambda () (config-set! mgr 'appearance "blue")))
  (check-equal? (config-set! mgr 'appearance "dark") "dark")
  (check-equal? (config-set! mgr 'follow-transcript "no") "false")
  (check-exn exn:fail:contract? (lambda () (config-set! mgr 'no-such-key "x")))
  (check-exn exn:fail:contract? (lambda () (config-set! mgr 'max-transcript-chars "not-a-number")))
  (check-exn exn:fail:contract? (lambda () (config-set! mgr 'max-transcript-chars "-1")))
  (check-equal? (config-set! mgr 'check-updates-enabled "yes") "true")
  (check-equal? (config-set! mgr 'check-updates-enabled "0") "false")
  ;; 0 must satisfy the number contract: the declared default of the
  ;; internal last-update-check used to fail its own validation and host
  ;; settings loops surfaced that as a spurious save error (#20)
  (check-equal? (config-set! mgr 'last-update-check "0") "0"))

(test-case "internal keys stay off the settings surface"
  ;; hosts echo every listed row back on save; internal bookkeeping keys
  ;; must not be listed (and a stray write to them is a no-op upstream)
  (check-false (member "last-update-check" (config-user-keys)))
  (check-not-false (member "chat-model" (config-user-keys))))

(test-case "api configured predicate"
  (config-set! mgr 'api-key "")
  (check-false (config-api-configured? mgr))
  (config-set! mgr 'api-key "sk-test")
  (check-true (config-api-configured? mgr)))

(test-case "the API key never lands in config.json"
  (config-set! mgr 'api-key "sk-very-secret")
  (define raw (file->string (config-path)))
  (check-false (string-contains? raw "sk-very-secret"))
  (check-true (string-contains? raw "api-key-ref"))
  (check-equal? (config-get mgr 'api-key) "sk-very-secret")
  ;; hosts read the mask, not the credential
  (check-equal? (config-set! mgr 'api-key "sk-next") "••••••••")
  (check-equal? (config-get mgr 'api-key) "sk-next"))

(test-case "legacy plaintext keys migrate on first open"
  (define dir (path->string (make-temporary-file "podlens-migrate~a" 'directory)))
  (define config-file (build-path dir "config.json"))
  (call-with-output-file config-file
    (lambda (out) (write-json (hasheq 'api-key "sk-legacy" 'chat-model "gpt-4o-mini") out))
    #:exists 'replace)
  (parameterize ([current-directory (current-directory)])
    (define old-data (getenv "PODLENS_DATA_DIR"))
    (putenv "PODLENS_DATA_DIR" dir)
    (dynamic-wind
      void
      (lambda ()
        (define migrated (make-config-manager config-file))
        (check-equal? (config-get migrated 'api-key) "sk-legacy")
        (define raw (file->string config-file))
        (check-false (string-contains? raw "sk-legacy"))
        (check-true (string-contains? raw "api-key-ref")))
      (lambda () (putenv "PODLENS_DATA_DIR" old-data)))))

(test-case "removing the key really removes it"
  (config-set! mgr 'api-key "sk-remove-me")
  (config-set! mgr 'api-key "")
  (check-false (config-api-configured? mgr))
  (check-equal? (config-get mgr 'api-key) "")
  (define raw (file->string (config-path)))
  (check-false (string-contains? raw "api-key-ref"))
  (check-false (string-contains? raw "sk-remove-me")))

(test-case "failed config commit preserves old key and cleans replacement"
  (config-set! mgr 'api-key "synthetic-original")
  (define original (file->bytes (config-path)))
  (define before (directory-list (secrets-dir)))
  ;; The atomic writer stages config.json.tmp; a directory at that path
  ;; causes a deterministic failure on all platforms, even under admin.
  (define blocker (string->path (string-append (path->string (config-path)) ".tmp")))
  (dynamic-wind
    (lambda () (make-directory blocker))
    (lambda ()
      (check-exn exn:fail? (lambda () (config-set! mgr 'api-key "synthetic-replacement")))
      (check-equal? (file->bytes (config-path)) original)
      (check-equal? (config-get mgr 'api-key) "synthetic-original")
      (check-equal? (directory-list (secrets-dir)) before)
      (check-exn exn:fail? (lambda () (config-set! mgr 'api-key "")))
      (check-equal? (file->bytes (config-path)) original)
      (check-equal? (config-get mgr 'api-key) "synthetic-original"))
    (lambda () (delete-directory blocker)))
  (config-set! mgr 'api-key "")
  (check-false (config-api-configured? mgr)))

(test-case "failed plaintext migration retains original config"
  (define dir (make-temporary-file "podlens-rollback~a" 'directory))
  (define old-data (getenv "PODLENS_DATA_DIR"))
  (dynamic-wind
    (lambda () (putenv "PODLENS_DATA_DIR" (path->string dir)))
    (lambda ()
      (define config-file (config-path))
      (call-with-output-file config-file
        (lambda (out) (write-json (hasheq 'api-key "synthetic-legacy") out)))
      (define original (file->bytes config-file))
      (make-directory (build-path dir "config.json.tmp"))
      (check-exn exn:fail? (lambda () (make-config-manager)))
      (check-equal? (file->bytes config-file) original)
      (check-equal? (directory-list (secrets-dir)) '()))
    (lambda ()
      (putenv "PODLENS_DATA_DIR" old-data)
      (delete-directory/files dir))))

;; Exercise the real Windows vault only with disposable synthetic accounts.
(when (eq? (system-type 'os) 'windows)
  (test-case "Windows migrates legacy file to isolated native credentials"
    (define dir (make-temporary-file "podlens-native~a" 'directory))
    (define other (make-temporary-file "podlens-other~a" 'directory))
    (define old-data (getenv "PODLENS_DATA_DIR"))
    (define native-ref #f)
    (dynamic-wind
      (lambda () (putenv "PODLENS_DATA_DIR" (path->string dir)))
      (lambda ()
        (define legacy (make-config-manager))
        (config-set! legacy 'api-key "synthetic-native-key")
        (define old-ref (hash-ref (call-with-input-file (config-path) read-json) 'api-key-ref))
        (parameterize ([secret-backend-override 'wincred])
          (define migrated (make-config-manager))
          (set! native-ref (hash-ref (call-with-input-file (config-path) read-json) 'api-key-ref))
          (check-not-equal? native-ref old-ref)
          (check-equal? (config-secret-backend migrated) 'wincred)
          (check-equal? (config-get migrated 'api-key) "synthetic-native-key")
          (check-false (secret-load old-ref 'file))
          (dynamic-wind
            (lambda () (putenv "PODLENS_DATA_DIR" (path->string other)))
            (lambda () (check-false (secret-load native-ref 'wincred)))
            (lambda () (putenv "PODLENS_DATA_DIR" (path->string dir))))
          (config-set! migrated 'api-key "")
          (check-false (secret-load native-ref 'wincred))
          (check-false (config-api-configured? (make-config-manager)))))
      (lambda ()
        (putenv "PODLENS_DATA_DIR" (path->string dir))
        (dynamic-wind
          void
          (lambda () (when native-ref (secret-delete! native-ref 'wincred)))
          (lambda ()
            (putenv "PODLENS_DATA_DIR" old-data)
            (delete-directory/files dir)
            (delete-directory/files other)))))))

(when (eq? (system-type 'os) 'windows)
  (test-case "Windows migrates real DPAPI ciphertext to native vault"
    (define dir (make-temporary-file "podlens-dpapi~a" 'directory))
    (define old-data (getenv "PODLENS_DATA_DIR"))
    (define native-ref #f)
    (dynamic-wind
      (lambda () (putenv "PODLENS_DATA_DIR" (path->string dir)))
      (lambda ()
        (define old-ref (secret-ref))
        (parameterize ([secret-backend-override 'dpapi])
          (check-equal? (secret-store! old-ref "synthetic-dpapi-key") 'dpapi))
        (define encrypted (build-path (secrets-dir) (string-append old-ref ".dpapi")))
        (check-true (file-exists? encrypted))
        (check-false (string-contains? (file->string encrypted) "synthetic-dpapi-key"))
        (call-with-output-file (config-path)
          (lambda (out)
            (write-json (hasheq 'api-key-ref old-ref 'api-key-store "dpapi") out)))
        (parameterize ([secret-backend-override 'wincred])
          (define migrated (make-config-manager))
          (set! native-ref (hash-ref (call-with-input-file (config-path) read-json) 'api-key-ref))
          (check-not-equal? native-ref old-ref)
          (check-equal? (config-secret-backend migrated) 'wincred)
          (check-equal? (config-get migrated 'api-key) "synthetic-dpapi-key")
          (check-false (file-exists? encrypted))
          (config-set! migrated 'api-key "")
          (check-false (secret-load native-ref 'wincred))))
      (lambda ()
        (dynamic-wind
          void
          (lambda () (when native-ref (secret-delete! native-ref 'wincred)))
          (lambda ()
            (putenv "PODLENS_DATA_DIR" old-data)
            (delete-directory/files dir)))))))
