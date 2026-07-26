# Recovering from "claude-mem worker unreachable for N consecutive hooks"

## The symptom

Every prompt you type is rejected before Claude Code sees it:

```
UserPromptSubmit operation blocked by hook:
[export PATH=... node "$_P/scripts/bun-runner.js" "$_P/scripts/worker-service.cjs" hook claude-code session-init]:
claude-mem worker unreachable for 59 consecutive hooks.

Original prompt: correct hook issue
```

The wall of shell in the middle is just the `claude-mem` plugin's hook command
locating its own install directory. It is noise. The real message is the last
line, and the number in it is a counter that only goes up.

## What is actually wrong

Nothing is wrong with your repository, your prompt, or Claude Code. The
[`thedotmack/claude-mem`](https://github.com/thedotmack/claude-mem) plugin runs a
background HTTP worker (default `127.0.0.1:37777`) and registers a
`UserPromptSubmit` hook that calls it on every prompt.

1. The worker dies, hangs, or never binds its port. On Windows the usual cause
   is a plugin update leaving an orphaned `LISTENING` socket on 37777, so the
   new worker cannot bind and the old one answers nothing.
2. Each failed hook increments `consecutiveFailures` in
   `~/.claude-mem/state/hook-failures.json`.
3. Once that count passes `CLAUDE_MEM_HOOK_FAIL_LOUD_THRESHOLD` (default `3`),
   the hook stops failing quietly and starts exiting non-zero.
4. Claude Code honours a non-zero `UserPromptSubmit` hook by blocking the
   prompt.

There is no circuit breaker, so it never heals itself — the count at 59 means it
had been failing for a long time before it started blocking you. This is a known
upstream defect, still open across several issues:
[#2966](https://github.com/thedotmack/claude-mem/issues/2966),
[#2926](https://github.com/thedotmack/claude-mem/issues/2926),
[#2899](https://github.com/thedotmack/claude-mem/issues/2899),
[#2292](https://github.com/thedotmack/claude-mem/issues/2292),
[#2095](https://github.com/thedotmack/claude-mem/issues/2095).

## The fix

Run this **on the machine where the prompt is being blocked**, from any shell —
Git Bash on Windows, or bash/zsh on macOS and Linux:

```bash
./scripts/fix-claude-mem-hook.sh --dry-run   # see the diagnosis, change nothing
./scripts/fix-claude-mem-hook.sh             # apply the repair
```

It works through the failure in order:

| Step | Action |
| --- | --- |
| 1 | Finds your plugin install (highest version in the plugin cache, skipping `.orphaned_at` dirs) |
| 2 | Reports the current failure count and probes `GET /api/health` |
| 3 | Identifies any process squatting on the worker port — and only offers to kill it if it is a `node`/`bun` process |
| 4 | If the port cannot be freed, relocates the worker to a free port via `CLAUDE_MEM_WORKER_PORT` in `~/.claude-mem/settings.json` |
| 5 | Deletes stale `worker.pid` / `worker.json` / `supervisor.json` so the spawner stops deferring to a dead PID |
| 6 | Deletes `hook-failures.json` — **this is what unblocks your prompts** |
| 7 | Restarts the worker and waits up to 15s for it to answer `/api/health` |

Start a new Claude Code session afterwards.

### Options

| Flag | Effect |
| --- | --- |
| `--dry-run` | Diagnose only; every mutation is printed instead of performed |
| `--yes` | Don't prompt before killing a process or relocating the port |
| `--fail-open` | Set `CLAUDE_MEM_HOOK_FAIL_LOUD_THRESHOLD=1000000` in `~/.claude/settings.json` so a future outage degrades memory capture instead of blocking prompts |
| `--disable` | Print the `/plugin disable claude-mem@thedotmack` command to turn the hooks off entirely |

`--fail-open` is worth running once even after a successful repair. It is the
difference between "memory capture is broken" and "I cannot use Claude Code."

## If you are locked out right now

The hook blocks prompts, which means you may not be able to ask Claude to fix
this for you. Two ways out without a working prompt:

**Delete the counter by hand.** This alone restores prompting immediately,
because the block is driven entirely by that file:

```bash
rm ~/.claude-mem/state/hook-failures.json          # macOS / Linux / Git Bash
del "%USERPROFILE%\.claude-mem\state\hook-failures.json"   # cmd.exe
```

That buys you three prompts before it blocks again, which is enough to run the
script. Fix the worker in the same sitting.

**Or disable the plugin**, which needs a slash command rather than a prompt, so
it is not affected by the hook:

```
/plugin disable claude-mem@thedotmack
```

## Verifying the worker yourself

```bash
curl http://127.0.0.1:37777/api/health          # expect HTTP 200
cat ~/.claude-mem/state/hook-failures.json      # expect absent, or a low count
ls ~/.claude-mem/logs/                          # worker startup errors land here
```

Windows, to find what holds the port:

```powershell
Get-NetTCPConnection -LocalPort 37777      # note the OwningProcess
Get-Process -Id <pid>                      # an error here means it is an orphaned socket
```

An orphaned socket that `taskkill` reports as "process not found" cannot be
reclaimed — that is exactly the case where the script's port relocation is the
only fix, short of a reboot.

## Note on this repository

This failure lives in your local Claude Code install (`~/.claude` and
`~/.claude-mem`), not in this repo. Cloud sessions have no `claude-mem` plugin
installed, so the hook cannot fire there. The script is checked in here so it is
available on whichever machine hits the problem.
