#!/bin/zsh
# patches.sh: writes vendor/patches again after a change to the libraries here, by comparing them with the originals.
# KIT is a checkout of github.com/longbridge/gpui-kit at f168e6f; CRATES is cargo's registry source folder.
set -e
cd ${0:a:h}; : ${KIT:?} ${CRATES:?}
compare() { diff -ruN $1 $2 | sed -E "s#^(diff .*|(---|\+\+\+) )$1/#\1$3.orig/#; s#^(---) $1#\1 $3.orig#; s#^(\+\+\+) $2#\1 $3#; /^diff /d" ; }
# An original that is not there would make a patch of the whole library.
for p in apple ios macos; do [[ -d $CRATES/gpui_platform_$p-0.3.0/src ]] || { echo "$CRATES has no gpui_platform_$p-0.3.0: cargo fetch it first" >&2; exit 1; }; done
T=$(mktemp -d); parts=(base/src component/src component/locales)
for c in $parts; do git -C $KIT archive f168e6f crates/$c | tar -x -C $T; done
for c in $parts; do compare $T/crates/$c gpui-kit/crates/$c crates/$c; done > patches/gpui-kit.patch || true
for p in apple ios macos; do compare $CRATES/gpui_platform_$p-0.3.0/src gpui-platform-$p/src gpui_platform_$p/src > patches/gpui-platform-$p.patch || true; done
rm -r $T; wc -l patches/*
