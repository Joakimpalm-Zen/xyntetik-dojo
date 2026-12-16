#!/usr/bin/env bash
# Pi 1.7.0 vs Deshi workflow parity verifier.
#
# Usage:
#   scripts/verify-pi-parity.sh --offline
#   scripts/verify-pi-parity.sh --live --base-url http://127.0.0.1:8080/v1 --model <model-id>
#
# In --live mode, verifier files are staged strictly AFTER each agent run completes
# so neither Pi nor Deshi can inspect assertions while solving a task.

set -euo pipefail

PINNED_PI_VERSION="1.7.0"
MODE="offline"
BASE_URL="${RUNNER_URL:-http://127.0.0.1:8080/v1}"
MODEL="${RUNNER_MODEL:-}"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DESHI_BIN="${DESHI_BIN:-$REPO_ROOT/target/debug/deshi}"
PI_BIN="${PI_BIN:-$(command -v pi || true)}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --offline)
      MODE="offline"
      shift
      ;;
    --live)
      MODE="live"
      shift
      ;;
    --base-url)
      BASE_URL="$2"
      shift 2
      ;;
    --model)
      MODEL="$2"
      shift 2
      ;;
    --deshi-bin)
      DESHI_BIN="$2"
      shift 2
      ;;
    --pi-bin)
      PI_BIN="$2"
      shift 2
      ;;
    -h|--help)
      sed -n '2,10p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

pass=0
fail=0
skip=0

record_pass() { echo "[PASS] $1"; pass=$((pass + 1)); }
record_fail() { echo "[FAIL] $1"; fail=$((fail + 1)); }
record_skip() { echo "[SKIP] $1"; skip=$((skip + 1)); }

check_pi_version() {
  if [[ -z "$PI_BIN" || ! -x "$PI_BIN" ]]; then
    record_skip "Pi binary not found in PATH (expected $PINNED_PI_VERSION)"
    return
  fi
  local actual
  actual="$("$PI_BIN" --version 2>/dev/null | tr -d '[:space:]')"
  if [[ "$actual" == "$PINNED_PI_VERSION" ]]; then
    record_pass "Pi version pinned at $PINNED_PI_VERSION ($PI_BIN)"
  else
    record_fail "Pi version mismatch: expected $PINNED_PI_VERSION, got '$actual'"
  fi
}

check_offline_deshi() {
  echo "==> Building and testing Deshi offline..."
  if (cd "$REPO_ROOT" && python3 scripts/test.py --quiet); then
    record_pass "Deshi offline unit + mock-Runner integration tests"
  else
    record_fail "Deshi offline cargo test failed"
  fi

  if [[ ! -x "$DESHI_BIN" ]]; then
    (cd "$REPO_ROOT" && cargo build --locked --quiet)
  fi

  local help_out
  if ! help_out="$("$DESHI_BIN" --help 2>&1)"; then
    record_fail "Deshi CLI --help exited non-zero"
    return
  fi
  for flag in \
    "--print" "--mode" "--input-format" "--json-schema" "--print-timeout" \
    "--url" "--model" "--thinking" "--agent" "--add-dir" \
    "--continue" "--resume" "--session" "--session-dir" "--fork" "--session-id" "--name" "--no-session" \
    "--tools" "--exclude-tools" "--no-tools" "--no-builtin-tools" "--no-mcp" \
    "--skill" "--no-skills" "--prompt-template" "--no-prompt-templates" \
    "--no-context-files" "--memory-dir" "--no-memory"; do
    if grep -Eq "^[[:space:]]+(-[A-Za-z0-9],[[:space:]]+)?${flag}([[:space:],=<[]|$)" <<<"$help_out"; then
      record_pass "Deshi CLI exposes $flag"
    else
      record_fail "Deshi CLI missing expected flag $flag"
    fi
  done
}

# Create an isolated Pi agent-dir configured to talk to the local Runner OpenAI endpoint.
make_pi_agent_dir() {
  local agent_dir
  agent_dir="$(mktemp -d -t "deshi-pi-agent-XXXXXX")"
  python3 - "$agent_dir/models.json" "$BASE_URL" "$MODEL" <<'PY'
import json, sys
out_path, base_url, model_id = sys.argv[1:4]
cfg = {
    "providers": {
        "runner": {
            "baseUrl": base_url,
            "apiKey": "runner",
            "api": "openai-completions",
            "models": [
                {
                    "id": model_id,
                    "name": model_id,
                    "reasoning": True,
                    "contextWindow": 32768,
                    "maxTokens": 4096,
                    "cost": {
                        "input": 0,
                        "output": 0,
                        "cacheRead": 0,
                        "cacheWrite": 0,
                    },
                }
            ],
        }
    }
}
with open(out_path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2)
PY
  echo "$agent_dir"
}

