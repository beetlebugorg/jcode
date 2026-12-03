# The design of the clients

This page has the audit of the three clients of version 0.1.0 and one design for all of them. Issues #14 to #23 track the work.

## A person at a terminal

jcode is also a coding tool for one person. The person starts it in a repository and talks to it. The chat is one more client of the same daemon and the same transcript: an agent of the chat is an agent of `jcode list`, of the web page, and of a coordinator.

### Start with no setup

| Command | What it does |
|---|---|
| `jcode` | Starts the daemon in the background, or uses the running one. Starts an agent in the current folder, and opens the chat. |
| `jcode "fix the failing test"` | The same, with a first message. |
| `jcode -c` | Opens the last agent of the current folder again. |
| `jcode ls` | The agents, with the agents of the current folder first. |
| `jcode config` | Shows the settings. `jcode config KEY VALUE` sets one. |

- The defaults come from `~/.config/jcode/config.json`: the model, the region, and the isolation level. The run tool is on.
- The first start asks at most three questions, each with a line that explains it: the model and the region, and the isolation level. The default of each is the safe choice: the level `process` where the host has it, else `vm`, else `none` with a warning.
- The person never gives a state folder, a brief file, or a port. The brief of a chat agent is its first message.
- Ctrl-C two times leaves the chat. The agent keeps running, and `jcode -c` opens it again.

### The chat

The screen has three parts: a status line at the top, the stream, and the input box at the bottom. [tui-chat.svg](ux/tui-chat.svg) and [tui-diff.svg](ux/tui-diff.svg) are mock captures.

- **See.** The text of the model comes as it streams. Each tool call is one live row: a mark of its state, the tool, its argument, and its size and time on the right. Enter opens or folds a row. A running command shows its output as it comes.
- **Act.** Esc stops the running command (`interrupt`). A request outside the rules of the agent is an inline prompt: allow once, allow always, or deny with a note. A question of the agent is the last row, and the next message answers it.
- **Visualize.** A diff has color, line numbers, and a fold for each file. Code has syntax colors. ANSI colors of a command stay. A test summary is one row with the pass and fail counts. `/cost` shows the tokens, the USD, and the times.
- **Poke and comment.** `/raw N` shows the request and the response of a model call. `/comment FILE:LINE TEXT` or `/comment N TEXT` adds a comment to the transcript, and `/send` sends the open comments to the agent with their anchors.
- **The status line** has the agent, the state, the model, the level, the tokens, the USD, the folder, and the git branch.
- **The input box** has multi-line edit (Alt-Enter), the history of this folder (Up), `@FILE` completion of the files of the work folder, `/` commands with completion, and bracketed paste.
- **Commands**: `/model`, `/isolation`, `/diff`, `/cost`, `/stop`, `/interrupt`, `/comment`, `/raw`, `/search`, `/help`. Each name is the same in the command line, the web page, and the window client.
- **Scrollback** of the whole transcript, with `/search` (n and N). The mouse wheel scrolls when the terminal sends mouse events; the mouse is never needed.

### The terminal

- The chat draws a grid of cells and writes only the cells that changed, so there is no flicker. A resize draws the screen again.
- It works over ssh and in tmux. It uses only the sequences that `ztcl::vt` knows, and colors step down to 256 and to 16 colors.
- In a dumb terminal (`TERM=dumb`, or no terminal on the output) the chat is a line interface: each new entry is one line, and each input line is a message or a `/` command.

### What it reuses from ztcl

| Part | From ztcl |
|---|---|
| Raw mode and the size of the terminal | `ztcl::pty tty raw`, `restore`, and `size` |
| The output of a command, with its ANSI colors and its cursor moves | A `ztcl::vt` terminal for each running command. Its `cells` go into the stream, and `dirty` gives the rows that changed. |
| The layout, the keys, the focus, and the pictures of the tests | `ztcl::tui` (the packer, `bind`, `focus`, `send`, and `snapshot -svg`) |
| The pictures of the docs | `tui::snapshot -svg` of a scripted run with the fake provider |

### What ztcl lacks (issues with the label `jcode`)

1. `ztcl::tui` has only its test backend. The chat needs the terminal backend of stage 1: raw mode, the alternate screen, the redraw of the changed cells, the keys and the mouse from the terminal, and a resize event.
2. A text widget for `ztcl::tui`: a scrolled view of styled lines with tags, folds, a search, and a view of the end that follows new lines.
3. The line editor of the ztcl shell as a widget or a command: multi-line edit, history, a completion callback, bracketed paste, and the key bindings of the shell.
4. A highlighter of source code for a script, with the language from the file name. The shell has one for Tcl only.
5. A key decoder for a script: the bytes of the terminal to key names, for a client with no `ztcl::tui`.

