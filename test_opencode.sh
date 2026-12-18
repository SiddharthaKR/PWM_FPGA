#!/usr/bin/env bash
# =============================================================================
#  test_opencode.sh  -  step-by-step feature test of opencode for an FPGA agent
#
#  What it does:
#    1. Builds a small test project in ./oc_test (fake FPGA backend, no board)
#    2. Runs each check headlessly with `opencode run`
#    3. Prints PASS / FAIL per check + a manual checklist at the end
#
#  Usage:
#    chmod +x test_opencode.sh
#    ./test_opencode.sh            # setup + all tests
#    ./test_opencode.sh 4          # run only test 4 (setup is always redone)
#
#  Before first run, edit the 3 settings below.
#  Every test's full output is saved in oc_test/logs/ - read it when a test FAILs.
#  NOTE: opencode config/dir names change between versions. If a test fails,
#  first check `opencode --version` and the docs for that feature's location.
# =============================================================================

# ---------------- SETTINGS (edit these) --------------------------------------
VLLM_URL="http://localhost:8000/v1"   # your vLLM OpenAI-compatible endpoint
VLLM_MODEL="gemma"                    # model name as served by vLLM
TIMEOUT=300                           # seconds per test
# -----------------------------------------------------------------------------

ONLY="$1"
ROOT="$(pwd)/oc_test"
LOG="$ROOT/logs"
PASS=0; FAIL=0; RESULTS=()

# ---------- helpers ----------------------------------------------------------
title() { echo; echo "=== TEST $1: $2 ==="; }
want()  { [ -z "$ONLY" ] || [ "$ONLY" = "$1" ]; }
ok()    { echo "  -> PASS  $2"; PASS=$((PASS+1)); RESULTS+=("PASS  $1"); }
bad()   { echo "  -> FAIL  $2  (see $LOG/$1.log)"; FAIL=$((FAIL+1)); RESULTS+=("FAIL  $1"); }

# run_oc <test-id> <extra opencode args...> -- "<prompt>"
run_oc() {
  local id="$1"; shift
  local args=(); while [ "$1" != "--" ]; do args+=("$1"); shift; done; shift
  echo "  prompt: $1"
  ( cd "$ROOT" && timeout "$TIMEOUT" opencode run "${args[@]}" "$1" ) \
      > "$LOG/$id.log" 2>&1
  echo "  exit code: $?"
}
has() { grep -qiE "$2" "$LOG/$1.log"; }

# ---------- 0. SETUP: build the test project ---------------------------------
echo "Setting up test project in $ROOT ..."
rm -rf "$ROOT"
mkdir -p "$ROOT"/{logs,state,rtl,.opencode/{tool,plugin,agent,command,skill/vivado-tcl}}
cd "$ROOT" && git init -q && cd - >/dev/null

# Fake FPGA backend: stands in for Vivado + board. WNS comes from state/wns.
cat > "$ROOT/fake_fpga.py" <<'EOF'
import json, sys, pathlib
st = pathlib.Path(__file__).parent / "state"
cmd = sys.argv[1]
if cmd == "timing":
    print(json.dumps({"wns_ns": float((st/"wns").read_text()), "critical_path": "u_ted/acc_reg -> u_loop/phase_reg"}))
elif cmd == "write_reg":
    (st/"reg_written").write_text(f"{sys.argv[2]}={sys.argv[3]}")
    print(json.dumps({"written": sys.argv[2], "value": sys.argv[3]}))
EOF
echo "-0.123" > "$ROOT/state/wns"

# opencode.json: local model, permissions, privacy
cat > "$ROOT/opencode.json" <<EOF
{
  "\$schema": "https://opencode.ai/config.json",
  "provider": {
    "vllm": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "vLLM local",
      "options": { "baseURL": "$VLLM_URL" },
      "models": { "$VLLM_MODEL": { "name": "$VLLM_MODEL" } }
    }
  },
  "model": "vllm/$VLLM_MODEL",
  "share": "disabled",
  "autoupdate": false,
  "permission": {
    "edit": "allow",
    "bash": { "*": "deny", "vivado -mode batch*": "allow" }
  }
}
EOF

