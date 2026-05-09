# Phase-Swap Orchestrator

Two-phase agent orchestrator that runs a 120B planning model and a 49B+30B+20B executor trio on a single AMD MI300X GPU, swapping VRAM between phases.

## Architecture

```
Phase 1 (planner exclusive, ~113 GB VRAM):
  llama-server :8008 -> Nemotron-3-Super-120B-A12B Q6_K
  -> writes plan to /opt/cpc/state/STATUS.md
  -> tmux kill (frees VRAM)

Phase 2 (executor trio, ~84 GB VRAM):
  llama-server :8005 -> Nemotron-Super-49B-v1.5 Q6_K  (checker + plan steward)
  llama-server :8006 -> Qwen3-Coder-30B-A3B Q8_0       (coder)
  llama-server :8007 -> gpt-oss-20B Q4_K_M             (driver / tool caller)

  Driver loop:
    - Reads STATUS.md
    - Calls plan_with_nemotron / code_with_qwen3 / check_with_nemotron via model_router
    - Writes step-progress back to STATUS.md via host_ops
```

The result is **unlimited intelligence without VRAM ceiling** -- the 120B planner only lives during planning, then the executor trio takes over.

## Usage

```bash
# Simple task
bash run_phased.sh "Write a Python function that does X"

# Task from file
bash run_phased.sh --task-file task.md
```

Transcripts are saved to `/opt/cpc/transcripts/phased-<timestamp>/`.

## Requirements

- AMD MI300X (192 GB VRAM) or equivalent
- llama.cpp with ROCm support
- mcpconfig orchestrator running on :8003
- Model files: Nemotron-3-Super-120B Q6_K, Nemotron-Super-49B Q6_K, Qwen3-Coder-30B Q8_0, gpt-oss-20B Q4_K_M

## Demo Results

Tested on AMD MI300X with ROCm 6.4:

| Metric | Smoke Test | Demo Run |
|--------|-----------|----------|
| Planner model | Nemotron-3-Super-120B | Nemotron-3-Super-120B |
| Plan time | 7s | 14s |
| Plan tokens | 721 | 1,349 |
| Execution time | 71s | 64s |
| Total time | 78s | 78s |
| Tool calls | 32 | 50 |
| Iterations | ~25 | 25 |

The demo run produced a complete `total_bytes()` Python function with 3 unit tests (all-existing, all-missing, mixed) -- all passing.

## Fallback

If the 120B model fails to load (architecture not supported by the llama.cpp build), the orchestrator automatically falls back to Nemotron-49B as the planner.

## License

MIT
