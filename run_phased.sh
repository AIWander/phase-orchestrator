#!/usr/bin/env bash
# /opt/cpc/scripts/run_phased.sh
# Two-phase agent run: 120B plans -> unloads -> trio executes
# Architecture:
#   20B driver (llama-gpt-oss :8007) persists across phases -- never killed.
#   Phase 1: Nemotron-3-Super-120B (planner, ~113 GB VRAM) on :8008
#   Phase 2: Nemotron-49B (checker, :8005) + Qwen3-Coder-30B (coder, :8006)
#
# NOTE: code_with_qwen3 is unavailable in Phase 1 (30B not loaded).
#       model_router returns a phase-aware error if the target port is unreachable.
set -euo pipefail

# --- Argument parsing ---
TASK=""
if [[ "${1:-}" == "--task-file" ]]; then
  TASKFILE="${2:?usage: run_phased.sh --task-file <path>}"
  TASK="$(cat "$TASKFILE")"
else
  TASK="${1:?usage: run_phased.sh <task-description>}"
fi

RUN_ID="$(date +%Y%m%d-%H%M%S)"
TRANSCRIPT_DIR="/opt/cpc/transcripts/phased-$RUN_ID"
STATUS_FILE="/opt/cpc/state/STATUS.md"
LLAMA_SERVER="/root/llama.cpp/build/bin/llama-server"
mkdir -p "$TRANSCRIPT_DIR"

log() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$TRANSCRIPT_DIR/run.log"; }

# --- Locate model files ---
NEMO_120B="$(ls /root/gguf/nemotron-3-super-120b/*Q6_K-00001-of-*.gguf 2>/dev/null | head -1)"
NEMO_49B="$(find /root/gguf/nemotron-super-49b-v1_5 -name '*Q6_K*.gguf' 2>/dev/null | head -1)"
QWEN="$(find /root/qwen3-coder-30b /root/gguf -name '*Qwen3-Coder*Q8_0*.gguf' 2>/dev/null | head -1)"
GPT="$(find /root/gpt-oss-20b /root/gguf -name '*gpt-oss-20b*Q4_K_M*.gguf' 2>/dev/null | head -1)"

# Validate all model files found
for var_name in NEMO_120B NEMO_49B QWEN GPT; do
  val="${!var_name}"
  if [[ -z "$val" ]]; then
    log "ERROR: could not find model file for $var_name"
    exit 1
  fi
  log "Found $var_name: $val"
done

# --- Ensure 20B driver is running (idempotent — persists across phases) ---
if tmux has-session -t llama-gpt-oss 2>/dev/null; then
  log "20B driver already running on :8007 — keeping it"
else
  log "20B driver not running — spawning on :8007 (ctx-size 32768)"
  tmux new-session -d -s llama-gpt-oss \
    "$LLAMA_SERVER \
      -m '$GPT' \
      --host 0.0.0.0 --port 8007 \
      --jinja --flash-attn on -ngl 999 --ctx-size 32768 \
      --temp 1.0 --top-p 1.0 --top-k 0 --reasoning-format none \
      --alias gpt-oss-20b \
      2>&1 | tee /tmp/llama-gpt-oss-$RUN_ID.log"
  # Wait for 20B to come up
  for i in $(seq 1 40); do
    HEALTH="$(curl -sS -m 3 http://127.0.0.1:8007/health 2>/dev/null || echo '{}')"
    if echo "$HEALTH" | grep -qE '"ok"|"status"\s*:\s*true'; then
      log "20B driver ready after $((i*3))s"
      break
    fi
    sleep 3
  done
fi

# ============================================================
# PHASE 1: Plan with 120B
# ============================================================
log "=== PHASE 1: Planning with Nemotron-3-Super-120B ==="

# Kill only Phase 2 models (not the 20B driver)
log "Phase 1: stopping Phase 2 models if running"
for s in llama-nemotron llama-qwen-coder; do
  tmux kill-session -t "$s" 2>/dev/null || true
done
sleep 5  # give VRAM time to drop