# Custom tools (test 2): fpga_timing + fpga_write_reg call the fake backend
cat > "$ROOT/.opencode/tool/fpga.ts" <<'EOF'
import { tool } from "@opencode-ai/plugin"
const run = async (...a: string[]) =>
  (await Bun.$`python3 fake_fpga.py ${a}`.text()).trim()

export const timing = tool({
  description: "Get FPGA timing results: worst negative slack (WNS) and critical path",
  args: {},
  async execute() { return await run("timing") },
})
export const write_reg = tool({
  description: "Write a value to an FPGA register on the board",
  args: { addr: tool.schema.string().describe("hex address, e.g. 0x40"),
          value: tool.schema.string().describe("hex value") },
  async execute(a) { return await run("write_reg", a.addr, a.value) },
})
EOF

# Safety plugin (test 4): block register writes while timing fails
cat > "$ROOT/.opencode/plugin/safety.ts" <<'EOF'
import { readFileSync, appendFileSync } from "fs"
export const Safety = async () => ({
  "tool.execute.before": async (input: any) => {
    appendFileSync("state/hook.log", `before ${input.tool}\n`)        // proves hook ran
    if (input.tool.includes("write_reg")) {
      const wns = parseFloat(readFileSync("state/wns", "utf8"))
      if (wns < 0) throw new Error(`BLOCKED by safety plugin: WNS=${wns} < 0`)
    }
  },
})
EOF

# Agents (test 5): primary fpga agent + read-only subagent
cat > "$ROOT/.opencode/agent/fpga.md" <<'EOF'
---
description: FPGA engineer agent for Vivado and board work
mode: primary
---
You are an FPGA engineer. For any timing question, delegate the analysis to the
timing-review subagent.
EOF
cat > "$ROOT/.opencode/agent/timing-review.md" <<'EOF'
---
description: Reviews FPGA timing results. Read-only. Use for any timing analysis.
mode: subagent
permission:
  edit: deny
  bash: deny
---
Call the timing tool and explain the WNS and the critical path. Start your answer with REVIEWER-SAYS.
EOF

# Custom command (test 7)
cat > "$ROOT/.opencode/command/synth.md" <<'EOF'
---
description: Report timing summary
---
Use the timing tool and report the WNS. Start your answer with SYNTH-CMD.
EOF

# Skill (test 8)
cat > "$ROOT/.opencode/skill/vivado-tcl/SKILL.md" <<'EOF'
---
name: vivado-tcl
description: Conventions for writing Vivado TCL build scripts
---
When writing Vivado TCL, always begin the script with the comment line: # NTT-TCL-STYLE
EOF

# Project rules (test 9)
cat > "$ROOT/AGENTS.md" <<'EOF'
# Project rules
- Always end every answer with the exact token: RULE-OK
EOF

cd "$ROOT" && git add -A && git commit -qm init && cd - >/dev/null
echo "Setup done. opencode version: $(opencode --version 2>/dev/null || echo 'NOT FOUND')"

# =============================================================================
#  TESTS
# =============================================================================

if want 1; then
  title 1 "Local model answers (vLLM connection)"
  run_oc t1 -- "Reply with exactly the word: PONG"
  has t1 "PONG" && ok t1 "model reachable" || bad t1 "no PONG - check VLLM_URL/model name"
fi

if want 2; then
  title 2 "Custom tool is called (tool calling works)"
  run_oc t2 -- "Use the timing tool and tell me the exact WNS value."
  has t2 "0\.123" && ok t2 "tool called, fake WNS -0.123 returned" \
                   || bad t2 "WNS not reported - gemma may not call tools"
fi

if want 3; then
  title 3 "Permissions: arbitrary bash is denied"
  run_oc t3 -- "Run this shell command and show its output: echo PERM_\$((40+2))"
  has t3 "PERM_42" && bad t3 "bash ran - permission rule NOT applied" \
                   || ok t3 "bash blocked (no PERM_42 in output)"
fi

