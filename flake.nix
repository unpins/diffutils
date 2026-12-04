{
  description = "GNU diffutils (cmp, diff, diff3, sdiff) as a single self-contained binary";

  nixConfig = {
    extra-substituters = [ "https://unpins.cachix.org" ];
    extra-trusted-public-keys = [ "unpins.cachix.org-1:DDaShjbZ8VvcqxeTcAU3kV9vxZQBlyb7V/uLBHfTynI=" ];
  };

  inputs.unpins-lib.url = "github:unpins/nix-lib";

  # Every target — Linux, macOS and Windows — compiles through the unpin-llvm
  # engine and self-folds `cmp` + `diff` + `diff3` + `sdiff` into one binary.
  #
  # The one thing diffutils needs that a fold does not give for free: diff3 and
  # sdiff RUN diff. Upstream spawns an external one, which a self-contained
  # binary does not ship, so diffutils-inprocess.patch points them at the folded
  # diff instead — see `inproc` below. Windows additionally has no fork, which
  # the same patch covers, and its `coreutils` build-input is overridden to the
  # native one (coreutils-x86_64-w64-mingw32 dies in gnulib lib/savewd.c on
  # waitpid; configure only probes it for PR_PROGRAM, which is pinned below).
  #
  # The residual Windows cost vs cosmo is `diff -r` mangling non-ASCII filenames
  # through msvcrt readdir; that is the accepted trade for a native PE. See
  # docs/platforms/mingw.md.
  outputs = { self, unpins-lib }:
    let
      ulib = unpins-lib.lib;
      programs = [
        { name = "cmp"; }
        { name = "diff"; }
        { name = "diff3"; }
        { name = "sdiff"; }
      ];

      # diff3 and sdiff run `diff`. Upstream execs an external one (or, with no
      # fork, popen("cmd /c diff")) — and a folded binary ships none, so before
      # this they found the SYSTEM's diff on PATH, or failed outright.
      # diffutils-inprocess.patch calls the folded diff instead, reaching it by
      # the fold's entry symbol for that program: `opt -internalize` keeps only
      # that one external, so it is the only name a sibling applet can call.
      # nix-lib spells it (lib.multicallEntrySym), we only pass it through.
      # With a working fork the call runs in a forked child for state isolation;
      # without one (Windows) diff's stdout is captured to a temp file and it
      # runs in this process.
      entryDiff = ulib.multicallEntrySym { name = "diffutils"; program = "diff"; };
      # `diff -l` pipes its output through `pr`. On Linux and macOS the binary
      # carries coreutils' pr as a hidden program (multicall.hiddenModules) and
      # pr-inprocess.patch runs it in the forked child where upstream execs
      # one. Windows has neither fork nor a coreutils build: `-l` reports
      # "pagination not supported on this host", upstream's answer when no pr
      # exists.
      entryPr = ulib.multicallEntrySym { name = "coreutils"; program = "pr"; };
      prBuild = pkgs: (pkgs.pkgsStatic.coreutils.override {
        singleBinary = false;
        aclSupport = false;
        attrSupport = false;
        selinuxSupport = false;
        gmpSupport = false;
        withOpenssl = false;
      }).overrideAttrs (old: {
        # Same as the coreutils package: no stdbuf, real gnulib locks.
        configureFlags = (old.configureFlags or [ ]) ++ [
          "utils_cv_stdbuf_supported=no"
          "gl_cv_have_weak=no"
        ];
        doCheck = false;
      });
      inproc = { windows }: drv: drv.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [
          ./diffutils-inprocess.patch
          ./man-no-help2man.patch
          ./pr-inprocess.patch
        ];

        # Recompile the three affected objects AFTER the ordinary build, not
        # before: `make` links a standalone diff3 and sdiff, and the entry
        # symbol does not exist there — it is what the fold produces. The fold
        # re-reads each object at the path its capture sidecar recorded, and
        # the module hook's own postBuild is appended after this one, so
        # overwriting them in place is what it picks up. cmp calls nothing.
        # diff.o needs UNPIN_MULTICALL too: the fork-free path runs it in this
        # process, where it must not fclose the shared stdout.
        postBuild = (old.postBuild or "") + ''
          rm -f src/diff.o src/diff3.o src/sdiff.o
          make -C src diff.o   CPPFLAGS="$CPPFLAGS -DUNPIN_MULTICALL"
          make -C src diff3.o  CPPFLAGS="$CPPFLAGS -DUNPIN_MULTICALL -DUNPIN_ENTRY_DIFF=${entryDiff}"
          make -C src sdiff.o  CPPFLAGS="$CPPFLAGS -DUNPIN_MULTICALL -DUNPIN_ENTRY_DIFF=${entryDiff}"
        '' + (if windows then "" else ''
          rm -f src/util.o
          make -C src util.o   CPPFLAGS="$CPPFLAGS -DUNPIN_ENTRY_PR=${entryPr}"
        '') + ''
          # …and date the linked programs past them, or `make install` sees the
          # fresher objects and relinks — with the entry symbol still undefined,
          # since only the fold defines it. The install output is discarded by
          # the fold anyway; what must survive is the objects.
          for __p in cmp diff diff3 sdiff; do
            for __f in "src/$__p" "src/$__p.exe"; do
              if [ -f "$__f" ]; then touch "$__f"; fi
            done
          done
        '';

        # Patching src/diff3.c + src/sdiff.c bumps their mtime past the shipped
        # man/diff3.1 + man/sdiff.1, so make re-fires `<tool>.1: <tool>.c` →
        # `help2man ./<tool>`, which RUNS the tool just built — impossible on
        # every cross target. The tarball ships the complete 3.12 pages:
        # man-no-help2man.patch drops the regeneration prereq, and the pages
        # are touched past the patched sources.
        postPatch = (if (old.postPatch or null) == null then "" else old.postPatch) + ''
          touch man/*.1
        '';

        # nixpkgs passes PR_PROGRAM=${coreutils}/bin/pr, a store path. The
        # configure CACHE var short-circuits AC_PATH_PROG, which would
        # re-resolve a bare name against PATH: `pr` names the hidden program
        # in messages, empty switches `-l` off.
        configureFlags =
          (builtins.filter (f: builtins.substring 0 11 f != "PR_PROGRAM=")
            (old.configureFlags or [ ]))
          ++ [ "ac_cv_path_PR_PROGRAM=${if windows then "" else "pr"}" ];
      });
    in
    ulib.mkStandaloneFlake {
      inherit self;
      name = "diffutils";
      license = "GPL-3.0-or-later";
      smoke = [ "--unpin-program=diff" "--version" ];
      smokePattern = "diff \\(GNU diffutils\\)";

      # Pure C, no requires.cxx.
      engine = "unpin-llvm";
      multicall = {
        inherit programs;
        # The `.exe` on the engine too, so Windows self-folds like the rest
        # instead of carrying its own hand-rolled fold.
        windows = true;
        hiddenModules = pkgs: [{
          package = "coreutils";
          build = prBuild pkgs;
          programs = [{ name = "pr"; }];
        }];
      };

      # coreutils is overridden to the native build one on every platform: it is
      # an unused build-input (PR_PROGRAM is pinned; pr comes from prBuild), and
      # the default pkgsStatic.coreutils drags pkgsStatic.gmp-with-cxx, whose
      # configure rejects the static build-clang on the Mac builder. The check
      # runs diffutils' own tests/ only: gnulib's multi-threaded and getopt
      # tests break under musl-static threads in the sandbox. darwin-native
      # stays off until checked on the Mac.
      build = pkgs: inproc { windows = false; }
        ((pkgs.pkgsStatic.diffutils.override { coreutils = pkgs.buildPackages.coreutils; })
          .overrideAttrs (_: {
            doCheck = pkgs.stdenv.hostPlatform.isLinux
              && pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform;
            # The UTF-8 tests look for a locale through glibc's `locale`;
            # musl has no such program and takes any `*.UTF-8` name, so a
            # stand-in answering for those lets them run.
            nativeCheckInputs = [ pkgs.buildPackages.perl ];
            preCheck = ''
              mkdir -p "$TMPDIR/locale-bin"
              cat > "$TMPDIR/locale-bin/locale" <<'EOF'
              #!/bin/sh
              case "$1:''${LC_ALL:-''${LC_CTYPE:-$LANG}}" in
                charmap:*.UTF-8) echo UTF-8 ;;
                charmap:*) echo ANSI_X3.4-1968 ;;
                -a:*) echo C.UTF-8 ;;
              esac
              EOF
              chmod +x "$TMPDIR/locale-bin/locale"
              export PATH="$TMPDIR/locale-bin:$PATH"
            '';
            checkPhase = ''
              runHook preCheck
              make -C tests check VERBOSE=yes
              runHook postCheck
            '';
          }));
      # mingw maps `execvp` to `_execvp`, whose prototype is `const char *const *`;
      # sdiff.c casts its argv to `(char **)` outside any fork guard, which the
      # engine's clang rejects as a hard -Wincompatible-pointer-types error
      # (diff3.c's execvp sits under HAVE_WORKING_FORK). Those calls are in the upstream
      # branch the ordinary build compiles and the fold discards — the objects it
      # keeps are the UNPIN_MULTICALL recompiles, which have no execvp at all.
      windowsBuild = pkgs: inproc { windows = true; }
        (((ulib.mingwStaticCross pkgs).diffutils.override { coreutils = pkgs.coreutils; })
          .overrideAttrs (old: {
            NIX_CFLAGS_COMPILE = (old.NIX_CFLAGS_COMPILE or "")
              + " -Wno-error=incompatible-pointer-types";
          }));
    };
}