Until these exist, the chat runs as the line interface of the dumb terminal. jcode writes no escape sequence of its own.

## The jobs of a person

The owner opens the web page, often from a phone. A coordinator session uses the command line. Each client serves the same jobs, in this order of need:

1. See all agents at a glance, and what each one needs from me. A question that waits is the first thing on the screen.
2. Read a run: what the agent did, what it changed, what passed and what failed.
3. Answer a question.
4. Send a message at any time.
5. Stop a command, or stop the agent. Retry a failed call.
6. See the cost and the time.
7. Start an agent.
8. Sign in, from a computer or a phone.
9. Review: comment on a part of a run, and send the comment to the agent.

## The audit

The audit captures came from a live run at the level `vm` (a1) and a fake run (a2) on this machine. The repository keeps no picture: `tools/shots.mjs` makes the pictures of the docs, and `tools/ux-mock.tcl` makes the mock captures of the chat.

| Job | Web page | Window client | TUI |
|---|---|---|---|
| Glance | A card for each agent with raw counts. The state is plain text with no color. A question is not first. | One line for each agent; no color; no selection at the start. | `/list` prints raw lines. |
| Read a run | One flat list of one-line entries in a monospace font. A tool call shows raw JSON. No fold, no highlight, no diff, no time. | The transcript is empty until a click. | The same raw lines, with ANSI colors of the kind. |
| Answer | The one input line at the bottom. The question scrolls away. | The same. | Type a line. |
| Stop a command | No control (only Stop of the agent). | Stop of the agent only. | `/stop` of the agent only. |
| Cost | Tokens in the card; no USD, no time. | Tokens only. | Tokens only. |
| Start | Not possible. | Not possible. | Not possible. |
| Phone | Broken: a fixed grid of two columns, and no viewport tag. The transcript is cut off at the right. | Not for a phone. | Not for a phone. |
| Live | The page asks each second and adds new entries; the output of a running command shows only at its end. | The same, each second. | The same. |
| Review | Not possible. | Not possible. | Not possible. |
| Dark mode | None. | The theme of ztk. | The terminal. |
| Accessibility | No landmarks for the list; no focus style; the state is in color-free text only (good) but small and grey (#555 on #fff passes, the card text is 12 px). | Keyboard: the list only. | Good: plain lines. |

TUI capture (`bin/run tui`, `/list`, `/open a2`):

```
a1 done vm turns 6/40 tokens 16740 (in2774 out3089 cr7099 cw3778) us.amazon.ergo-1.0 /…/vm-demo
a2 done vm turns 3/40 tokens 360 (in300 out60 cr0 cw0) fake:/…/fake.json /…/vm-demo
1 brief Add a --help option to hello.sh.
2 ask Shall I also add a --help option?
3 user coordinator: Yes, add it.
5 tool run {"command":"sleep 120"}
7 result fail: exit 137 stopped by the coordinator
```

## The design: four parts

The owner named the four parts of the client. Each client has them where they fit; the web page and the window client have all four.

### 1. See the stream

- The run is a stream of steps. A step is one model reply (its text and its tool calls) or one tool result. A step shows its kind, a one-line title, its time, and its duration.
- Live: the model text and the output of a running command show as they come. The daemon keeps the output of the running command (it does today, for the idle timer) and the API gives it: `read?wait=S` returns when an entry is new or when the output of the running command grew, with `running: {tool, started, output}`.
- The "now" line: a thin bar with a pulse at the end of the stream while the agent runs, with the text of what it does ("running sh test.sh, 12 s").
- Follow mode: the view stays at the end while the reader is at the end. A scroll up stops it and shows a button "Jump to live (3 new)". A new entry never moves the text that the reader sees: the page adds below and keeps the scroll anchor (`overflow-anchor`).

### 2. Act from the stream

- A question of the agent is a card in the stream with its own answer box, at the place where it was asked. The answer goes with `send`.
- The composer at the bottom sends at any time. A sent message shows at once in a "sending" style, and turns solid when the daemon has it (optimistic send).
- A running command has **Interrupt** on its step. The agent has **Stop** in its header. A `failed` agent has **Retry** on the error step. A `check` step has **Run again**.
- The asks inbox: the top of the agent list holds each agent in `asks`, with its question; the page title and the favicon show the count ("(2) roost").

### 3. Show the good parts

- Tool calls fold: `read_file hello.sh` is the title; the body is the file with highlight by its extension.
- `write_file` and `edit_file` show a diff: unified, with a fold for each file and the counts of lines added and removed.
- `run` shows the command in a code line, then the output in a terminal block with ANSI colors, folded after 20 lines with a size hint ("312 more lines, 18 KB").
- A test summary: when the output has the lines of a known test runner (`ok`/`not ok`, `PASS`/`FAIL`, `N passed, M failed`), the step title has the counts, and the first failing test opens.
- Each model step has its tokens, its USD, and its time; the header has meters for the turns, the tokens, and the USD against their caps.
- The highlight is our own: a small tokenizer for Tcl, the shell, Zig, JSON, Markdown, Python, JavaScript, and diffs, ported from the highlight rules of Flight Manual (a Tcl program, so the daemon can run it) to the page. No new dependency.

### 4. Poke into it, and comment

- Each step opens a detail panel: the raw request and reply of the model call, its timing, and its token counts. A file step can open the file as the agent saw it (from the tool result).
- A comment: select text in a step (a line of a diff, a tool call, a sentence of the model), and click **Comment**. A comment has an anchor (the entry number, and a range of characters or lines), an author (owner or coordinator), a text, and a choice "send to the agent".
- A comment is a transcript entry of the kind `comment`, so it is stored with the run and each client shows it. Old transcripts have no such entry and still open.
- "Send to the agent" sends a message that quotes the anchor: `Comment on step 9 (write_file test.sh, line 12): "fix this line"`.
- The side panel lists the comments of the run; a click goes to the anchor.
- Command line: `roost comment ID ANCHOR TEXT [--send]`, and `read --comments`. API: `POST /api/agents/ID/comment {anchor, text, send}`.

## The design language

One set of names, states, colors, and order in each client. `lib/tokens.tcl` holds the tokens; the daemon serves them to the page as `/tokens.css`, and the window client and the TUI read the file.

### States and order

| State | Label | Meaning to the reader | Color (light / dark) | Order |
|---|---|---|---|---|
| `asks` | Needs you | The agent waits for an answer. | amber #7a4d00 on #f3e6c4 / #ecc877 on #33290f | 1 |
| `failed` | Failed | A call failed; retry or send. | red #992a1f on #f3ddd6 / #f5a698 on #3a211d | 2 |
| `stalled` | Stalled | No tool calls; send a text. | red, the same | 3 |
| `running` | Running | Works now. | blue #17306a on #dde4f0 / #abc4f2 on #1d2638 | 4 |
| `done` | Done | The report is there. | green #22592e on #e3eddc / #9fd6a9 on #1f2e22 | 5 |
| `capped` | Capped | A cap stopped it. | grey #4a4539 on #ece6d8 / #c4bdaa on #2a2822 | 6 |
| `stopped` | Stopped | Stopped by a person. | grey, the same | 7 |

The colors come from the palette of Hangar Floor (paper and ink, with a soft tint for each kind), so the two pages look like one family. Each pair has a contrast of 4.5:1 or more; the label is always text, so color is never the only sign.

### Type, space, motion

- Type: the system UI font for text, `ui-monospace` for code. Scale: 12, 13, 15 (body), 18, 22 px. Line height 1.45 for text, 1.35 for code.
- Space: a 4 px grid: 4, 8, 12, 16, 24, 32.
- Motion: 120 ms for a fold, 200 ms for a new step (fade in, no slide). With `prefers-reduced-motion`, no motion and no pulse.
- Dark and light follow `prefers-color-scheme`.

### Empty, loading, error, offline

- No agents: one line and the command that starts an agent.
- Loading: the frame of the page at once (fast first paint, no layout shift); the list fills in.
- The daemon is gone: a bar at the top, "Offline: trying again in 4 s", and the page keeps what it has.
- An error of an action: a line under the action, with the text of the daemon.

### Keyboard

`j`/`k` move between steps, `Enter` opens a step, `o` opens the asks inbox, `r` focuses the reply of the open question, `/` focuses the composer, `i` interrupts (with a confirm), `c` comments on the selection, `g` jumps to live. Each control has a visible focus ring, and the tab order follows the reading order.

### Phone

One column. The agent list is the first view; a tap opens the run; a back button returns. The composer stays at the bottom above the keyboard. Steps fold by default; code scrolls inside its block, never the page.

### Accessibility

- Contrast 4.5:1 for text, 3:1 for the borders of controls (checked in the Chromium test).
- Landmarks: `nav` for the list, `main` for the run, `aside` for the comments. The stream is a `log` region with `aria-live="polite"` for new steps only.
- Each button has a name; each step has a heading with its title.
- `prefers-reduced-motion` is honored.

## The order of the build

0. The start with no setup and the chat of a person at a terminal (section 1).
1. The tokens file and the API for live output, comments, and the raw step (#15, #16, #19, #20).
2. The web page (#16 to #20), with the visual test and the screenshot script (#23).
3. The window client (#21), then the TUI (#22).
