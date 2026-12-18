---
name: sky
description: Run a task in visible Mac apps through ChatGPT Skydive with the `sky` CLI (run, wait, status, jobs, check, setup). Safe when many sessions call at once (fair queue, sent at most once, job ids). Use for "ask Skydive", "do this on my Mac's screen", "read what's in that app window", "drive a native Mac app", "sky run". Not for web pages (use browser tools), work a shell or API can do, or voice.
---

# Sky: Skydive through `sky` (machine layer)

`sky` sends one plain-language task to Skydive, which sees and controls the real desktop, and
returns the answer. Many sessions may call it at once: they wait in a fair queue, one task drives
Skydive at a time, and the human's own Skydive use counts as busy. A sent task is **never** sent
again by `sky`; you follow it by job id instead.

## 0. Install (once per Mac)

Needs macOS 14+, ChatGPT with Skydive, and the Swift toolchain (`xcode-select --install`).
In Claude Code the plugin puts `sky` on PATH; the first call builds it (about a minute).
Elsewhere (Codex, a terminal), run `scripts/install.sh` from this plugin (two folders up from
this skill); it copies `sky` to `~/.local/bin`. Then the user runs `sky setup` once.
To skip permission prompts, the user may allow `Bash(sky *)` (Claude) or `prefix_rule(pattern=["sky"],
decision="allow")` (Codex); suggest it, never add it yourself.

## 1. Before the first task

```
sky check --json        # never launches or touches the UI
```
- exit 0: ready. Also shows `slot_busy` (a task or session holds Skydive), `holder` (its pid and
  job) and `waiting` (sessions queued). Busy is fine: `sky run` waits its turn.
- exit 77 (`permissions: missing`): the app running your shell needs Accessibility. Ask the user to
  run `sky setup` (macOS prompt, Touch ID). Never try to grant it yourself.
- exit 69: Skydive not running / store unavailable. `sky run` opens Skydive through ChatGPT
  unless you pass `--no-launch`; if it still fails, report the message to the user.

## 2. Write the task

Skydive does exactly what the words say, on the real screen. So:
- One goal per task, self-contained (Skydive doesn't see your conversation).
- Say what it must NOT do when you only need to look: "Without clicking or typing, …".
- Ask for the answer's shape: "Answer with just the number."
- Never put secrets, passwords or tokens in a task or ask for them in an answer.
- Prefer a shell, API or browser tool when one can do the job: Skydive is slower and costs more.

## 3. Run it

```
sky run --json --quiet "Without clicking or typing, which app is frontmost? Answer with just its name."
sky run --json --quiet --format lines "List the visible window titles, top to bottom."
sky run --json --quiet --format json "Read the table in the front window into an array of objects."
echo "long task text" | sky run --json --quiet -
```
Useful options: `--timeout S` (reply wait after sending, default 120), `--queue-timeout S` (wait for
your turn, default 600), `--no-wait` (fail at once if busy), `--detach` (return the job id right
after sending), `--keep-open`, `--no-launch`. stdout carries only the JSON; progress and notes go
to stderr.

On a deadline: placing a task takes a few seconds even when Skydive is free, so don't wrap `sky`
in an outer `timeout` (killing it mid-send leaves you unsure). Bound it with its own options:
`--queue-timeout N` for the wait, `--detach` to return once sent, then `sky wait <id> --timeout N`.
A `queue_timeout` result means nothing was sent: tell the user Skydive is busy.

## 4. Read the result

The envelope (stdout, one JSON line): `ok`, `kind`, `answer`, `data` (lines array or JSON value),
`submitted`, `retryable`, `job.id`, `job.state`, `queue.position`, `error` (or `note` when pending).
`sky wait` returns the same envelope, kinds and exit codes.

| kind (exit) | Meaning | Do |
|---|---|---|
| `ok` (0) | Answered | Use `answer` / `data` |
| `pending` (2) | Sent; reply not in yet (timeout or `--detach`) | `sky wait <job.id> --json --quiet` — never rerun |
| `reply_missing`, `unconfirmed` (2) | Ran, but no clean reply | Tell the user; don't resend blindly |
| `invalid_response` (2) | Reply didn't fit `--format` | Report it; rerun only if the user agrees |
| `blocked` (4) | Skydive declined; `reason` says why | Change the task or ask the user |
| `busy`, `queue_timeout`, `draft_present` (75) | Not sent (`retryable: true`) | Retry later or raise `--queue-timeout` |
| `permission` (77) | No Accessibility | User runs `sky setup` |
| `app_unavailable`, `desktop`, `store_changed` (69) | Can't use Skydive now | Report the message |
| `cancelled` (130) | Ctrl-C / signal | If `submitted`, follow with `sky wait` |

**The one rule:** if `submitted` is true, the task may have run on the desktop. Don't send it again;
use `sky wait <id>` or ask the user to look at Skydive.

## 5. Follow up and inspect

```
sky wait <job> --json --quiet --timeout 300   # attach to a sent job; sends nothing
sky status [<job>] [--json]                   # queue, who holds the slot, Skydive state; or one job
                                              # (job record: id, state, submitted, marker, kind, task)
sky jobs [--limit N] [--json]                 # recent jobs (kept 7 days)
```

## 6. Many sessions, long tasks

- Just call `sky run`; the queue serialises you. stderr shows "queued: N ahead" without `--quiet`.
- For a long task, `--detach`, do other work, then `sky wait <id>`.
- A timed-out task still holds Skydive until it finishes; later callers wait for it, by design.

## 7. Practise without Skydive

`SKY_TEST_FAKE=1 SKY_HOME=$(mktemp -d) sky run --json "anything"` uses a fake desktop: nothing reaches
Skydive and every result says `"fake": true`. Both variables are required. `SKY_TEST_WORK_MS`
sets how long a fake task "works" (default 200).

Source and design notes: the plugin's README.md.
