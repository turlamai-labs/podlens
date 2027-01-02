#lang racket/base

;; PodLens MCP server — stdio JSON-RPC 2.0 (newline-delimited) over the same
;; Racket core the desktop app and the CLI use. Long-running tools report
;; `notifications/progress`; stdin EOF ends the process with exit 0.
;;
;;   racket racket/mcp.rkt
;;
;; Methods: initialize · ping · tools/list · tools/call · notifications/*
;; Errors: -32700 bad JSON · -32600 not a request · -32601 unknown method
;;         -32602 bad params / unknown tool. A tool that fails answers a
;;         normal result with isError=true and a readable message — never the
;;         BYOK key, which `config` masks before anything is printed.

(require json
         racket/match
         racket/port
         racket/string
         "cli.rkt"
         "core/config.rkt"
         "core/library.rkt"
         "core/paths.rkt"
         "core/pipeline.rkt"
         "operations.rkt"
         "version.rkt")

(provide mcp-handle
         mcp-tools
         tool->command)

(define protocol-version "2024-11-05")

;; ---- messages ----------------------------------------------------------------

(define (send out obj)
  (write-json obj out)
  (newline out)
  (flush-output out))

(define (ok id payload) (hasheq 'jsonrpc "2.0" 'id id 'result payload))
(define (rpc-error id code message)
  (hasheq 'jsonrpc "2.0" 'id id 'error (hasheq 'code code 'message message)))
(define (null-id) (json-null))

(define args-schema
  (hasheq 'type "object"
          'properties (hasheq 'args (hasheq 'type "array" 'items (hasheq 'type "string")
                                           'description "positional arguments, same order as the CLI"))
          'required '("args")))

(define (tools-list)
  (for/list ([t (in-list (mcp-tools))])
    (hasheq 'name (hash-ref t 'name)
            'description (format "~a — inputs: ~a → ~a [~a]"
                                 (hash-ref t 'description)
                                 (hash-ref t 'inputs)
                                 (hash-ref t 'output)
                                 (hash-ref t 'permission))
            'inputSchema args-schema)))

;; MCP tool name -> CLI command symbol (see operations.rkt).
;; string keys: equal-based hash (hasheq would compare strings by identity)
(define tool->command
  (hash "podlens_list" 'list
          "podlens_episodes" 'episodes
          "podlens_show" 'show
          "podlens_find" 'find
          "podlens_estimate" 'estimate
          "podlens_config" 'config))

;; ---- tool execution ----------------------------------------------------------

;; Run a CLI command with JSON output captured. Returns (exit-code json-text).
(define (run-cli command args)
  (define o (open-output-string))
  (define code (parameterize ([stdout-json? #t] [current-output-port o])
                 (command args)))
  (values code (string-trim (get-output-string o))))

(define (tool-result out id payload)
  (send out (ok id (hasheq 'content (list (hasheq 'type "text"
                                               'text (jsexpr->string payload)))
                              'structuredContent payload))))

(define (tool-failure out id message)
  (send out (ok id (hasheq 'content (list (hasheq 'type "text" 'text message))
                            'isError #t))))

(define (progress! out token pct message)
  (when token
    (send out (hasheq 'jsonrpc "2.0"
                      'method "notifications/progress"
                      'params (hasheq 'progressToken token 'progress pct 'total 100 'message message)))))

(define (call-tool out id name args progress-token)
  (define raw-args (if (and (hash? args) (list? (hash-ref args 'args #f))) (hash-ref args 'args) '()))
  (define arg-list (map (lambda (a) (format "~a" a)) raw-args))
  (with-handlers ([exn:fail? (lambda (e) (tool-failure out id (exn-message e)))])
    (cond
      [(equal? name "podlens_operations")
       (tool-result out id (hasheq 'ok #t 'command "operations" 'operations (agent-operations)))]
      [(equal? name "podlens_transcribe_file")
       (cond
         [(not (= 1 (length arg-list)))
          (tool-failure out id "podlens_transcribe_file takes exactly one argument: the audio file path")]
         [else
          (define audio (car arg-list))
          (if (not (file-exists? audio))
              (tool-failure out id (format "audio file not found: ~a" audio))
              (let ()
                (define result
                  (transcribe-audio (cfg-snapshot (config!)) audio
                                    #:on-chunk-done
                                    (lambda (i n)
                                      (progress! out progress-token (quotient (* 100 (add1 i)) n)
                                                 "transcribing"))))
                (tool-result out id (hasheq 'ok #t
                                        'command "transcribe-file"
                                        'audio audio
                                        'language (hash-ref result 'language)
                                        'segments (hash-ref result 'segments)))))])]
      [(hash-ref tool->command name #f)
       =>
       (lambda (command-symbol)
         (define-values (code text) (run-cli (hash-ref commands command-symbol) arg-list))
         (define payload (with-input-from-string text read-json))
         (if (zero? code)
             (tool-result out id payload)
             (send out (ok id (hasheq 'content (list (hasheq 'type "text" 'text text))
                                       'isError #t)))))]
      [else (send out (rpc-error id -32602 (format "unknown tool ~a" name)))])))

;; ---- dispatch ----------------------------------------------------------------

;; Handle one decoded message. Notifications get no answer.
(define (mcp-handle msg out)
  (define request? (and (hash? msg) (hash-has-key? msg 'method)))
  (define id (and (hash? msg) (hash-ref msg 'id (null-id))))
  (cond
    [(not request?)
     (when (and (hash? msg) (hash-has-key? msg 'id))
       (send out (rpc-error id -32600 "not a JSON-RPC request")))]
    [else
     (define method (hash-ref msg 'method))
     (define params (hash-ref msg 'params (hasheq)))
     (cond
       [(string-prefix? (format "~a" method) "notifications/") (void)]
       [(not (hash-has-key? msg 'id)) (void)]
       [(equal? method "initialize")
        (send out (ok id (hasheq 'protocolVersion protocol-version
                                 'capabilities (hasheq 'tools (hasheq 'listChanged #f))
                                 'serverInfo (hasheq 'name "podlens" 'version app-version))))]
       [(equal? method "ping") (send out (ok id (hasheq)))]
       [(equal? method "tools/list") (send out (ok id (hasheq 'tools (tools-list))))]
       [(equal? method "tools/call")
        (define name (hash-ref params 'name #f))
        (define meta (hash-ref params '_meta (hasheq)))
        (if (not (string? name))
            (send out (rpc-error id -32602 "tools/call needs params.name"))
            ;; call-tool reports tool failures itself; this is only the
            ;; safety net for a bug in the server, and it keeps the id.
            (with-handlers ([exn:fail?
                             (lambda (e) (send out (rpc-error id -32603 (exn-message e))))])
              (call-tool out id name (hash-ref params 'arguments (hasheq))
                         (hash-ref meta 'progressToken #f))))]
       [else (send out (rpc-error id -32601 (format "unknown method ~a" method)))])]))

(module+ main
  (ensure-data-dir!)
  (cli-config (make-config-manager))
  (library-load!)
  (define out (current-output-port))
  (let loop ()
    (define line (read-line))
    (cond
      [(eof-object? line) (exit 0)]
      [(regexp-match? #px"^\\s*$" line) (loop)]
      [else
       (with-handlers ([exn:fail? (lambda (e)
                                    (send out (rpc-error (null-id) -32700 (exn-message e))))])
         (mcp-handle (with-input-from-string line read-json) out))
       (loop)])))