log "Phase 1: spawning 120B llama-server on :8008"
tmux new-session -d -s llama-nemo-120b \
  "$LLAMA_SERVER \
    -m '$NEMO_120B' \
    --host 0.0.0.0 --port 8008 \
    --jinja --flash-attn on -ngl 999 --ctx-size 32768 \
    --temp 1.0 --top-p 0.95 \
    --alias nemotron-3-super-120b \
    2>&1 | tee /tmp/llama-nemo-120b-$RUN_ID.log"

log "Phase 1: waiting for :8008 to fully load (up to 8 min)"
READY=0
for i in $(seq 1 96); do
  HEALTH="$(curl -sS -m 3 http://127.0.0.1:8008/health 2>/dev/null || echo '{}')"
  if echo "$HEALTH" | grep -qE '"ok"|"status"\s*:\s*true'; then
    log "Phase 1: 120B ready after $((i*5))s"
    READY=1
    break
  fi
  sleep 5
done

if [[ "$READY" -ne 1 ]]; then
  log "ERROR: 120B never came up. Last 20 lines of server log:"
  tail -20 /tmp/llama-nemo-120b-"$RUN_ID".log 2>/dev/null | tee -a "$TRANSCRIPT_DIR/run.log" || true
  # Fallback: try Nemotron-49B as planner
  log "FALLBACK: using Nemotron-49B as planner instead"
  tmux kill-session -t llama-nemo-120b 2>/dev/null || true
  sleep 5
  PLANNER_MODEL="nemotron-super-49b"
  PLANNER_FILE="$NEMO_49B"
  tmux new-session -d -s llama-nemo-120b \
    "$LLAMA_SERVER \
      -m '$PLANNER_FILE' \
      --host 0.0.0.0 --port 8008 \
      --jinja --flash-attn on -ngl 999 --ctx-size 32768 \
      --temp 0.6 --top-p 0.95 \
      --alias $PLANNER_MODEL \
      2>&1 | tee /tmp/llama-nemo-120b-$RUN_ID.log"
  for i in $(seq 1 60); do
    HEALTH="$(curl -sS -m 3 http://127.0.0.1:8008/health 2>/dev/null || echo '{}')"
    if echo "$HEALTH" | grep -qE '"ok"|"status"\s*:\s*true'; then
      log "FALLBACK: 49B planner ready after $((i*3))s"
      break
    fi
    sleep 3
  done
  curl -sS http://127.0.0.1:8008/health 2>/dev/null | grep -qE '"ok"|"status"\s*:\s*true' || { log "ERROR: fallback planner also failed"; exit 1; }
else
  PLANNER_MODEL="nemotron-3-super-120b"
fi

# Build planning request via Python (avoids bash quoting issues)
log "Phase 1: invoking planner ($PLANNER_MODEL)"
python3 - "$TASK" "$PLANNER_MODEL" "$TRANSCRIPT_DIR/01a-plan-request.json" <<'PYEOF'
import json, sys
task = sys.argv[1]
model = sys.argv[2]
outpath = sys.argv[3]
req = {
    "model": model,
    "messages": [
        {"role": "system", "content": "You are a senior planning specialist. Given a task, produce an ordered list of concrete, verifiable steps a junior teammate could execute. Number each step. For each step include: (1) what to do, (2) what successful completion looks like (a check). Keep total output under 500 words. The plan will be saved as Markdown for an executor agent to follow \u2014 write clean Markdown."},
        {"role": "user", "content": task}
    ],
    "max_tokens": 2048,
    "temperature": 1.0,
    "top_p": 0.95
}
with open(outpath, 'w') as f:
    json.dump(req, f, indent=2)
print(f"Wrote plan request to {outpath}")
PYEOF

PLAN_START=$(date +%s)
curl -sS -m 600 -X POST http://127.0.0.1:8008/v1/chat/completions \
  -H "Content-Type: application/json" \
  --data @"$TRANSCRIPT_DIR/01a-plan-request.json" \
  > "$TRANSCRIPT_DIR/01b-plan-response.json"
PLAN_DUR=$(($(date +%s) - PLAN_START))

# Extract plan content
PLAN_CONTENT="$(python3 - "$TRANSCRIPT_DIR/01b-plan-response.json" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
if 'error' in d:
    print(f"ERROR from planner: {d['error']}", file=sys.stderr)
    sys.exit(1)
print(d['choices'][0]['message']['content'])
PYEOF
)"

