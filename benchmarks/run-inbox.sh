#!/bin/sh
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
baseline=${BENCH_SWIFT_SOURCE:-"$root/../mailflare-macos"}
core=${BENCH_CORE_SOURCE:-"$root/../mailflare-core"}
blood=${BENCH_BLOOD_LIB:-"$root/build/bench/lib"}
out=${BENCH_INBOX_OUTPUT:-"$root/build/bench/inbox"}
sizes=${BENCH_INBOX_SIZES:-"1000 10000"}
warmups=${BENCH_INBOX_WARMUPS:-3}
samples=${BENCH_INBOX_SAMPLES:-15}
phase=${1:---all}
export TZ=UTC LC_ALL=en_US.UTF-8

case "$phase" in
    --all|--prepare|--run) ;;
    *) echo "usage: $0 [--all|--prepare|--run]" >&2; exit 2 ;;
esac
mkdir -p "$out"
export CLANG_MODULE_CACHE_PATH="$out/module-cache"

if [ "$phase" != --run ]; then
    ffi="$core/build/MailflareCoreFFI.xcframework/macos-arm64_x86_64"
    test -f "$blood/MailflareBlood.h"
    test -f "$blood/libMailflareBlood.a"
    test -f "$ffi/libmailflare_core.a"
    xcrun swiftc -target arm64-apple-macosx15.3 -Osize -whole-module-optimization -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
        -parse-as-library -module-name MailflareCore -emit-module \
        -emit-module-path "$out/MailflareCore.swiftmodule" -emit-object -o "$out/MailflareCore.o" \
        -I "$ffi/Headers" "$core/swift/Sources/MailflareCore/mailflare_core.swift"

    compile_bench() {
        executable=$1
        source=$2
        shift 2
        xcrun swiftc -target arm64-apple-macosx15.3 -Osize -whole-module-optimization -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
            -parse-as-library -I "$out" -I "$ffi/Headers" \
            "$root"/benchmarks/Inbox*.swift \
            "$source/Support/Icons.swift" "$source/Models/MailModels.swift" "$source/Models/CustomTab.swift" \
            "$out/MailflareCore.o" "$ffi/libmailflare_core.a" \
            -framework Security -framework SystemConfiguration -lresolv -liconv \
            "$@" -o "$out/$executable"
    }

    compile_bench swiftly "$baseline/Mailflare"
    compile_bench blood-backed "$root/Mailflare" \
        -D MAILFLARE_BLOOD_BENCH -import-objc-header "$blood/MailflareBlood.h" \
        "$blood/libMailflareBlood.a" \
        "$root"/Mailflare/Models/Blood*.swift "$root/Mailflare/Models/InboxView.swift" \
        "$root"/Mailflare/Store/Blood*.swift "$root/Mailflare/Support/BloodBridge.swift"
fi

for size in $sizes; do
    "$out/swiftly" parity "$size" > "$out/swift-$size.parity.jsonl"
    "$out/blood-backed" parity "$size" > "$out/blood-$size.parity.jsonl"
    cmp "$out/swift-$size.parity.jsonl" "$out/blood-$size.parity.jsonl"
done
printf 'Exact workload output parity for fixture sizes %s\n' "$sizes" >&2
if [ "$phase" = --prepare ]; then exit 0; fi

raw="$out/samples.jsonl"
: > "$raw"
for size in $sizes; do
    # ABBA puts each implementation in one early and one late position.
    for variant in swiftly blood-backed blood-backed swiftly; do
        "$out/$variant" time "$size" "$warmups" "$samples" >> "$raw"
    done
done
"$out/swiftly" summary "$raw" | tee "$out/summary.tsv"
