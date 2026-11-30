;; The development shell of hurdkit as a goonix flake: the host tools of the
;; image pipeline and of the cross toolchain build, as nix/flake.nix gives
;; them.  "guix shell" in this tree enters it (see README.md).
(flake
 (format 1)
 (description
  "hurdkit: Debian GNU/Hurd x86_64 VM images and an x86_64-gnu cross toolchain")
 ;; No guix input: the Guix that runs the command evaluates the flake.
 (inputs)
 (outputs
  (lambda (in)
    (use-modules (guix gexp)
                 (guix packages)
                 (guix search-paths)
                 (guix build-system trivial)
                 (gnu packages algebra)
                 (gnu packages autotools)
                 (gnu packages base)
                 (gnu packages bash)
                 (gnu packages bison)
                 (gnu packages build-tools)
                 (gnu packages commencement)
                 (gnu packages compiler-tools)
                 (gnu packages compression)
                 (gnu packages file)
                 (gnu packages gawk)
                 (gnu packages gettext)
                 (gnu packages gperf)
                 (gnu packages linux)
                 (gnu packages m4)
                 (gnu packages multiprecision)
                 (gnu packages nss)
                 (gnu packages perl)
                 (gnu packages pkg-config)
                 (gnu packages python)
                 (gnu packages python-xyz)
                 (gnu packages rsync)
                 (gnu packages ssh)
                 (gnu packages storage)
                 (gnu packages texinfo)
                 (gnu packages tls)
                 (gnu packages version-control)
                 (gnu packages virtualization)
                 (gnu packages web)
                 (gnu packages wget))

    ;; The host compiler.  Guix has no implicit one, and gcc-toolchain in the
    ;; shell would set C_INCLUDE_PATH and CPLUS_INCLUDE_PATH to the headers
    ;; of the host's C library: the x86_64-gnu cross compiler reads them too,
    ;; and takes the Linux headers in place of the Hurd ones without a word
    ;; (struct stat comes out with the Linux layout).  So the shell has the
    ;; programs of gcc-toolchain without those search paths, and gcc, g++,
    ;; cc, c++ and cpp find the kernel headers of its C library, and GMP,
    ;; MPFR and MPC, which GCC is built against, through options of their
    ;; own, as the compiler wrapper of nixpkgs does.
    (define host-compiler
      (package
        (name "hurdkit-host-compiler")
        (version (package-version gcc-toolchain))
        (source #f)
        (build-system trivial-build-system)
        (arguments
         (list
          #:modules '((guix build utils))
          #:builder
          #~(begin
              (use-modules (guix build utils)
                           (ice-9 ftw))
              (let* ((toolchain #$(this-package-input "gcc-toolchain"))
                     (bin (string-append #$output "/bin"))
                     ;; The C library finds its own headers; the kernel
                     ;; headers it includes are in the union of the toolchain.
                     (kernel (dirname (readlink (string-append
                                                 toolchain "/include/linux"))))
                     (libraries (list #$(this-package-input "gmp")
                                      #$(this-package-input "mpfr")
                                      #$(this-package-input "mpc")))
                     (includes
                      (string-join
                       (cons (string-append "-idirafter " kernel)
                             (map (lambda (library)
                                    (string-append "-isystem " library
                                                   "/include"))
                                  libraries))))
                     (libs
                      (string-join
                       (map (lambda (library)
                              (string-append "-L" library "/lib"))
                            libraries)))
                     (wrapped `(("gcc" "gcc" ,includes ,libs)
                                ("cc" "gcc" ,includes ,libs)
                                ("g++" "g++" ,includes ,libs)
                                ("c++" "g++" ,includes ,libs)
                                ("cpp" "cpp" ,includes))))
                (mkdir-p bin)
                (for-each (lambda (name)
                            (unless (assoc name wrapped)
                              (symlink (string-append toolchain "/bin/" name)
                                       (string-append bin "/" name))))
                          (scandir (string-append toolchain "/bin")
                                   (lambda (name)
                                     (not (member name '("." ".."))))))
                (for-each (lambda (entry)
                            (let ((file (string-append bin "/" (car entry))))
                              (call-with-output-file file
                                (lambda (port)
                                  (format port "#!~a~%exec ~a/bin/~a ~a \"$@\"~%"
                                          #$(file-append
                                             (this-package-input "bash-minimal")
                                             "/bin/sh")
                                          toolchain (cadr entry)
                                          (string-join (cddr entry)))))
                              (chmod file #o755)))
                          wrapped)))))
        ;; Of the search paths of gcc-toolchain, those of its C library that
        ;; are not about compiling: the locales and the time zones.
        (native-search-paths
         (filter (lambda (path)
                   (member (search-path-specification-variable path)
                           '("GUIX_LOCPATH" "TZDIR")))
                 (package-native-search-paths gcc-toolchain)))
        (inputs (list bash-minimal gcc-toolchain gmp mpfr mpc))
        (home-page "https://gcc.gnu.org/")
        (synopsis "Host C and C++ compiler of the hurdkit shell")
        (description "The programs of gcc-toolchain, with the compilers finding
the kernel headers, GMP, MPFR and MPC, and no compiler search paths for the
profile.")
        (license (package-license gcc-toolchain))))

    `((shells
       (default
        . ,(shell
            (packages
             (list
              ;; --- image pipeline (make base / provision / run / ssh) ---
              gnu-make
              wget
              tar
              xz
              qemu                      ;qemu-system-x86_64, qemu-img, qemu-nbd
              util-linux                ;flock, partx, mountpoint
              openssl                   ;password hash of the offline preparation
              e2fsprogs                 ;debugfs, e2fsck, fuse2fs
              ;; nbdfuse, for the offline repair of a qcow2 image.  It mounts
              ;; through the setuid fusermount3 that it finds in PATH: the
              ;; host's, in /run/privileged/bin on Guix System and in
              ;; /run/wrappers/bin on NixOS.  The shell has no fuse package,
              ;; whose fusermount3 is not setuid and would come first.
              libnbd
              openssh                   ;ssh, scp, ssh-keygen
              python-wrapper            ;python3, for scripts/*.py
              python-pexpect
              jq                        ;scripts/run_smp_tests.sh
              iproute                   ;ss, scripts/virtio_boot_lib.sh
              git
              gawk
              sed
              grep
              coreutils
              findutils
              diffutils
              gzip
              file
              bash
              nss-certs                 ;HTTPS downloads of wget and git
              ;; UTF-8 locales for the C library of the shell's programs, so
              ;; that a host locale such as en_US.UTF-8 is found.
              glibc-utf8-locales

              ;; --- cross toolchain (make toolchain) ---
              host-compiler
              bison
              flex
              gperf
              texinfo
              autoconf-2.72             ;3p/parted needs 2.71 or later
              automake
              libtool
              m4
              perl
              pkg-config
              meson
              ninja
              ;; ./bootstrap of 3p/parted (make storeio, hurd-servers)
              gettext-minimal           ;autopoint, gettext
              bc
              rsync)))))))))
