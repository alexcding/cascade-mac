#!/bin/zsh
# patches.sh: writes vendor/patches again after a change to the libraries here, by comparing them with the originals.
# KIT is a checkout of github.com/longbridge/gpui-kit at f168e6f; CRATES is cargo's registry source folder.
set -e
cd ${0:a:h}; : ${KIT:?} ${CRATES:?}
compare() { diff -ruN $1 $2 | sed -E "s#^(diff .*|(---|\+\+\+) )$1/#\1$3.orig/#; s#^(---) $1#\1 $3.orig#; s#^(\+\+\+) $2#\1 $3#; /^diff /d" ; }
T=$(mktemp -d); for c in base component; do mkdir -p $T/$c; git -C $KIT archive f168e6f crates/$c/src | tar -x -C $T; done
for c in base component; do compare $T/crates/$c/src gpui-kit/crates/$c/src crates/$c/src; done > patches/gpui-kit.patch || true
for p in apple ios macos; do compare $CRATES/gpui_platform_$p-0.3.0/src gpui-platform-$p/src gpui_platform_$p/src > patches/gpui-platform-$p.patch || true; done
rm -r $T; wc -l patches/*
