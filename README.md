# herdr-handoff

Four skills for the "write a handoff note → `/clear` → continue from that note" cycle,
for [Claude Code](https://code.claude.com), [Codex](https://github.com/openai/codex) and
Muse Code running inside a [herdr-core](https://herdr.dev/core/) (`hc`) terminal. One
plugin serves all three: Codex and Muse Code load Claude-format plugins (skills and hooks).

| Skill | After `/clear` |
|---|---|
| `/handoff` | the note is loaded into the new conversation, which then **waits for you** |
| `/handoff-auto` | the note is loaded, and Claude **picks the best goal from it and runs autonomously** |
| `/handoff-loop` | like `/handoff-auto`, round after round, until the driver stops the loop (Claude Code) |
| `/handoff-plan` | before a loop: finds the choices that are hard to undo, asks you about them in one batch (with a recommended option each), then starts `/handoff-loop` at round 1 with the decisions in the note (Claude Code) |

```text
/handoff | /handoff-auto
  1. the agent writes ~/handoffs/<timestamp>-<repo>.md, arms the reload, ends its turn
  2. a detached driver waits for the turn to end, checks the note, sends /clear
  3. a SessionStart hook (source "clear") puts the note into the new context
  4. auto only: the driver sends "set a goal and execute"
```

Claude Code runs the SessionStart hook on `/clear` itself, so the driver waits for it before
step 4. Codex and Muse Code run it with the first prompt of the new session, so in auto mode
the prompt of step 4 is what loads the note, and in load mode the note is loaded with your
next message (the arm is kept for 24 h).

The driver is outside the session being cleared, so no workflow state lives in the
conversation. It never sends `/clear` when the terminal is blocked (e.g. a permission
prompt), errored, the note is missing, or its input box cannot be emptied (see below). After `/clear` it waits for the hook's signal,
not for a turn end (`/clear` does not always report one).

## Install

Claude Code:

```text
/plugin marketplace add cuzic/herdr-handoff
/plugin install herdr-handoff@herdr-handoff
```

Codex (then trust the plugin's hooks at the next start: "Hooks need review" → trust):

```sh
codex plugin marketplace add cuzic/herdr-handoff   # or a local checkout path
codex plugin add herdr-handoff@herdr-handoff
```

Codex runs hooks in a shared app-server daemon, which updates itself and may be newer
than the `codex` you start. Trust the hooks from a `codex` of the daemon's version: an older
one does not ask, while the daemon refuses every hook of the plugin ("Hook failed: plugin
contents changed; hook approval required"). Seen with a 0.172 TUI on a 0.180 daemon; the
daemon's own binary is under `~/.codex/packages/app-server-daemon/releases/<version>/bin/`.

Muse Code (hooks stay off until approved):

```sh
muse plugins install /path/to/herdr-handoff --scope user
muse plugins approve herdr-handoff
# after pulling changes: muse plugins update herdr-handoff && muse plugins approve herdr-handoff
```

### Update

```sh
scripts/update-all.sh   # from a checkout: updates Claude Code, Codex and Muse Code installs
```

In a running Claude Code session, `/reload-plugins` switches to the update, hook list
included (checked: a session started on 0.4.1 got 0.5.0's compact and StopFailure hooks, and
its Stop hook ran the 0.5.0 script). Without it, running Claude Code and Codex sessions still
switch at their next handoff: the script they started with hands over to the newest copy
installed beside it (from 0.4.4 on), but a change to the hook list then needs a new session
(Codex: a restart, and trusting the changed hooks). The highest version in the agent's cache wins, even one
installed from a branch: after a rollback, remove the higher version's cache directory. Muse Code turns the plugin's hooks off until you run
`muse plugins approve herdr-handoff`, and its running sessions keep their copy.

Requirements: `hc` (herdr-core) and `jq`, on Linux or macOS. macOS needs nothing from
util-linux or coreutils, and the script is written for its `/bin/bash` 3.2. If `jq` is not
there, install it (`brew install jq`).

`flock`, `setsid` and `timeout` are used when present. Without them the driver locks with
`mkdir` plus a pid file, detaches with the system `perl` (else `nohup` in its own process
group), and bounds `hc` calls itself (`gtimeout` if there is one).

On macOS this is tested in CI with a fake `hc` only. Running it from a real agent in a real
`hc` terminal on a Mac is not verified yet; the log is `~/handoffs/.hc-handoff.log`.

## Use

```text
/handoff                 # Claude Code: or /herdr-handoff:handoff — load only
/handoff-auto            # Claude Code: or /herdr-handoff:handoff-auto — load, set a goal, run
/handoff 次は PR #12 のレビュー対応から   # optional note for the next session
$handoff / $handoff-auto # Codex
/handoff / /handoff-auto # Muse Code
```

Codex and Muse Code sandbox shell commands, and the note goes to `~/handoffs` and the driver
talks to `hc`, so the skill runs its one command (`hc-handoff.sh start <mode> -`, note on
stdin) outside the sandbox: approve it when asked.

Outside herdr-core, the skills write the note and arm the hook; run `/clear` yourself
and the note is loaded (for auto, then tell it to go).

## Loop

`/handoff-loop` writes a note whose front matter the driver reads:

```markdown
---
round: 2          # the round about to start
max: 10
goal: ...
done_when: ...
verify: make test # run by the driver before /clear; exit 0 = done. "none" if there is none
waiting_on: none  # anything else stops the loop
# optional:
progress: gh pr list --author @me --state all --json number,state,headRefOid  # replaces HEAD
wait_until: gh pr checks --required  # polled before /clear until it exits 0
dirty_ok: .loop/owner-inbox.md       # paths left out of the skill's clean-tree check
---
# 引継書: ...
```

`start` refuses a note with `round:` but without all six keys. Before `/clear` the driver
ends the loop (no `/clear`; the terminal gets a `handoff=` label and `HERDR_HANDOFF_NOTIFY`
runs) when:

| Condition | Label |
|---|---|
| `~/handoffs/STOP` or `~/handoffs/STOP.<terminal>` exists | `stopped:stop-file` |
| `round` > `max` | `stopped:max-rounds` |
| `waiting_on` is not empty / `none` | `stopped:waiting` |
| `wait_until` still fails after `HERDR_HANDOFF_WAIT_MAX` seconds | `stopped:wait-timeout` |
| no progress for 2 rounds: the `progress` command's output (a failing run counts as none) or, without `progress`, `git HEAD` of the start directory is unchanged | `stopped:no-progress` |
| `verify` exits 0 | `done` |

Checks run in that order, `wait_until` before `verify`. `wait_until` is for work that
finishes by itself (CI, another tool's PR): the driver runs it every
`HERDR_HANDOFF_WAIT_INTERVAL` seconds, with the label `handoff=waiting`, and a round that
had to wait is not counted as no progress. `waiting_on` stays for what only a person can
decide. The notify message ends with the note's `goal`, `waiting_on` and `# ` heading.

`hc-handoff.sh resume <terminal> ["<answer>"]` runs a stopped loop's note again in that
terminal: `/clear`, the same round, `waiting_on` taken as answered, and the answer added to
the prompt.

A failing `verify` (exit code and the last 40 lines of output) is appended to the next
round's prompt. Each round sets the label `handoff.round=N/MAX`. While a terminal is in a
loop, a compaction (SessionStart `compact`) creates `~/handoffs/.state/hc-<terminal>.compacted`
(the prompt tells the agent to hand off at the next break when it exists; it is removed at
`/clear`), and a turn ended by an API error such as a rate limit (`StopFailure`) is written
to `hc-<terminal>.failure`, labelled `stopped:<error>` and notified. Nothing restarts it.

`verify`, `progress` and `wait_until` run with `bash -c` outside any sandbox, from the
directory `start` ran in, each run bounded by `HERDR_HANDOFF_VERIFY_TIMEOUT`. Loop with Claude Code. Notes without front matter work as
before.

## Failures

Every abort (timeout, blocked or errored terminal, note missing, input box not emptied, `/clear` or the prompt not
sent, note not loaded) is logged, labels the terminal `handoff=failed:<reason>` and runs
`HERDR_HANDOFF_NOTIFY`, e.g. `export HERDR_HANDOFF_NOTIFY='notify-send herdr-handoff "$1"'`.
`armed (no hc)` is logged and notified too. The next handoff clears the label.

## Settings (environment variables)

| Variable | Default | |
|---|---|---|
| `HERDR_HANDOFF_DIR` | `~/handoffs` | where notes, state (`.state/`) and the log (`.hc-handoff.log`) go |
| `HERDR_HANDOFF_AUTO_PROMPT` | Japanese "set a goal and execute" prompt | `{file}` is replaced with the note path |
| `HERDR_HANDOFF_MAX_WAIT` | `14400` | seconds to wait for the reply to end before giving up |
| `HERDR_HANDOFF_SETTLE` | `0.5` | seconds between the note being loaded and the auto prompt |
| `HERDR_HANDOFF_NOTIFY` | none | shell command run on a failure or a stopped loop; `$1` is the message |
| `HERDR_HANDOFF_VERIFY_TIMEOUT` | `1800` | seconds for each run of a loop note's `verify`, `progress` or `wait_until` |
| `HERDR_HANDOFF_WAIT_INTERVAL` | `60` | seconds between `wait_until` runs |
| `HERDR_HANDOFF_WAIT_MAX` | `21600` | seconds to wait for `wait_until` before stopping the loop |
| `HERDR_HANDOFF_TYPING_IDLE` | `10` | seconds the input box must stay unchanged after someone typed in it |

An armed reload expires after 2 hours (24 hours for load mode in Codex / Muse Code), and is
consumed by the first session start after `/clear`.

## How it finds the terminal

`start` and both hooks must agree on the hc terminal. `HC_TERMINAL_ID` alone is not
reliable: Muse Code does not pass it to hooks (it is read from parent processes, through
`/proc` or, without it as on macOS, `ps eww`), and Codex runs commands and hooks in a shared
app-server daemon whose environment names whichever terminal first started it. So an ID is
used only when that terminal's process is one of the script's parent processes (or hc
cannot tell). Otherwise the script asks `hc ls` for this agent's terminal started in this
directory (or the nearest parent directory): for `start`, the only one in an active turn;
for the hooks, the only one with a handoff armed. If that is ambiguous, `start` prints
`armed (no hc)` instead of touching another terminal.

The hooks call hc only when a handoff is armed for their directory, so other turns are not
slowed down. Each hc call made by a hook or by `start` is limited to `HERDR_HANDOFF_HC_TIMEOUT`
seconds (default 6).

## The input box

Text left in the input box (typed, pasted, or a paste cut short) would be sent together
with `/clear`, which then does not run: the agent gets `garbage/clear` as a prompt. So before
`/clear` and before the auto prompt the driver empties the box and checks it:

0. someone typing: the box is read twice, 1 second apart. If it changed, the driver waits
   until it has stayed unchanged for `HERDR_HANDOFF_TYPING_IDLE` seconds. If they send it
   (a new turn starts), the driver waits for that turn to end before `/clear`; after `/clear`
   it sends no auto prompt (`handoff=skipped:user-prompt`). Text about to be wiped is copied
   to `~/handoffs/.cleared-input` first;
1. one `esc` (closes a slash-command menu; skipped while the agent is working, where it would
   interrupt a turn), then rounds of `ctrl+u ctrl+k backspace delete` ×8;
2. the box is the screen (`hc read`) from the last line starting with `❯` (Claude Code, Muse
   Code) or `›` (Codex) to the rule or blank line under it. A grey placeholder or suggestion
   reads like text, so "empty" means another round leaves the box as it was. No box on
   screen, or still changing after 6 rounds: `handoff=failed:clear-input`, no `/clear`;
3. `/clear` still in the box after it was sent: empty it and send again (at most twice more,
   then `failed:clear-stuck`);
4. the auto prompt: if `hc send` saw no turn start and text is left in the box, press Enter;
   if that does not start it either, empty the box and send once more. An empty box is taken
   as sent, so the prompt is never sent twice.

Keys, checked on Claude Code 2.1.358, Codex 0.172.0 and Muse Code 1.5.5 in hc terminals:

| Key | Claude Code | Codex | Muse Code |
|---|---|---|---|
| `ctrl+u` / `ctrl+k` / `backspace` / `delete` rounds: one line, 4 lines with the cursor in the middle, 16 long lines | emptied | emptied | emptied |
| the same keys on an empty box | nothing | nothing | nothing |
| one `esc` on an empty box | nothing | nothing | nothing |
| one `esc`, then the rounds, with `/cle` and its menu open | emptied | emptied | emptied |
| empty box looks like | `❯ ` or `❯ Try "…"` / a suggested prompt | `› Ask Codex to do anything` | `❯` |
| a multi-line prompt from `hc send` | one message | one message | one message |
| not used | `esc esc` (rewind menu) | `ctrl+c` (quits when empty) | |

## How it decides "the turn has ended"

A `Stop` hook marks the end of the main reply. In Claude Code, background agents and shells
keep the terminal `working` after that, but they survive `/clear`, so the driver does not
wait for them; the note records them so the next conversation can pick them up. Codex and
Muse Code refuse `/clear` while a turn is active, so there the driver also waits for
`idle`/`done`. If the hook did not run, the fallback is `hc get <t> --json` → `.status.state`: `idle`/`done` that stays the
same for 2 s proceeds. `blocked` (after the first 15 s, which may still show the approval
of the skill's own command), `error` or a missing terminal aborts without `/clear`.
One driver per terminal (`flock`, or the `mkdir` lock): a new handoff stops a driver still waiting from an
earlier one, and a driver whose note is no longer the armed one stops without `/clear`.
In Claude Code, if the note has not been loaded 60 s after `/clear`, the driver stops
without sending the auto prompt. Once it is loaded, the prompt is sent even if background
agents keep the terminal `working` (Claude Code queues it). In Codex / Muse Code the driver only checks, for 60 s after
the auto prompt, that the note was loaded (load mode does not wait). The arm records which
agent it is for; a session start in another agent in the same terminal drops it.

## Test

```sh
tests/portability.sh   # lock, replace, detach, timeout, with and without flock/setsid/timeout
tests/hook-slot.sh     # which armed handoff a hook takes
tests/loop.sh          # loop stops, verify, progress, wait_until, resume, failure labels and notify, compact/StopFailure hooks
```

It uses a fake `hc` and runs the script with `/bin/bash` (`BASH_UNDER_TEST` overrides); it
takes about a minute and needs `jq`. On Linux it only imitates the commands macOS lacks; CI
also runs it on macOS.

## License

MIT