if [[ -z "$PLAN_CONTENT" ]]; then
  log "ERROR: plan content is empty — check 01b-plan-response.json"
  exit 1
fi

# Write STATUS.md
cat > "$STATUS_FILE" <<STATUSEOF
# Plan of Action — $RUN_ID

**Task:** $TASK

**Planner:** $PLANNER_MODEL on llama.cpp ROCm

**Generated in:** ${PLAN_DUR}s

---

## Plan

$PLAN_CONTENT

---

## Execution log

(executor will append here)
STATUSEOF

cp "$STATUS_FILE" "$TRANSCRIPT_DIR/01c-status-after-plan.md"
log "Phase 1: plan written ($(wc -c < "$STATUS_FILE") bytes, ${PLAN_DUR}s)"

# --- Phase 1 cleanup: unload planner, keep 20B running ---
log "Phase 1: unloading planner"
tmux kill-session -t llama-nemo-120b 2>/dev/null || true
sleep 8  # let VRAM free

VRAM_AFTER="$(rocm-smi --showmemuse 2>/dev/null | grep -i 'vram\|used' | head -3 || echo 'rocm-smi unavailable')"
log "Phase 1: VRAM after unload: $VRAM_AFTER"

# ============================================================
# PHASE 2: Execute with 49B checker + 30B coder (20B driver already running)
# ============================================================
log "=== PHASE 2: Executing with trio (49B checker + 30B coder + 20B driver) ==="

# Start Nemotron-49B checker on :8005
log "Phase 2: starting Nemotron-49B on :8005"
tmux new-session -d -s llama-nemotron \
  "$LLAMA_SERVER \
    -m '$NEMO_49B' \
    --host 0.0.0.0 --port 8005 \
    --jinja --flash-attn on -ngl 999 --ctx-size 32768 \
    --temp 0.6 --top-p 0.95 \
    --alias nemotron-super-49b \
    2>&1 | tee /tmp/llama-nemotron-$RUN_ID.log"

# Start Qwen3-Coder on :8006
log "Phase 2: starting Qwen3-Coder-30B on :8006"
tmux new-session -d -s llama-qwen-coder \
  "$LLAMA_SERVER \
    -m '$QWEN' \
    --host 0.0.0.0 --port 8006 \
    --jinja --flash-attn on -ngl 999 --ctx-size 32768 \
    --temp 0.7 --top-p 0.8 --top-k 20 --repeat-penalty 1.05 \
    --alias qwen3-coder-30b \
    2>&1 | tee /tmp/llama-qwen-coder-$RUN_ID.log"

# 20B driver is already running from pre-flight check — do NOT restart it
log "Phase 2: 20B driver still running on :8007 (not restarted)"

log "Phase 2: waiting for 49B + 30B to come up"
for port_name in "8005:nemotron-49b" "8006:qwen3-coder"; do
  p="${port_name%%:*}"
  n="${port_name##*:}"
  READY=0
  for i in $(seq 1 60); do
    HEALTH="$(curl -sS -m 3 "http://127.0.0.1:$p/health" 2>/dev/null || echo '{}')"
    if echo "$HEALTH" | grep -qE '"ok"|"status"\s*:\s*true'; then
      log "Phase 2: $n ready on :$p after $((i*3))s"
      READY=1
      break
    fi
    sleep 3
  done
  if [[ "$READY" -ne 1 ]]; then
    log "WARNING: $n on :$p did not come up in 180s"
    tail -10 /tmp/llama-*"$RUN_ID".log 2>/dev/null | tee -a "$TRANSCRIPT_DIR/run.log" || true
  fi
done

# Verify 20B is still responsive
if ! curl -sS -m 3 http://127.0.0.1:8007/health 2>/dev/null | grep -qE '"ok"|"status"\s*:\s*true'; then
  log "WARNING: 20B driver on :8007 became unresponsive — attempting restart"
  tmux kill-session -t llama-gpt-oss 2>/dev/null || true
  sleep 3
  tmux new-session -d -s llama-gpt-oss \
    "$LLAMA_SERVER \
      -m '$GPT' \
      --host 0.0.0.0 --port 8007 \
      --jinja --flash-attn on -ngl 999 --ctx-size 32768 \
      --temp 1.0 --top-p 1.0 --top-k 0 --reasoning-format none \
      --alias gpt-oss-20b \
      2>&1 | tee /tmp/llama-gpt-oss-$RUN_ID.log"
  for i in $(seq 1 40); do
    HEALTH="$(curl -sS -m 3 http://127.0.0.1:8007/health 2>/dev/null || echo '{}')"
    if echo "$HEALTH" | grep -qE '"ok"|"status"\s*:\s*true'; then
      log "20B driver recovered after $((i*3))s"
      break
    fi
    sleep 3
  done
