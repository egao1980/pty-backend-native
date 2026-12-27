(defsystem "pty-backend-native"
  :version "0.3.0"
  :description "pty-protocol backend: forkpty-style spawn on Unix, ConPTY on Windows (small C library)"
  :author "Nikolai Matiushev"
  :license "MIT"
  :defsystem-depends-on ("asdf-native")
  :depends-on ((:version "pty-protocol" "0.2.0") "cffi" "uiop" "trivial-garbage")
  :serial t
  :pathname "src"
  :components ((:file "package")
               ;; $PTY_CL_NATIVE, native/ (overlay), lib/<os>-<arch>/ (checkout)
               (:native-library "pty-cl")
               (:file "ffi")
               (:file "backend"))
  :in-order-to ((test-op (test-op "pty-backend-native/tests")))
  ;; Overlays: lib/<os>-<arch>/ per platform, from the :native-library components.
  :properties (:cl-repo (:provides ("pty-backend-native"))))

(defsystem "pty-backend-native/tests"
  :depends-on ("pty-backend-native" "bordeaux-threads" (:version "rove" "0.15.1") (:version "rove-fixtures" "0.1.2"))
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "backend-test"))
  :perform (test-op (o c)
             (unless (symbol-call :rove :run c)
               (error "tests failed for ~A" (component-name c)))))
