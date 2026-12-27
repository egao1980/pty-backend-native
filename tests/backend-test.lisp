(in-package #:pty-backend-native/tests)

;;; Real children on a real pty. Unix tests use /bin/sh; Windows uses cmd.exe,
;;; whose ConPTY output also carries VT setup sequences, so Windows checks
;;; search for text rather than compare bytes. On Windows Server 2022, ConPTY
;;; drops the last frame of a client that exits immediately after writing,
;;; so the Windows commands linger a moment (ping) before exiting.

(defun octets (s) (map '(vector (unsigned-byte 8)) #'char-code s))

(defun text (octets)
  (map 'string #'code-char octets))

(defun read-all (pty &key (timeout 5))
  "Read until EOF (or TIMEOUT seconds) → a string."
  (let ((deadline (+ (get-internal-real-time) (* timeout internal-time-units-per-second)))
        (out (make-string-output-stream)))
    (loop for chunk = (pp:pty-read pty :timeout 0.2)
          while chunk
          do (write-string (text chunk) out)
          until (> (get-internal-real-time) deadline))
    (get-output-stream-string out)))

(defun read-until (pty needle &key (timeout 5))
  "Read until NEEDLE shows up → everything read, or NIL on timeout/EOF."
  (let ((deadline (+ (get-internal-real-time) (* timeout internal-time-units-per-second)))
        (seen ""))
    (loop for chunk = (pp:pty-read pty :timeout 0.2)
          while chunk
          do (setf seen (concatenate 'string seen (text chunk)))
             (when (search needle seen) (return seen))
          until (> (get-internal-real-time) deadline))))

(deftest backend-installed
  (ok (typep pp:*pty-backend* 'pn:native-backend)))

#-windows
(progn
  (deftest output-and-exit-code
    (pp:with-pty (p '("sh" "-c" "printf hello; exit 7"))
      (ok (search "hello" (read-all p)))
      (ok (equal (multiple-value-list (pp:pty-wait p :timeout 5)) '(7 nil)))
      (ng (pp:pty-alive-p p))))

  (deftest child-sees-a-tty
    (pp:with-pty (p '("sh" "-c" "test -t 0 && test -t 1 && printf tty"))
      (ok (search "tty" (read-all p)))))

  (deftest initial-size
    (pp:with-pty (p '("sh" "-c" "stty size") :cols 100 :rows 30)
      (ok (search "30 100" (read-all p)))))

  (deftest resize-reaches-child
    (pp:with-pty (p '("sh" "-c" "read x; stty size") :cols 80 :rows 24)
      (pp:pty-resize p 50 10)
      (ok (equal (multiple-value-list (pp:pty-size p)) '(50 10)))
      (pp:pty-write p (octets (format nil "go~C" #\Return)))
      (ok (read-until p "10 50"))))

  (deftest echo-input
    (pp:with-pty (p '("cat"))
      (pp:pty-write p (octets (format nil "ping~C" #\Return)))
      (ok (read-until p "ping"))
      (pp:pty-write p (octets (string (code-char 4))))   ; ^D
      (ok (equal (multiple-value-list (pp:pty-wait p :timeout 5)) '(0 nil)))))

  (deftest environment-and-term
    (pp:with-pty (p '("sh" "-c" "printf '%s|%s' \"$FOO\" \"$TERM\"")
                    :environment '(("FOO" . "bar")))
      (ok (search "bar|xterm-256color" (read-all p))))
    (pp:with-pty (p '("/usr/bin/env") :inherit-environment nil
                                      :environment '(("ONLY" . "1")))
      (let ((out (read-all p)))
        (ok (search "ONLY=1" out))
        (ng (search "HOME=" out)))))

  (deftest working-directory
    (pp:with-pty (p '("pwd") :directory "/")
      (ok (search "/" (read-all p)))))

  (deftest signals-and-timeouts
    (pp:with-pty (p '("sleep" "30"))
      (ok (pp:pty-alive-p p))
      (ng (pp:pty-wait p :timeout 0.1))
      (ok (zerop (length (pp:pty-read p :timeout 0.1))))
      (pp:pty-signal p :term)
      (ok (equal (multiple-value-list (pp:pty-wait p :timeout 5)) '(nil :term)))
      (ng (pp:pty-alive-p p))))

  (deftest spawn-error-keeps-errno
    (let ((c (handler-case (pp:spawn-pty '("definitely-not-a-command-xyz"))
               (pp:pty-spawn-error (c) c))))
      (ok (typep c 'pp:pty-spawn-error))
      (ok (eql 2 (pp:pty-spawn-error-code c)))   ; ENOENT
      (ok (stringp (pp:pty-spawn-error-message c)))))

  (deftest close-kills-a-running-child
    (let ((p (pp:spawn-pty '("sleep" "30"))))
      (pp:pty-close p)
      (ok (pp:pty-closed-p p))
      (ok (signals (pp:pty-read p) 'pp:pty-closed-error))))

  (deftest close-without-a-child
    ;; must not signal anything: there is no process to signal
    (let ((p (pp:open-pty)))
      (pp:pty-close p)
      (ok (pp:pty-closed-p p)))
    (dotimes (i 20) (pp:open-pty))
    (trivial-garbage:gc :full t)
    (pp:with-pty (p '("sh" "-c" "printf ok"))
      (ok (search "ok" (read-all p)))))
  (deftest many-ptys-and-gc
    (dotimes (i 40)
      (let ((p (pp:spawn-pty '("sh" "-c" "printf x"))))
        (if (evenp i) (pp:pty-close p) (read-all p :timeout 1))))
    (trivial-garbage:gc :full t)
    (pp:with-pty (p '("sh" "-c" "printf ok"))
      (ok (search "ok" (read-all p)))))
  (deftest open-then-start
    (let ((p (pp:open-pty :cols 97 :rows 31)))
      (unwind-protect
           (let ((name (pp:pty-terminal-name p)))
             (ok (eql 0 (search "/dev/" name)))
             (ok (null (pp:pty-alive-p p)))
             (ok (signals (pp:pty-start p '("no-such-program-pty")) 'pp:pty-spawn-error))
             (pp:pty-start p '("sh" "-c" "tty; stty size; printf \"$A.\"; exit 4")
                           :environment '(("A" . "b")))
             (let ((out (read-all p)))
               (ok (search name out) "the child's terminal is the one named")
               (ok (search "31 97" out))
               (ok (search "b." out)))
             (ok (eql 4 (pp:pty-wait p :timeout 5))))
        (pp:pty-close p)))))

#+windows
(progn
  (deftest output-and-exit-code
    (pp:with-pty (p '("cmd.exe" "/c" "echo hello& ping -n 2 127.0.0.1 >nul& exit 7"))
      (let ((out (read-all p)))
        (ok (search "hello" out) (format nil "read ~S" out)))
      (ok (equal (multiple-value-list (pp:pty-wait p :timeout 10)) '(7 nil)))))

  (deftest initial-size
    (pp:with-pty (p '("cmd.exe" "/c" "mode con") :cols 100 :rows 30)
      (ok (search "100" (read-all p :timeout 10)))))

  (deftest environment
    (pp:with-pty (p '("cmd.exe" "/c" "echo %FOO%& ping -n 2 127.0.0.1 >nul")
                    :environment '(("FOO" . "bar")))
      (let ((out (read-all p :timeout 10)))
        (ok (search "bar" out) (format nil "read ~S" out)))))

  (deftest spawn-error-keeps-code
    (let ((c (handler-case (pp:spawn-pty '("definitely-not-a-command-xyz.exe"))
               (pp:pty-spawn-error (c) c))))
      (ok (typep c 'pp:pty-spawn-error))
      (ok (eql 2 (pp:pty-spawn-error-code c)))))

  (deftest terminate-and-close
    (let ((p (pp:spawn-pty '("cmd.exe" "/c" "ping -n 30 127.0.0.1"))))
      (ok (pp:pty-alive-p p))
      (pp:pty-signal p :kill)
      (ok (pp:pty-wait p :timeout 10))
      (pp:pty-close p)
      (ok (pp:pty-closed-p p))))
  (deftest open-then-start
    (let ((p (pp:open-pty :cols 97 :rows 31)))
      (unwind-protect
           (progn
             (ok (null (pp:pty-terminal-name p)))
             (ok (signals (pp:pty-start p '("no-such-program-pty.exe")) 'pp:pty-spawn-error))
             (pp:pty-start p '("cmd.exe" "/c" "echo started& exit 4"))
             (ok (search "started" (read-all p :timeout 10)))
             (ok (eql 4 (pp:pty-wait p :timeout 10))))
        (pp:pty-close p)))
    (let ((p (pp:open-pty)))
      (pp:pty-close p)
      (ok (pp:pty-closed-p p) "closed without a child"))))

;;; ---- pty-close and output nobody has read (#9) ----

(defun close-ends-p (pty seconds)
  "PTY-CLOSE on a thread of its own: true when it is back within SECONDS. A close that
hangs then fails a test and not the job."
  (let ((thread (bt:make-thread (lambda () (pp:pty-close pty)) :name "pty-close"))
        (deadline (+ (get-internal-real-time) (* seconds internal-time-units-per-second))))
    (loop while (bt:thread-alive-p thread)
          do (when (> (get-internal-real-time) deadline)
               (return-from close-ends-p nil))
             (sleep 0.02))
    t))

(defparameter *writes-for-ever*
  #-windows '("/bin/sh" "-c" "trap '' HUP; yes")
  #+windows '("cmd.exe" "/c" "for /l %i in (1,0,2) do @echo line"))

(deftest close-with-unread-output
  (dotimes (i 3)
    (let ((p (pp:spawn-pty *writes-for-ever*)))
      (sleep 0.5)
      (ok (close-ends-p p 10))
      (ok (pp:pty-closed-p p)))))

(deftest close-after-an-exit-with-unread-output
  (let ((p (pp:spawn-pty #-windows '("/bin/sh" "-c" "printf hello")
                         #+windows '("cmd.exe" "/c" "echo hello"))))
    (sleep 0.5)
    (ok (close-ends-p p 10))))

(deftest only-close-drops-output
  ;; a wait, a signal and a timeout leave it to the reader
  (pp:with-pty (p #-windows '("/bin/sh" "-c" "printf hello")
                  #+windows '("cmd.exe" "/c" "echo hello& ping -n 2 127.0.0.1 >nul"))
    (pp:pty-wait p :timeout 0.5)
    (pp:pty-alive-p p)
    (ok (search "hello" (read-all p)))
    (ok (eql 0 (pp:pty-wait p :timeout 5)))))

#-windows
(deftest close-lets-the-child-end-itself
  ;; a full terminal does not take the child's time after SIGHUP away
  (uiop:with-temporary-file (:pathname path)
    (let ((p (pp:spawn-pty
              (list "/bin/sh" "-c"
                    (format nil "trap 'echo ended > \"~A\"; exit 0' HUP; while :; do echo line; done"
                            (uiop:native-namestring path))))))
      (sleep 0.5)
      (ok (close-ends-p p 10))
      (ok (equal (uiop:read-file-line path) "ended")))))