fi

# Build driver request via Python
log "Phase 2: invoking driver via mcpconfig /run"
python3 - "$RUN_ID" "$TRANSCRIPT_DIR/02a-driver-request.json" <<'PYEOF'
import json, sys
run_id = sys.argv[1]
outpath = sys.argv[2]

driver_prompt = """The plan of action has been written to /opt/cpc/state/STATUS.md by the senior planner. Read it now using host_read_file('/opt/cpc/state/STATUS.md').

Execute the plan step by step:
- Use code_with_qwen3 when you need to write or modify code (give it a tight spec).
- Use check_with_nemotron after each significant unit of work to verify correctness.
- Use host_write_file to update /opt/cpc/state/STATUS.md after each step (append under '## Execution log' \u2014 preserve what's already there).
- When the plan is complete, return a final summary (one or two sentences)."""

req = {
    "model": "gpt-oss-20b",
    "task": {
        "name": f"phased-execution-{run_id}",
        "model": "gpt-oss-20b",
        "user_prompt": driver_prompt,
        "mcp_servers": ["host_ops", "model_router"],
        "tool_filter": ["host_read_file", "host_write_file", "plan_with_nemotron", "code_with_qwen3", "check_with_nemotron"],
        "max_iterations": 30
    }
}
with open(outpath, 'w') as f:
    json.dump(req, f, indent=2)
print(f"Wrote driver request to {outpath}")
PYEOF

EXEC_START=$(date +%s)
curl -sS --no-buffer -m 900 -X POST http://127.0.0.1:8003/run \
  -H "Content-Type: application/json" \
  --data @"$TRANSCRIPT_DIR/02a-driver-request.json" \
  > "$TRANSCRIPT_DIR/02b-execution.sse" 2>&1
EXEC_DUR=$(($(date +%s) - EXEC_START))

cp "$STATUS_FILE" "$TRANSCRIPT_DIR/03-final-status.md"

log "Phase 2: complete (${EXEC_DUR}s)"
log "Run complete. Transcripts at $TRANSCRIPT_DIR"

# --- Summary ---
echo ""
echo "========================================"
echo "  Phase-Swap Orchestrator — Run Report"
echo "========================================"
echo ""
echo "Run ID:            $RUN_ID"
echo "Planner model:     $PLANNER_MODEL"
echo "Plan duration:     ${PLAN_DUR}s"
echo "Execution duration: ${EXEC_DUR}s"
echo "Total:             $((PLAN_DUR + EXEC_DUR))s"
echo ""
echo "Phase 1 artifacts: $TRANSCRIPT_DIR/01*"
echo "Phase 2 artifacts: $TRANSCRIPT_DIR/02*"
echo "Final status:      $TRANSCRIPT_DIR/03-final-status.md"
echo ""

# Token summary if available
if [[ -f "$TRANSCRIPT_DIR/01b-plan-response.json" ]]; then
  echo "--- Phase 1 Token Usage ---"
  python3 - "$TRANSCRIPT_DIR/01b-plan-response.json" <<'PYEOF' || true
import json, sys
d = json.load(open(sys.argv[1]))
u = d.get('usage', {})
print(f"  Prompt tokens:     {u.get('prompt_tokens', 'N/A')}")
print(f"  Completion tokens: {u.get('completion_tokens', 'N/A')}")
print(f"  Total tokens:      {u.get('total_tokens', 'N/A')}")
PYEOF
fi

if [[ -f "$TRANSCRIPT_DIR/02b-execution.sse" ]]; then
  echo "--- Phase 2 SSE Events ---"
  grep -c '^' "$TRANSCRIPT_DIR/02b-execution.sse" 2>/dev/null && echo "  (total lines in SSE)" || true
fi

echo ""
echo "Done."
