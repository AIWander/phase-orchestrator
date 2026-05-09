#!/usr/bin/env bash
# /opt/cpc/scripts/swap_phase.sh
# Usage: swap_phase.sh <phase1-plan|phase2-execute>
# Swaps loaded models without running a task. The 20B driver stays running.
set -euo pipefail

TARGET="${1:?Usage: swap_phase.sh <phase1-plan|phase2-execute>}"
LLAMA_SERVER="/root/llama.cpp/build/bin/llama-server"

# Locate models
NEMO_120B="$(ls /root/gguf/nemotron-3-super-120b/*Q6_K-00001-of-*.gguf 2>/dev/null | head -1)"
NEMO_49B="$(find /root/gguf/nemotron-super-49b-v1_5 -name '*Q6_K*.gguf' 2>/dev/null | head -1)"
QWEN="$(find /root/qwen3-coder-30b /root/gguf -name '*Qwen3-Coder*Q8_0*.gguf' 2>/dev/null | head -1)"
GPT="$(find /root/gpt-oss-20b /root/gguf -name '*gpt-oss-20b*Q4_K_M*.gguf' 2>/dev/null | head -1)"

# Ensure 20B driver is running (idempotent)
if ! tmux has-session -t llama-gpt-oss 2>/dev/null; then
  echo "[swap] Starting 20B driver on :8007"
  tmux new-session -d -s llama-gpt-oss \
    "$LLAMA_SERVER \
      -m '$GPT' \
      --host 0.0.0.0 --port 8007 \
      --jinja --flash-attn on -ngl 999 --ctx-size 32768 \
      --temp 1.0 --top-p 1.0 --top-k 0 --reasoning-format none \
      --alias gpt-oss-20b \
      2>&1 | tee /tmp/llama-gpt-oss-swap.log"
fi

case "$TARGET" in
  phase1-plan)
    echo "[swap] Killing Phase 2 models"
    tmux kill-session -t llama-nemotron 2>/dev/null || true
    tmux kill-session -t llama-qwen-coder 2>/dev/null || true
    sleep 5
    echo "[swap] Starting 120B planner on :8008"
    tmux new-session -d -s llama-nemo-120b \
      "$LLAMA_SERVER \
        -m '$NEMO_120B' \
        --host 0.0.0.0 --port 8008 \
        --jinja --flash-attn on -ngl 999 --ctx-size 32768 \
        --temp 1.0 --top-p 0.95 \
        --alias nemotron-3-super-120b \
        2>&1 | tee /tmp/llama-nemo-120b-swap.log"
    echo "[swap] Phase 1 active (120B loading)"
    ;;
  phase2-execute)
    echo "[swap] Killing Phase 1 planner"
    tmux kill-session -t llama-nemo-120b 2>/dev/null || true
    sleep 5
    echo "[swap] Starting 49B checker on :8005"
    tmux new-session -d -s llama-nemotron \
      "$LLAMA_SERVER \
        -m '$NEMO_49B' \
        --host 0.0.0.0 --port 8005 \
        --jinja --flash-attn on -ngl 999 --ctx-size 32768 \
        --temp 0.6 --top-p 0.95 \
        --alias nemotron-super-49b \
        2>&1 | tee /tmp/llama-nemotron-swap.log"
    echo "[swap] Starting 30B coder on :8006"
    tmux new-session -d -s llama-qwen-coder \
      "$LLAMA_SERVER \
        -m '$QWEN' \
        --host 0.0.0.0 --port 8006 \
        --jinja --flash-attn on -ngl 999 --ctx-size 32768 \
        --temp 0.7 --top-p 0.8 --top-k 20 --repeat-penalty 1.05 \
        --alias qwen3-coder-30b \
        2>&1 | tee /tmp/llama-qwen-coder-swap.log"
    echo "[swap] Phase 2 active (49B + 30B loading)"
    ;;
  *)
    echo "Invalid target: $TARGET (expected phase1-plan or phase2-execute)"
    exit 1
    ;;
esac