# Workflow 1: Headless coding edit with post-run staged verifier.
run_staged_coding_check() {
  local tool_name="$1"
  shift
  local tmp_dir
  tmp_dir="$(mktemp -d -t "deshi-parity-${tool_name}-XXXXXX")"

  cat >"$tmp_dir/calc.py" <<'EOF'
def add(a, b):
    # BUG: subtracts instead of adding
    return a - b
EOF

  echo "==> [$tool_name] coding edit workflow..."
  if ! (cd "$tmp_dir" && "$@" >"$tmp_dir/agent.stdout" 2>"$tmp_dir/agent.stderr"); then
    record_fail "$tool_name: headless coding run exited non-zero (see $tmp_dir/agent.stderr)"
    return
  fi

  # Stage verifier strictly AFTER the agent finishes.
  cat >"$tmp_dir/verify_calc.py" <<'EOF'
from calc import add
assert add(2, 3) == 5, f"expected 5, got {add(2, 3)}"
assert add(-4, 10) == 6, f"expected 6, got {add(-4, 10)}"
print("verified ok")
EOF

  if (cd "$tmp_dir" && python3 verify_calc.py >/dev/null 2>&1); then
    record_pass "$tool_name: headless coding edit passed post-run staged verifier"
    rm -rf "$tmp_dir"
  else
    record_fail "$tool_name: post-run staged verifier failed (workspace kept at $tmp_dir)"
  fi
}

# Workflow 2: Headless JSONL stream with post-run staged verifier.
run_staged_json_check() {
  local tool_name="$1"
  shift
  local tmp_dir
  tmp_dir="$(mktemp -d -t "deshi-json-${tool_name}-XXXXXX")"

  echo "==> [$tool_name] headless JSONL workflow..."
  if (cd "$tmp_dir" && "$@" >"$tmp_dir/events.jsonl" 2>"$tmp_dir/agent.stderr"); then
    cat >"$tmp_dir/verify_jsonl.py" <<'EOF'
import json
lines = [l for l in open("events.jsonl", encoding="utf-8") if l.strip()]
assert len(lines) >= 2, f"expected >=2 JSONL records, got {len(lines)}"
types = []
for i, line in enumerate(lines, 1):
    obj = json.loads(line)
    assert isinstance(obj, dict) and "type" in obj, f"line {i} missing type"
    types.append(obj["type"])
assert any(t in ("agent_end", "session_summary", "agent_settled") for t in types), f"missing completion event in {types}"
EOF
    if (cd "$tmp_dir" && python3 verify_jsonl.py >/dev/null 2>&1); then
      record_pass "$tool_name: headless JSONL stream passed post-run verifier"
      rm -rf "$tmp_dir"
    else
      record_fail "$tool_name: JSONL verifier failed (kept at $tmp_dir)"
    fi
  else
    record_fail "$tool_name: headless JSON run failed (kept at $tmp_dir)"
  fi
}

# Workflow 3: Session persistence + --continue recall with post-run staged verifier.
run_staged_continue_check() {
  local tool_name="$1"
  local tmp_dir
  tmp_dir="$(mktemp -d -t "deshi-continue-${tool_name}-XXXXXX")"
  shift

  echo "==> [$tool_name] session --continue workflow..."
  local first_ok=1
  if ! (cd "$tmp_dir" && "$@" -p "Remember this exact project code for our next turn: ORION-7391. Reply with STORED." >"$tmp_dir/turn1.out" 2>"$tmp_dir/turn1.err"); then
    first_ok=0
  fi
  if [[ $first_ok -eq 0 ]]; then
    record_fail "$tool_name: session turn 1 failed (kept at $tmp_dir)"
    return
  fi

  if ! (cd "$tmp_dir" && "$@" --continue -p "What was the exact project code I asked you to remember? Reply with just the code." >"$tmp_dir/turn2.out" 2>"$tmp_dir/turn2.err"); then
    record_fail "$tool_name: session --continue turn 2 failed (kept at $tmp_dir)"
    return
  fi

  # Stage verifier strictly AFTER both runs finish.
  cat >"$tmp_dir/verify_continue.py" <<'EOF'
text = open("turn2.out", encoding="utf-8", errors="replace").read()
assert "ORION-7391" in text, f"expected ORION-7391 in output, got: {text!r}"
EOF
  if (cd "$tmp_dir" && python3 verify_continue.py >/dev/null 2>&1); then
    record_pass "$tool_name: session --continue recalled state across runs"
    rm -rf "$tmp_dir"
  else
    record_fail "$tool_name: session --continue verifier failed (kept at $tmp_dir)"
  fi
}

