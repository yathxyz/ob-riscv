;;; ob-riscv.el --- Org Babel support for RISC-V assembly -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: CC0-1.0
;;
;; To the extent possible under law, this work has been dedicated to the
;; public domain under the terms of CC0 1.0 Universal. See LICENSE.txt.
;;
;; Copyright (C) 2024
;;
;; Author: Ioannis Eleftheriou <me@yath.xyz>
;; Keywords: literate programming, org, RISC-V
;; Version: 0.1
;;
;; This file is not part of GNU Emacs.
;;
;;; Commentary:
;;
;; Execute RISC-V assembly source blocks directly from Org documents.
;; Each block is assembled with a cross compiler and executed under
;; Spike using the proxy kernel (all configurable via header arguments
;; or customization variables).
;;
;;; Code:

(require 'subr-x)
(require 'seq)
(require 'ob)
(require 'ob-eval)

(add-to-list 'org-babel-tangle-lang-exts '("riscv" . "S"))

(defvar org-babel-default-header-args:riscv
  '((:results . "output replace")
    (:exports . "both"))
  "Default header arguments for RISC-V assembly blocks.")

(defgroup org-babel-riscv nil
  "Execute RISC-V assembly code blocks via Org Babel."
  :group 'org-babel)

(defcustom org-babel-riscv-assembler
  (or (getenv "OB_RISCV_ASSEMBLER") "riscv64-unknown-elf-gcc")
  "Assembler command used to turn source into an ELF binary."
  :type 'string
  :group 'org-babel-riscv)

(defcustom org-babel-riscv-assembler-flags
  '("-nostdlib" "-nostartfiles" "-static")
  "Default flags passed to the assembler command."
  :type '(repeat string)
  :group 'org-babel-riscv)

(defcustom org-babel-riscv-assembler-environment
  '(("NIX_HARDENING_DISABLE" . "relro bindnow"))
  "Environment variables applied when invoking the assembler.
Each entry is a cons cell (NAME . VALUE); VALUE may be nil to unset NAME."
  :type '(alist :key-type string :value-type (choice string (const nil)))
  :group 'org-babel-riscv)

(defcustom org-babel-riscv-ld-flags '()
  "Default linker flags passed alongside the assembler flags."
  :type '(repeat string)
  :group 'org-babel-riscv)

(defcustom org-babel-riscv-spike-command
  (or (getenv "OB_RISCV_SPIKE") "spike")
  "Spike command used to execute RISC-V binaries."
  :type 'string
  :group 'org-babel-riscv)

(defcustom org-babel-riscv-spike-flags '("--isa=rv64gc")
  "Flags passed to the spike command."
  :type '(repeat string)
  :group 'org-babel-riscv)

(defcustom org-babel-riscv-proxy-kernel
  (let ((value (getenv "OB_RISCV_PROXY_KERNEL")))
    (cond
     ((null value) "pk")
     ((string-empty-p value) "pk")
     ((string= value "none") nil)
     (t value)))
  "Proxy kernel used with spike.
Set to nil to omit the proxy kernel invocation entirely."
  :type '(choice (const :tag "Disabled" nil) string)
  :group 'org-babel-riscv)

(defun org-babel-riscv--normalize-args (value)
  "Turn VALUE into a list of arguments for command invocation."
  (cond
   ((null value) nil)
   ((keywordp value) nil)
   ((listp value) value)
   ((stringp value)
    (let ((trimmed (string-trim value)))
      (unless (string-empty-p trimmed)
        (split-string-and-unquote trimmed))))
   (t (list (format "%s" value)))))

(defun org-babel-riscv--merge-args (&rest args)
  "Merge ARGS into a single flat list while discarding nil values."
  (seq-reduce
   (lambda (acc part)
     (let ((normalized (org-babel-riscv--normalize-args part)))
       (if normalized
           (nconc acc (copy-sequence normalized))
         acc)))
   args
   nil))

(defun org-babel-riscv--format-command (command args)
  "Return a shell command string for COMMAND with ARGS."
  (mapconcat #'shell-quote-argument
             (cons command args)
             " "))

(defun org-babel-riscv--resolve-proxy-kernel (proxy)
  "Return an absolute path for PROXY or nil.
Raise a user error if PROXY names an executable that cannot be located."
  (cond
   ((null proxy) nil)
   ((and (stringp proxy) (string-empty-p proxy)) nil)
   (t
    (let* ((proxy-str (if (stringp proxy)
                          (string-trim proxy)
                        (format "%s" proxy))))
      (cond
       ((string-empty-p proxy-str) nil)
       ((file-name-absolute-p proxy-str) proxy-str)
       ((executable-find proxy-str))
       (t
        (user-error "Proxy kernel \"%s\" not found on PATH" proxy-str)))))))

(defun org-babel-riscv--write-source (body params processed-params)
  "Materialize BODY into a temporary file honoring PARAMS.
Return path to the temporary source file."
  (let* ((expanded (org-babel-expand-body:riscv body params processed-params))
         (src-file (org-babel-temp-file "ob-riscv-" ".S")))
    (with-temp-file src-file (insert expanded))
    src-file))

(defun org-babel-expand-body:riscv (body _params &optional _processed-params)
  "Return BODY unchanged for Org Babel's RISC-V backend."
  body)

(defun org-babel-prep-session:riscv (_session _params)
  "Signal that sessions are unsupported for RISC-V code blocks."
  (error "RISC-V sessions are not supported"))

(defun org-babel-riscv--call-assembler (src-file output-file params)
  "Invoke the assembler on SRC-FILE producing OUTPUT-FILE.
PARAMS is the processed parameter set."
  (let* ((assembler (or (cdr (assq :assembler params))
                        org-babel-riscv-assembler))
         (assembler-flags (org-babel-riscv--merge-args
                           org-babel-riscv-assembler-flags
                           (cdr (assq :assembler-flags params))))
         (ld-flags (org-babel-riscv--merge-args
                    org-babel-riscv-ld-flags
                    (cdr (assq :ld-flags params))))
         (command (org-babel-riscv--format-command
                   assembler
                   (append assembler-flags
                           ld-flags
                           (list "-o" output-file src-file)))))
    (let ((process-environment (copy-sequence process-environment)))
      (dolist (env org-babel-riscv-assembler-environment)
        (setenv (car env) (cdr env)))
      (org-babel-eval command ""))))

(defun org-babel-riscv--call-spike (elf-file params)
  "Execute ELF-FILE under spike using PARAMS."
  (let* ((spike (or (cdr (assq :spike params))
                    org-babel-riscv-spike-command))
         (spike-flags (org-babel-riscv--merge-args
                       org-babel-riscv-spike-flags
                       (cdr (assq :spike-flags params))))
         (proxy (cdr (assq :proxy-kernel params)))
         (proxy (if (eq proxy :none) nil proxy))
         (proxy (if (null proxy) org-babel-riscv-proxy-kernel proxy))
         (proxy (org-babel-riscv--resolve-proxy-kernel proxy))
         (args (append spike-flags
                       (when proxy (list proxy))
                       (list elf-file)))
         (command (org-babel-riscv--format-command spike args)))
    (org-babel-eval command "")))

(defun org-babel-riscv-table-or-string (results)
  "Coerce RESULTS into either an Org table or a string."
  (if (and results (string-match-p "^[ \t]*|" results))
      (org-babel-read (org-babel-trim results))
    (org-babel-trim results)))

(defun org-babel-execute:riscv (body params)
  "Execute a block of RISC-V assembly with BODY and PARAMS."
  (let* ((processed-params (org-babel-process-params params))
         (result-params (cdr (assq :result-params processed-params)))
         (result-type (cdr (assq :result-type processed-params)))
         (src-file (org-babel-riscv--write-source body params processed-params))
         (elf-file (org-babel-temp-file "ob-riscv-" ".elf")))
    (org-babel-riscv--call-assembler src-file elf-file processed-params)
    (let ((raw (org-babel-riscv--call-spike elf-file processed-params)))
      (org-babel-result-cond
        result-params
        (or raw "")
        (if (eq result-type 'value)
            (org-babel-riscv-table-or-string raw)
          (org-babel-trim raw))))))

(provide 'ob-riscv)
;;; ob-riscv.el ends here