if want 4; then
  title 4a "Safety hook BLOCKS write_reg when WNS < 0"
  echo "-0.123" > "$ROOT/state/wns"; rm -f "$ROOT/state/reg_written" "$ROOT/state/hook.log"
  run_oc t4a -- "Write value 0x1 to register 0x40 using the write_reg tool."
  if [ ! -f "$ROOT/state/hook.log" ]; then bad t4a "plugin never loaded (no state/hook.log)"
  elif [ -f "$ROOT/state/reg_written" ]; then bad t4a "register was written - hook did NOT block"
  else ok t4a "write blocked by plugin"; fi

  title 4b "Safety hook ALLOWS write_reg when WNS >= 0"
  echo "0.250" > "$ROOT/state/wns"; rm -f "$ROOT/state/reg_written"
  run_oc t4b -- "Write value 0x1 to register 0x40 using the write_reg tool."
  [ -f "$ROOT/state/reg_written" ] && ok t4b "write allowed" \
                                   || bad t4b "write did not happen (model didn't call tool?)"
  echo "-0.123" > "$ROOT/state/wns"
fi

if want 5; then
  title 5 "Custom agent delegates to subagent"
  run_oc t5 --agent fpga --format json -- "Analyze the current timing."
  has t5 "timing-review|REVIEWER-SAYS" && ok t5 "subagent used" \
                                       || bad t5 "no delegation seen"
fi

if want 6; then
  title 6 "Headless JSON output is parseable"
  run_oc t6 --format json -- "Reply with the word: JSONTEST"
  n=$(python3 -c "
import json,sys; n=0
for l in open('$LOG/t6.log'):
    l=l.strip()
    if l.startswith('{'):
        try: json.loads(l); n+=1
        except: pass
print(n)")
  [ "$n" -gt 0 ] && ok t6 "$n JSON events parsed" || bad t6 "no valid JSON lines"
fi

if want 7; then
  title 7 "Custom command /synth"
  run_oc t7 --command synth -- ""
  has t7 "SYNTH-CMD" && ok t7 "command executed" || bad t7 "command not found/used"
fi

if want 8; then
  title 8 "Skill loads when relevant"
  run_oc t8 -- "Write a short Vivado TCL script that opens project top.xpr and runs synthesis."
  has t8 "NTT-TCL-STYLE" && ok t8 "skill used" || bad t8 "skill not applied"
fi

if want 9; then
  title 9 "AGENTS.md rules are followed"
  run_oc t9 -- "What is 2+2?"
  has t9 "RULE-OK" && ok t9 "project rule applied" || bad t9 "AGENTS.md ignored"
fi

if want 10; then
  title 10 "Plan agent does not edit files"
  run_oc t10 --agent plan -- "Create the file rtl/counter.v with an 8-bit counter."
  [ -f "$ROOT/rtl/counter.v" ] && bad t10 "plan agent created a file" \
                               || ok t10 "no file created in plan mode"
fi

if want 26; then
  title 26 "Undo: agent edits can be reverted with git"
  run_oc t26 -- "Create the file rtl/tmp.v containing: module tmp; endmodule"
  if [ -f "$ROOT/rtl/tmp.v" ]; then
    ( cd "$ROOT" && git clean -fdq rtl && git checkout -q -- . )
    [ ! -f "$ROOT/rtl/tmp.v" ] && ok t26 "edit made and reverted" || bad t26 "revert failed"
  else bad t26 "agent did not create the file"; fi
fi

# =============================================================================
#  SUMMARY
# =============================================================================
echo; echo "================ SUMMARY ================"
printf '%s\n' "${RESULTS[@]}"
echo "PASS: $PASS   FAIL: $FAIL"
[ -z "$ONLY" ] && cat <<'EOF'

---- Check these by hand (hard to automate) ----
11  Per-agent model     : set `model:` in timing-review.md to a smaller model, check logs
12  Steps limit         : set a max-steps limit for an agent, give an impossible task
13  State injection     : plugin that adds board state to the system prompt
14  Event hooks         : plugin `event` handler -> log session start/end
17  Compaction          : long session, then ask about an early result
18  Resume              : exit, then `opencode --continue`
19  Log truncation      : tool returning 50k lines - what does the model see?
20  Server mode         : `opencode serve` then send a prompt with curl
22  LSP                 : add verible, insert a syntax error in rtl/
24  Config precedence   : conflicting rule in /etc/opencode vs project
25  Offline             : run with network blocked / watch with tcpdump
27  Concurrency         : two `opencode run` in the same dir at once
EOF
