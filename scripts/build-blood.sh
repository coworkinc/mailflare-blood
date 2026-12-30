#!/bin/sh
set -eu

cd "$SRCROOT"
export PATH="$HOME/.blood/bin:$PATH"
mode=--dev
if [ "$CONFIGURATION" = Release ]; then
    mode=--release
fi

mkdir -p "$DERIVED_FILE_DIR/blood"
header="$DERIVED_FILE_DIR/MailflareBlood.h"
generated="$DERIVED_FILE_DIR/blood/MailflareBlood.h"
"${BLOOD:-blood}" build mailflare --emit staticlib "$mode" \
    --emit-header "$generated" \
    -o "$DERIVED_FILE_DIR/libMailflareBlood.a"

# Avoid rebuilding every Swift source when only a Blood implementation changed.
if ! cmp -s "$generated" "$header"; then
    cp "$generated" "$header"
fi
