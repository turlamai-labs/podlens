#lang racket/base

;; PodLens domain JSON adapter.
;; The independent domain contract defines argument types, positional
;; record fields and optional values. The production Glaze host dispatches
;; directly to domain.rkt.
;; JSON names and DTO shapes remain compatible with existing clients.

(require glaze/api      ; exn:fail:glaze:bad-param — message passes both carriers
         json
         racket/file
         racket/match
         racket/runtime-path
         racket/string)

(provide rpc-spec
         rpc-names
         json->wire
         wire->json
         rpc/json)

(define-runtime-path schema-path "domain-contract.json")

(define schema
  (call-with-input-file schema-path read-json))

(define record-table
  (for/hash ([r (in-list (hash-ref schema 'records))])
    (values (hash-ref r 'name) r)))

(define rpc-table
  (for/hash ([r (in-list (hash-ref schema 'rpcs))])
    (values (hash-ref r 'name) r)))

(define (rpc-names)
  (sort (hash-keys rpc-table) string<?))

(define (rpc-spec name)
  (hash-ref rpc-table name
            (lambda () (error 'rpc/json "unknown RPC: ~a" name))))

;; ---- identifier mapping -------------------------------------------------
;; Schema names are kebab-case (list-id, show-completed); the web DTOs are
;; camelCase (listId, showCompleted). The mapping is mechanical and total.

(define (kebab->camel s)
  (define parts (string-split s "-"))
  (string-append*
   (cons (car parts)
         (for/list ([p (in-list (cdr parts))])
           (if (zero? (string-length p))
               ""
               (string-append (string-upcase (substring p 0 1))
                              (substring p 1)))))))

(define (camel->kebab s)
  (regexp-replace* #rx"([A-Z])" s
                   (lambda (m) (string-append "-" (string-downcase m)))))

(module+ test
  (require rackunit)
  (check-equal? (kebab->camel "list-id") "listId")
  (check-equal? (kebab->camel "show-completed") "showCompleted")
  (check-equal? (kebab->camel "id") "id")
  (check-equal? (camel->kebab "listId") "list-id")
  (check-equal? (camel->kebab "showCompleted") "show-completed")
  (for ([r (in-list (hash-ref schema 'rpcs))])
    (for ([a (in-list (hash-ref r 'arguments))])
      (check-equal? (camel->kebab (kebab->camel (hash-ref a 'name)))
                    (hash-ref a 'name)))))

;; ---- JSON -> wire --------------------------------------------------------

(define (json->wire v t)
  (match (hash-ref t 'kind)
    ["scalar"
     (match (hash-ref t 'name)
       ["Void" (void)]
       ["Any" v]
       ["Int64"
        (unless (exact-integer? v)
          (error 'rpc/json "expected integer, got: ~e" v))
        v]
       ["Bool"
        (unless (boolean? v)
          (error 'rpc/json "expected boolean, got: ~e" v))
        v]
       ["String"
        (unless (string? v)
          (error 'rpc/json "expected string, got: ~e" v))
        v]
       [other (error 'rpc/json "unsupported scalar type: ~a" other)])]
    ["optional"
     ;; Only JSON null means absent — #f and 0 are real values.
     (if (eq? v 'null)
         (void)
         (json->wire v (hash-ref t 'element)))]
    ["list"
     (unless (list? v)
       (error 'rpc/json "expected array, got: ~e" v))
     (for/list ([x (in-list v)])
       (json->wire x (hash-ref t 'element)))]
    ["record"
     (unless (hash? v)
       (error 'rpc/json "expected object for record ~a, got: ~e"
              (hash-ref t 'name) v))
     (define rec (hash-ref record-table (hash-ref t 'name)))
     (for/list ([f (in-list (hash-ref rec 'fields))])
       (define key (string->symbol (kebab->camel (hash-ref f 'name))))
       (json->wire (hash-ref v key 'null) (hash-ref f 'type)))]
    [kind (error 'rpc/json "unsupported type kind: ~a" kind)]))

;; ---- wire -> JSON --------------------------------------------------------

(define (wire->json v t)
  (match (hash-ref t 'kind)
    ["scalar"
     (match (hash-ref t 'name)
       ["Void" 'null]
       ["Any" (if (void? v) 'null v)]
       [else (if (void? v) 'null v)])]
    ["optional"
     (if (void? v) 'null (wire->json v (hash-ref t 'element)))]
    ["list"
     (for/list ([x (in-list v)])
       (wire->json x (hash-ref t 'element)))]
    ["record"
     (define rec (hash-ref record-table (hash-ref t 'name)))
     (define fields (hash-ref rec 'fields))
     (unless (= (length fields) (length v))
       (error 'rpc/json "record ~a: wire arity ~a != schema arity ~a"
              (hash-ref t 'name) (length v) (length fields)))
     (for/hash ([f (in-list fields)] [x (in-list v)])
       (values (string->symbol (kebab->camel (hash-ref f 'name)))
               (wire->json x (hash-ref f 'type))))]
    [kind (error 'rpc/json "unsupported type kind: ~a" kind)]))

;; ---- one RPC call, JSON in / JSON out ------------------------------------
;; The domain dispatcher is injected by backend/main.rkt so the codec
;; remains loadable without starting the application runtime.

(define domain-call-box (box #f))

(define (set-domain-call! proc)
  (set-box! domain-call-box proc))

(provide set-domain-call!)

(define (rpc/json name args)
  (define spec (rpc-spec name))
  (define wire-args
    (for/list ([a (in-list (hash-ref spec 'arguments))])
      (define key (string->symbol (kebab->camel (hash-ref a 'name))))
      (json->wire (hash-ref args key 'null) (hash-ref a 'type))))
  (define call (unbox domain-call-box))
  (unless call
    (error 'rpc/json "Domain dispatcher not started"))
  (define-values (result err) (apply call name wire-args))
  (when err
    ;; The engine's message is the user-facing message (save-lifecycle
    ;; contract: the backend's message at the form, never a generic one).
    ;; glaze answers plain exns with a generic "internal error" on both
    ;; carriers; bad-param is the framework's typed channel whose message
    ;; reaches the page (HTTP 400 / native invalid-args), as glaze's own
    ;; dialog routes use it. The transport code classifies, the engine
    ;; message informs.
    (raise (exn:fail:glaze:bad-param (format "~a" err) (current-continuation-marks))))
  (wire->json result (hash-ref spec 'result)))