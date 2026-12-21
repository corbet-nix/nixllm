# SPDX-License-Identifier: MIT OR Apache-2.0
# Offline check for modules/serving/gen-llama-swap.sh: runs the generator
# itself under pkgs.busybox (the exact runtime shell of the busybox:stable
# generator image) against a synthetic model store and a fake sysfs VRAM
# reading, and asserts routing, aliasing, shard collapsing, fit gates,
# per-model EXTRA, concurrency, idempotency and the sysfs fallback.
{ pkgs, script }:
pkgs.runCommand "nixllm-gen-llama-swap" { } ''
  BB="${pkgs.busybox}/bin"
  SCRIPT="${script}"
  WORK="$TMPDIR/gen-test"
  STORE="$WORK/store"
  SYS="$WORK/sys"
  OUT="$WORK/out/config.yaml"

  fail() {
    echo "FAIL: $*" >&2
    exit 1
  }

  assert_contains() {
    if ! grep -Fq -e "$2" "$1"; then
      echo "FAIL: expected to find [$2] in $1" >&2
      echo "--- $1 ---" >&2
      cat "$1" >&2
      exit 1
    fi
  }

  assert_not_contains() {
    if grep -Fq -e "$2" "$1"; then
      echo "FAIL: expected NOT to find [$2] in $1" >&2
      echo "--- $1 ---" >&2
      cat "$1" >&2
      exit 1
    fi
  }

  # $1 = file, $2 = model entry name line, $3 = expected substring near it
  assert_block_contains() {
    if ! grep -A 8 -F -e "$2" "$1" | grep -Fq -e "$3"; then
      echo "FAIL: expected [$3] near [$2] in $1" >&2
      echo "--- $1 ---" >&2
      cat "$1" >&2
      exit 1
    fi
  }

  run_gen() {
    env -i PATH="$BB" "$@" "$BB/sh" "$SCRIPT"
  }

  # 1. POSIX syntax check under busybox sh.
  "$BB/sh" -n "$SCRIPT" || fail "busybox sh -n failed for $SCRIPT"

  # 2. Synthetic store + fake sysfs setup.
  mkdir -p "$SYS/class/drm/card0/device" "$STORE/chat" "$STORE/embeddings" "$STORE/rerankers" "$STORE/ignored"
  printf '10000000\n' > "$SYS/class/drm/card0/device/mem_info_vram_total"

  ramkb="$(sed -n 's/MemTotal:[[:space:]]*\([0-9]*\) kB/\1/p' /proc/meminfo)"
  [ -n "$ramkb" ] || ramkb=131072000
  ramceil=$(( ramkb * 1024 / 100 * 1 ))

  truncate -s 1000 "$STORE/chat/small-chat.gguf"
  truncate -s 5000000 "$STORE/chat/medium-chat.gguf"
  printf 'EXTRA="--flash-attn on"\n' > "$STORE/chat/medium-chat.gguf.env"
  truncate -s 2500000 "$STORE/chat/sharded-00001-of-00002.gguf"
  truncate -s 2500000 "$STORE/chat/sharded-00002-of-00002.gguf"
  truncate -s 9000000 "$STORE/chat/dense-too-big.gguf"
  printf 'GGUF\0llama.expert_count\0' > "$STORE/chat/moe-fits-ram.gguf"
  truncate -s 9000000 "$STORE/chat/moe-fits-ram.gguf"
  printf 'GGUF\0llama.expert_count\0' > "$STORE/chat/moe-too-big-ram.gguf"
  truncate -s $(( ramceil + 1048576 )) "$STORE/chat/moe-too-big-ram.gguf"
  truncate -s 1000 "$STORE/embeddings/embed-small.gguf"
  truncate -s 1000 "$STORE/rerankers/rerank-small.gguf"
  truncate -s 1000 "$STORE/ignored/should-skip.gguf"

  ALIASES="$(printf 'chat-alias\tchat/small-chat.gguf\nembed-alias\tembeddings/embed-small.gguf')"

  run_gen STORE="$STORE" OUT="$OUT" SYS="$SYS" \
    RESERVE_BYTES=2000000 SMALL_MODEL_BYTES=4000000 NP_SMALL=4 \
    TTL=120 HEALTH_CHECK_TIMEOUT=450 CONTEXT_CHAT=8192 \
    CONTEXT_EMBED_RERANK=4096 BATCH_EMBED_RERANK=2048 \
    RAM_CEILING_PERCENT=1 SKIP_DIRS=" ignored " ALIASES="$ALIASES" \
    VRAM_FALLBACK_BYTES=10000000 \
    2> "$WORK/stderr1.txt" || { cat "$WORK/stderr1.txt" >&2; fail "generator run 1 failed"; }

  [ -f "$OUT" ] || fail "generator did not write $OUT"

  assert_contains "$OUT" "healthCheckTimeout: 450"
  assert_contains "$OUT" "logLevel: info"
  assert_contains "$OUT" "models:"

  n="$(grep -c '^  "' "$OUT" || true)"
  [ "$n" = "6" ] || { echo "FAIL: expected 6 models, found $n" >&2; cat "$OUT" >&2; cat "$WORK/stderr1.txt" >&2; exit 1; }

  assert_block_contains "$OUT" '"chat-alias":' "small-chat.gguf"
  assert_block_contains "$OUT" '"chat-alias":' "--fit on --fit-target 1 -c 8192 -np 4"
  assert_block_contains "$OUT" '"chat-alias":' "ttl: 120"
  assert_block_contains "$OUT" '"medium-chat":' "medium-chat.gguf"
  assert_block_contains "$OUT" '"medium-chat":' "--fit on --fit-target 1 -c 8192 -np 1 --flash-attn on"
  assert_block_contains "$OUT" '"sharded":' "sharded-00001-of-00002.gguf"
  assert_block_contains "$OUT" '"sharded":' "-np 1"
  assert_not_contains "$OUT" "00002-of-00002"
  assert_contains "$OUT" '"moe-fits-ram":'
  assert_not_contains "$OUT" "dense-too-big"
  assert_not_contains "$OUT" "moe-too-big-ram"
  assert_not_contains "$OUT" "should-skip"
  assert_block_contains "$OUT" '"embed-alias":' "--embeddings --pooling last -c 4096 -b 2048 -ub 2048 -np 4"
  assert_block_contains "$OUT" '"rerank-small":' "--reranking -c 4096 -b 2048 -ub 2048 -np 1"
  assert_contains "$WORK/stderr1.txt" "updated: 6 model(s)"

  # 3. Idempotency: unchanged store must not replace the output file.
  touch -d '2020-01-01 00:00:00 UTC' "$OUT"
  before="$(stat -c '%i %Y' "$OUT")"
  run_gen STORE="$STORE" OUT="$OUT" SYS="$SYS" \
    RESERVE_BYTES=2000000 SMALL_MODEL_BYTES=4000000 NP_SMALL=4 \
    TTL=120 HEALTH_CHECK_TIMEOUT=450 CONTEXT_CHAT=8192 \
    CONTEXT_EMBED_RERANK=4096 BATCH_EMBED_RERANK=2048 \
    RAM_CEILING_PERCENT=1 SKIP_DIRS=" ignored " ALIASES="$ALIASES" \
    VRAM_FALLBACK_BYTES=10000000 \
    2> "$WORK/stderr2.txt" || { cat "$WORK/stderr2.txt" >&2; fail "generator idempotent run failed"; }
  after="$(stat -c '%i %Y' "$OUT")"
  [ "$before" = "$after" ] || fail "output file was replaced on an unchanged store (before=$before after=$after)"
  assert_contains "$WORK/stderr2.txt" "unchanged: 6 model(s)"

  # 4. Incremental update: a new model triggers a rewrite.
  truncate -s 1000 "$STORE/chat/hot-added.gguf"
  run_gen STORE="$STORE" OUT="$OUT" SYS="$SYS" \
    RESERVE_BYTES=2000000 SMALL_MODEL_BYTES=4000000 NP_SMALL=4 \
    TTL=120 HEALTH_CHECK_TIMEOUT=450 CONTEXT_CHAT=8192 \
    CONTEXT_EMBED_RERANK=4096 BATCH_EMBED_RERANK=2048 \
    RAM_CEILING_PERCENT=1 SKIP_DIRS=" ignored " ALIASES="$ALIASES" \
    VRAM_FALLBACK_BYTES=10000000 \
    2> "$WORK/stderr3.txt" || { cat "$WORK/stderr3.txt" >&2; fail "generator incremental run failed"; }
  assert_contains "$OUT" '"hot-added":'
  assert_contains "$WORK/stderr3.txt" "updated: 7 model(s)"

  # 5. Sysfs VRAM fallback: nonexistent SYS falls back to VRAM_FALLBACK_BYTES.
  OUT_FALLBACK="$WORK/out-fallback/config.yaml"
  run_gen STORE="$STORE" OUT="$OUT_FALLBACK" SYS="$WORK/no-sys" \
    RESERVE_BYTES=2000000 SMALL_MODEL_BYTES=4000000 NP_SMALL=4 \
    TTL=120 HEALTH_CHECK_TIMEOUT=450 CONTEXT_CHAT=8192 \
    CONTEXT_EMBED_RERANK=4096 BATCH_EMBED_RERANK=2048 \
    RAM_CEILING_PERCENT=1 SKIP_DIRS=" ignored " ALIASES="$ALIASES" \
    VRAM_FALLBACK_BYTES=10000000 \
    2> "$WORK/stderr4.txt" || { cat "$WORK/stderr4.txt" >&2; fail "generator fallback run failed"; }
  assert_contains "$WORK/stderr4.txt" "card VRAM=10000000B"
  assert_contains "$WORK/stderr4.txt" "fit-threshold=8000000B"
  assert_not_contains "$OUT_FALLBACK" "dense-too-big"
  assert_contains "$OUT_FALLBACK" '"chat-alias":'

  touch "$out"
''
