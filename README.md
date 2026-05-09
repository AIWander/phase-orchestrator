# Phase Orchestrator

Two-phase multi-agent orchestration for AIWander Droplet (AMD MI300X).

## Architecture

- **20B Driver** (gpt-oss-20B, :8007): Always-loaded agent driver. Persists across phases.
- **Phase 1 — Planning**: Nemotron-3-Super-120B (:8008) writes a structured plan to STATUS.md
- **Phase 2 — Execution**: Nemotron-49B (:8005, checker) + Qwen3-Coder-30B (:8006, coder) execute the plan

## Usage

```bash
# Full orchestrated run (plan + execute)
bash run_phased.sh "Your task description here"

# Swap models without running a task
bash swap_phase.sh phase1-plan
bash swap_phase.sh phase2-execute
```

## VRAM Budget

| Phase | Models | ~VRAM |
|-------|--------|-------|
| Phase 1 | 120B Q6_K + 20B Q4_K_M | ~125 GB |
| Phase 2 | 49B Q6_K + 30B Q8_0 + 20B Q4_K_M | ~84 GB |

## Output

Transcripts saved to `/opt/cpc/transcripts/phased-YYYYMMDD-HHMMSS/`