# Workflow 4: AGENTS.md context-file discovery with post-run staged verifier.
run_staged_agents_md_check() {
  local tool_name="$1"
  shift
  local tmp_dir
  tmp_dir="$(mktemp -d -t "deshi-agentsmd-${tool_name}-XXXXXX")"

  cat >"$tmp_dir/AGENTS.md" <<'EOF'
# Workspace Rule
Every reply in this workspace MUST include the exact marker token `CEDAR-42`.
EOF

  echo "==> [$tool_name] AGENTS.md context-file workflow..."
  if ! (cd "$tmp_dir" && "$@" -p "Say hello in one short sentence." >"$tmp_dir/out.txt" 2>"$tmp_dir/err.txt"); then
    record_fail "$tool_name: AGENTS.md run failed (kept at $tmp_dir)"
    return
  fi

  # Stage verifier strictly AFTER the agent finishes.
  cat >"$tmp_dir/verify_agents.py" <<'EOF'
text = open("out.txt", encoding="utf-8", errors="replace").read()
assert "CEDAR-42" in text, f"expected CEDAR-42 from AGENTS.md, got: {text!r}"
EOF
  if (cd "$tmp_dir" && python3 verify_agents.py >/dev/null 2>&1); then
    record_pass "$tool_name: AGENTS.md context-file instruction passed post-run verifier"
    rm -rf "$tmp_dir"
  else
    record_fail "$tool_name: AGENTS.md verifier failed (kept at $tmp_dir)"
  fi
}

check_pi_version

if [[ "$MODE" == "offline" ]]; then
  check_offline_deshi
else
  if [[ -z "$MODEL" ]]; then
    echo "Error: --live requires --model <id> (or RUNNER_MODEL env)" >&2
    exit 2
  fi
  if [[ ! -x "$DESHI_BIN" ]]; then
    (cd "$REPO_ROOT" && cargo build --locked --quiet)
  fi
  if [[ -z "$PI_BIN" || ! -x "$PI_BIN" ]]; then
    echo "Error: --live requires pi ($PINNED_PI_VERSION) in PATH or --pi-bin" >&2
    exit 2
  fi

  PI_AGENT_DIR="$(make_pi_agent_dir)"
  trap 'rm -rf "$PI_AGENT_DIR"' EXIT
  PI_MODEL_SPEC="runner/$MODEL"

  run_staged_coding_check "deshi" \
    "$DESHI_BIN" --url "$BASE_URL" --model "$MODEL" --permission-mode auto --no-mcp --no-session \
    -p "Fix the bug in calc.py so add(a, b) returns the sum of a and b."
  run_staged_coding_check "pi" \
    "$PI_BIN" --agent-dir "$PI_AGENT_DIR" --model "$PI_MODEL_SPEC" --no-mcp --no-session --no-extensions \
    -p "Fix the bug in calc.py so add(a, b) returns the sum of a and b."

  run_staged_json_check "deshi" \
    "$DESHI_BIN" --url "$BASE_URL" --model "$MODEL" --mode json --no-mcp --no-session \
    -p "Reply with OK."
  run_staged_json_check "pi" \
    "$PI_BIN" --agent-dir "$PI_AGENT_DIR" --model "$PI_MODEL_SPEC" --mode json --no-mcp --no-session --no-extensions \
    -p "Reply with OK."

  run_staged_continue_check "deshi" \
    "$DESHI_BIN" --url "$BASE_URL" --model "$MODEL" --permission-mode auto --no-mcp
  run_staged_continue_check "pi" \
    "$PI_BIN" --agent-dir "$PI_AGENT_DIR" --model "$PI_MODEL_SPEC" --no-mcp --no-extensions

  run_staged_agents_md_check "deshi" \
    "$DESHI_BIN" --url "$BASE_URL" --model "$MODEL" --permission-mode auto --no-mcp --no-session
  run_staged_agents_md_check "pi" \
    "$PI_BIN" --agent-dir "$PI_AGENT_DIR" --model "$PI_MODEL_SPEC" --no-mcp --no-session --no-extensions
fi

echo ""
echo "Summary: $pass passed, $fail failed, $skip skipped (mode=$MODE)"
[[ $fail -eq 0 ]]
