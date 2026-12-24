# ProjectN

A native macOS app for running **Claude Code**, **Codex** and plain **terminals** inside your local project folders, organised into workspaces.

![ProjectN overview](docs/screenshots/overview.png)

## Install

**You need:** a Mac with **macOS 26** or newer, and [Claude Code](https://docs.claude.com/en/docs/claude-code) and/or [Codex](https://github.com/openai/codex) installed and logged in.

### Option A — download the app (easiest)

1. **[Download ProjectN.zip](https://github.com/Guillermovsv/projectN/releases/latest/download/ProjectN.zip)** (or find it on the [Releases](https://github.com/Guillermovsv/projectN/releases) page).
2. Double-click the zip, then drag **ProjectN** into your **Applications** folder.
3. Open Terminal and paste this once (the app isn't signed by Apple, so macOS blocks it otherwise):
   ```bash
   xattr -dr com.apple.quarantine /Applications/ProjectN.app
   ```
4. Open ProjectN from Applications. Done.

### Option B — build it yourself

```bash
xcode-select --install            # only if you don't have Xcode / Command Line Tools
git clone https://github.com/Guillermovsv/projectN.git projectN
cd projectN
./build.sh --install              # builds and copies ProjectN to /Applications
open /Applications/ProjectN.app
```

### First launch

- Add a project folder (⌘O or drop a folder on the sidebar), then press **+** to open a Claude, Codex or Terminal pane.
- Or clone one from GitHub (⇧⌘O, or the branch icon next to Projects): pick one of your repositories (or paste `owner/repo` or a URL) and ProjectN clones it with the GitHub CLI into your projects folder and adds it. Needs `gh` signed in (Settings → Accounts).
- For voice dictation, allow **Microphone**, **Input Monitoring** and **Accessibility** when macOS asks.

## Screenshots

| | |
|---|---|
| **Expand a pane** — the ⤢ button makes one agent fill the space; click again to go back to the split view. | ![Expanded pane](docs/screenshots/expanded.png) |
| **Files** — browse the focused project, insert paths, open files. | ![Files panel](docs/screenshots/files.png) |
| **Browser** — preview localhost or any site at Fit / Mobile / Tablet / Desktop widths. Press ◎ (⇧⌘P) to *point things out*: click an element, drag an area or ⌥-select text and it's highlighted with a number and lands in the focused agent's chat box (selector, text, HTML and a screenshot go with your message). Popups, menus and dialogs stay open while you point at them; hold ⌥ to use the page. | ![Browser panel](docs/screenshots/browser.png) |
| **Voice dictation (NVoice)** — hold fn anywhere, talk, release to paste. | ![Voice settings](docs/screenshots/voice.png) |
| **Deliveries** — who worked on a request and when, its criteria and findings, the automatic cycle, and *For you*: what needs your decision. | ![Deliveries](docs/screenshots/deliveries.png) |
| **Until merge** — a PR handed to an agent until checks are green and it merges cleanly. | ![Until merge](docs/screenshots/deliveries-until-merge.png) |
| **Work zone** — folders an agent may write in; everything else is refused. | ![Work zone](docs/screenshots/work-zone.png) |
| **Reviews & Decisions** — per project: what the verifier checks when files change, and the decisions agents keep. | ![Reviews and decisions](docs/screenshots/reviews-decisions.png) |

## Concepts

| Thing | What it is |
|---|---|
| **Project** | A folder you've declared (sidebar → Projects, ⌘O, drop folders on it, or clone from GitHub with ⇧⌘O). |
| **Workspace** | A named group of projects. Shown as a parent in the sidebar. |
| **Space** | A screen inside a workspace holding **1–8 panes**, tiled automatically: a single pane fills the space, 2–3 sit side by side, 4 → 2×2, 5–6 → 3×2, 7–8 → 4×2. |
| **Office** | A third view (⌃⌘3) where every Claude, Codex or Cursor pane is a pixel-art character that types or asks for you; idle ones play at the arcade or console, and after 10 quiet minutes (or when asleep) go to bed. When two or more agents of a project work at once, they sit together at a meeting-room table (two rooms: the Layout areas “Meeting 1” and “Meeting 2”). Click one to open its terminal in a floating window. Built on [Pixel Agents](https://github.com/pixel-agents-hq/pixel-agents) (rebuild its interface with `scripts/build-office.sh`); characters based on [MetroCity](https://jik-a-4.itch.io/metrocity-free-topdown-character-pack) by JIK-A-4. |
| **Canvas** | A fourth view (⌃⌘4): your panes as windows on an endless board you zoom. See [Canvas](#canvas). |
| **Pane** | Claude, Codex or a Terminal running in one of the workspace's projects. Each new pane gets a random name (Ada, Grace, Linus…) so you can tell agents apart; the ⤢ button in its header expands it to fill the space (click again to go back to the split view). |

The sidebar always shows the Workspaces → Spaces tree (plus Projects). Each workspace has a **⋮** menu: *Add Space*, *Projects…*, *Rename…*, *Remove from App* (removes the workspace from ProjectN only — your folders and files are never deleted). Click a space to open it, click **Overview** (⌘0) to step out. Panes keep running in the background while you're elsewhere.

## Chat box, attachments & agent-to-agent messages

Every Claude/Codex pane has a chat box under its terminal (hide it from the pane's ⋮ menu; you can always type in the terminal directly).

- **Send** with ⏎ (⇧⏎ or ⌥⏎ for a new line; the box is 4 lines tall and scrolls). The message is pasted into the agent's input and submitted. ⇧⏎ also inserts a new line when typing directly in a Claude/Codex terminal.
- **Answer the agent's questions from the box** — no need to click into the terminal. An empty ⏎ is ⏎ in the terminal (confirms the highlighted option, continues a "press Enter" screen). While it waits on a menu or a y/n question, type the option's number or label (`2`, `yes`/`sí`, `no`, `allow`…) and ⏎ to pick exactly that option; ↑ ↓ move the selection and Esc cancels while the box is empty. Anything else you type is sent as a normal message.
- **Latest prompt** is pinned above each Claude/Codex terminal (click it to read it in full). It's read from the agent's own transcript, so prompts typed directly into the terminal show up too (within ~5 s).
- **Attach** with 📎 or by **dropping files/images on the pane or its chat box** (also pictures dragged from a web page or Photos, saved in `~/.projectn/drops/`) — their paths are added to the message (Claude and Codex pick up image paths as images). 📎 → *Attach This Pane's Recent Output* saves a handoff file in `~/.projectn/handoffs/` and attaches it.
- **Tag other agents** with **@** (or type `@`), or **drag a pane's title onto another pane**. When agents are tagged, Send delivers the message to *them* (prefixed with `[Message from <pane> (<space>), via ProjectN]`) instead of this pane — combine with a handoff file for a drop-off. Agents in other spaces/workspaces can be tagged too; a stopped pane is started and resumed first.
- Dropping files on a **terminal** pane pastes their quoted paths.
- The bottom row has **Model**, **Effort** and **Permissions** menus:

| | Claude | Codex |
|---|---|---|
| Model | the live list from your Claude account: the newest of each family, older ones under *Previous versions* (`--model <id>`) | models from Codex's own cache (`-m`) |
| Effort | low … max (`--effort`) | levels the chosen model supports (`model_reasoning_effort`) |
| Permissions | Ask, Accept edits, Plan, Auto mode, Don't ask, ⚠︎ Bypass all (`--permission-mode`) | Read only, Workspace, Workspace no prompts, ⚠︎ Full access (`-s` / `-a`) |

  Values are always explicit — there is no "Default": a new pane starts with the model and effort you last chose in any session of that CLI, and anything never chosen is filled in from what the CLI itself is configured to use (`~/.claude/settings.json`, `~/.codex/config.toml`). **Claude: model and effort change live** — the app types `/model <id>` / `/effort <level>` into the running session (no restart, no redraw of the conversation), then puts your global Claude defaults back (Claude would otherwise save them as your default everywhere). Changing Claude's **permissions**, or any Codex setting, restarts the pane and resumes the same conversation (you're asked first if the agent is busy). Permissions menu → *Use Current Settings as Default* for new panes. The ⚡ button toggles Auto · Complete.

## Canvas

⌃⌘4 opens a board where your panes float as windows. They're the same sessions as in your workspaces, not copies: **All panes** shows every one of them, and each project has a canvas of its own with just its panes. They always hold the same panes as your workspaces: new ones appear by themselves and closed ones go.

- **Move around**: scroll or drag the background; pinch or ⌘ + scroll to zoom (10–200 %). Double-click a window to go to it at full size, again to go back. ⌘0 fits everything, ⌘1…⌘8 go to a window, ⌘K to a project's windows.
- **⌘K** goes to a project's canvas (made the first time you go there), to All panes or to a board of your own. The workspaces follow, and the canvas follows them.
- **Windows never stack.** Drag one onto another and choose, by which half you drop it on, to **swap places** or to **use it as context**: a pane's recent output is attached to that agent's chat box (a note adds its text, a web page its address); nothing is sent until you send. Resizing stops at the neighbour.
- **Windows**: drag by the header, resize from the edges or the bottom-right corner. Click one to type in it; scrolling then goes to its terminal. **⋮** → *Close Pane* ends a pane. On a board of your own, **✕** takes a window off and the pane keeps running.
- **Chat box**: every agent window has its own, with attachments, @-tags, model, effort, permissions, Auto and send. Drag the bar above it to make it taller or shorter; the bubble button in the header hides it (the one in the dock hides them all).
- **Web pages and notes** (globe and note buttons in the dock) are windows too. At most 3 pages are live and 4 stay loaded; the others are a picture and reload when you come back.
- **Several at once**: ⇧-click windows or ⇧-drag around them, then drag any of them to move all, *Tidy* them or, on a board of your own, take them off (⌫).
- **Boards** of your own (breadcrumb or ⋯ → *New Board*) hold only what you put on them. **Add panel** puts a pane back on a board; the round logos beside it (or ⌘T / ⌘Y / ⌘I / ⌘U) open new ones, kept in the project's own workspace.
- **Waiting for you**: a pane that asks something gets an amber border and a card that says what it wants to do, with *Approve once* and *Decline*.
- **Inbox** shows live who needs you and who's working; click it for the activity monitor. Beside it, a ring per agent shows how much of your plan is used (click for the details).
- **Ask N**: ⌥⌘A (or *Talk*, or “Hey N”) runs the conversation right in the dock, with no panel or floating window. While the canvas is in front, the floating dictation widget stays away: dictation shows there too: while you hold the dictation shortcut (or after **Dictate**) the panel shows your voice wave, then *Transcribing…*, and the text goes where you were typing.
- **Moving the panels**: the lock button under *Areas* (or ⋯ → *Lock Panels*) unlocks the control panels; drag each one where you want it, double-click to put it back, then **Lock**. The places are remembered.
- **Areas** (left): save the view you're looking at and come back with a click.
- **Top bar**: always visible, or hidden until you point at the top edge (⌘B). ⇧⌘B hides the docks.
- **Background** (⋯): blank by default; a theme gradient, your own image, GIF or video, or a **video from a URL** without downloading it: YouTube, Vimeo or Twitch links (their own players), direct MP4 / HLS (`.m3u8`) streams, or any web page. RTSP and RTMP streams aren't supported. It's silent unless you turn sound on. A panel of its own (top right) has play/pause, mute and a volume slider for it, and a link button where you type or paste another address (Return plays it). While using one, the field at the top takes another address. To use a video (play, pause, seek, skip an ad, click around a page), press ⌥⌘B, the ▶ button in the dock or ⋯ → *Interact with the Video*: the windows step aside and the player takes the mouse and keyboard; esc or *Back to Windows* returns. Something you paused stays paused, and sound goes back to the *Play the Video's Sound* setting. Video pauses when the window is covered or in Low Power Mode, and (optionally) when ProjectN isn't active.

Memory: at most 6 terminals are live at a time, the ones you can read; the others are a picture of their text, or just a title. Seeing a pane never starts it, and panes shown only as a picture still go to sleep when idle.

## Usage meters

The top bar shows the usage of the **focused pane's agent** (Claude or Codex, with its icon; it switches as you change focus, and keeps the last one for terminals/Overview): the **higher** of the 5-hour and weekly windows, as a bar + percentage. White below 70%, orange from 70%, red from 90%. Click for both windows and reset times. Refreshes every minute.
- Claude: the same usage data as Claude Code's `/usage`, using the login Claude Code keeps in your Keychain (only sent to api.anthropic.com).
- Codex: read locally from the rate-limit info Codex records in `~/.codex/sessions`.

## Auto mode

Auto mode is not AI: it's local pattern matching on the pane's screen (no model, no network, no cost).

## Right panel

The icon rail on the right edge opens **Files**, **Activity** or **Browser** (click the active icon again to close). ⌥⌘0 toggles, ⌥⌘1/2/3 pick a tab. Drag the panel's edge to resize.

- **Files**: tree of the focused pane's project (or pick another). Double-click opens a file; right-click to reveal in Finder, copy (relative) path, insert the path into the focused pane, open a terminal pane in a folder, or open HTML/images in the Browser tab.
- **Activity**: every Claude/Codex pane across all workspaces, grouped as *Needs your input*, *Working*, *Idle*, *Not running*. Panes waiting on a prompt are highlighted **yellow** (also on the pane, its space in the sidebar, and the panel button). Click a row to jump to it.
- **Browser**: preview `localhost` dev servers or any URL (`3000` → `http://localhost:3000`). Viewport presets: Fit (panel width), Mobile 390, Tablet 820, Desktop 1440. The page really gets that CSS width and is scaled to fit, so media queries behave like the device.

New panes are added from the **+** in any pane's header — it offers the pane's own project first — or with ⌘T / ⌘Y / ⌘I / ⌘U; an empty space shows its own buttons.

## Restoring after quitting

Quitting saves everything. On the next launch each pane restarts when its space is opened:
- **Claude** panes resume their *own* conversation (each pane gets a `--session-id`, reopened with `--resume`).
- **Codex** panes resume their own session (`codex resume <id>`, found in `~/.codex/sessions`).
- **Terminal** panes show their previous output (dimmed) above a fresh shell in the project folder.
- Layout, spaces, focused pane, selected space and Auto settings are restored.

## Version

The line under **Settings** at the bottom of the sidebar shows the build you're running: `v<VERSION> (<build>) · <commit> · <build time>` (`+dirty` = built with uncommitted changes). Click it to copy. The version number lives in the `VERSION` file; `build.sh` stamps the rest automatically, so every build is distinguishable.

## Shortcuts

| Keys | Action |
|---|---|
| ⌘T / ⌘Y / ⌘U | Add a Claude / Codex / Terminal pane to the current space |
| ⌘K | List of projects, most recent first (you were there, or an agent or terminal was active): ↑↓ and ⏎, click, or type to search: the rest of the name shows greyed, ⇥ or → completes it, and initials work too (`cf` → Client Finder) |
| ⌘1…⌘8 | Focus pane N |
| ⇧⌘W | Close focused pane |
| ⇧⌘N | New space |
| ⇧⌘] / ⇧⌘[ | Next / previous space |
| ⌘0 | Overview |
| ⌥⌘0 | Show / hide right panel |
| ⌥⌘1 / 2 / 3 | Files / Activity / Browser |

Each pane's **⋮** menu has Auto → Complete, restart & resume, restart fresh, rename. Double-click a pane title or space name to rename it.

## Auto mode

Each Claude/Codex pane header has a **⋮** menu → **Auto → Complete**. While it's on (⚡ AUTO badge), the session answers prompts for you:

- Numbered choice prompts (permission prompts, plan approval, "trust this folder", questions): picks the option marked **Recommended**, otherwise the first **Yes** option.
- Inline `(y/n)`, `[y/N]`, `(yes/no)` prompts: types `y`.
- Anything else (no Yes and no Recommended option, multi-select checkboxes, free text) is left for you.

Each prompt is answered once, after it has been on screen and unchanged for about 0.3 s. The header briefly shows what it answered. The setting is saved per pane.

## Settings

Open from **Settings** at the bottom of the sidebar (or ⌘,) — it opens inside the window: the sidebar lists the sections under a **‹ Back** button and the panels area shows the section. **Back** (Esc / ⌘[) returns you to the same workspace, space, focused pane and right-panel tab you were on. The palette menu beside Settings switches the theme directly.

- **Appearance** — themes: Midnight, Daylight, Nord, Dracula, Solarized Dark. Each sets light/dark, accent, surfaces and the terminal palette (applies instantly to running terminals). Terminal font size.
- **Accounts** — sign-in status for Claude Code (`claude auth status`), Codex (`codex login status`), GitHub CLI (`gh auth status`) and Gemini CLI. *Sign In / Switch Account / Sign Out* run the CLI's own flow in a small built-in terminal.
- **API keys & tokens** — e.g. `OPENAI_API_KEY`, `GEMINI_API_KEY`, `GITHUB_TOKEN`: stored in `~/.projectn/secrets.json` (readable only by your user) and added to every pane's environment. (Note: an `ANTHROPIC_API_KEY` makes Claude Code bill that key instead of your subscription.)
- **Voice (NVoice)** — the NVoice dictation app, built in (see below).
- **Agents** and **Integrations (Slack)** — see [Agents & Slack](#agents--slack).
- **MCP Servers** and **Tools** as before.
- **Tools → Terminal** — *Start Claude / Codex / Cursor panes without re-running shell startup files* (on by default). Panes used to start through a full login shell (`zsh -l -i`), which runs ~/.zprofile, ~/.zshrc, nvm… again before the CLI starts — about a second per pane. Now your login shell's environment (PATH, exports) is captured once in the background when ProjectN opens, and panes start as `zsh -f -i -c <cli>` with it. It's captured again when a startup file changes (and refreshed every 30 min). A command set up as an alias or function, or a shell other than zsh, still starts through the full login shell; the shell you get after the CLI exits is always a full login shell.
- **Tools → Memory** — RAM savers. *Sleep idle agent panes after* (default 30 min, 0 = never): a Claude/Codex/Cursor pane that is idle, off screen and silent is stopped and resumes its own conversation (`--resume` / `codex resume`) when you open it or message it. Never slept: working panes, panes waiting on a prompt, visible panes, terminals, agent-task panes, panes without a saved session id. *Unload hidden Browser page after* (default 10 min): the page is replaced by about:blank and reloaded when the tab is shown again.

## Agents & Slack

ProjectN can run **agent profiles** — reusable, project-independent configurations of Claude Code or Codex — and take instructions for them from **Slack**.

### Agents view (⌃⌘2)

The switch at the top of the sidebar (or ⌃⌘1 / ⌃⌘2) flips between **Workspaces** (the usual projects → spaces → panes) and **Agents**:

- **Left**: every agent with a live status line — *Working · project*, *Needs you* (yellow, with a count), last task and when — and, under each, the projects / terminals it's working in right now. **+** creates an agent; right-click to edit or turn it off.
- **Center**: the selected agent — model, effort, access, status, ⚙︎ to edit — with its **conversations listed vertically**, like a chat history (*New chat* on top, then In progress · Today · Yesterday · Previous 7 days · Older; drag the edge to resize). A task shows its request, any approval waiting on you (Approve / Deny right there), and its live **terminal**, or its **result** once finished. The box at the bottom starts a **new task** in the project you pick, or — on a running task — sends your message into **that session**. ⌘↩ sends.
- **Right**: the same Files · Activity · Browser panel; Files follows the selected task's project.

### Deliveries

**Deliveries**, at the top of the Agents sidebar, lists every request that several agents worked on (a coordinator delegating, or the automatic cycle below), newest first. A delivery shows:

- **Who worked**: each task of the request — the coordinator's turns, the delegated tasks, the cycle's steps — with its start time, duration, a timeline bar and output tokens. Times and usage come from ProjectN's own task records, not from what agents write. Click a row to open that task in its agent's page.
- **Criteria** and **findings** (below), with their status, evidence and history.
- **Automatic cycle**: who fixes, retests and verifies, the round and why it stopped, if it did.
- **Left behind**: the git worktrees agents created for the request (`git worktree add`, seen by the approval hook). *Clean Up Worktrees…* removes them (`git worktree remove --force`) after you confirm; branches and commits stay.

Requests from before this version are grouped by their Slack thread.

### Criteria, findings and the automatic cycle

Agents keep the state of a request in ProjectN instead of in files, through these tools (every agent has them):

| Tool | What it does |
|---|---|
| `criteria_set` | The request's acceptance criteria: 1–8 observable results, each with how it's checked. Can be refined until one is checked. |
| `criterion_update` | `met` / `unmet` with the evidence (command, test output, file, screenshot). Not by the agent fixing the work. |
| `finding_open` | A problem for whoever fixes the work, anchored to `file:line`, a page element and viewport, a document or a criterion. Report ids (B20) are kept; otherwise P1, P2… |
| `finding_update` | `fixed` (with the commit) by whoever fixed it; `needs_decision` (with a note) when it can't be solved in the work — the criterion is wrong or it's your call — which stops the cycle at once and asks; `closed` / `reopened` (with a note) by someone else. |
| `delivery_status` | The whole state: criteria, findings, cycle, worktrees. |
| `criterion_amend` | Coordinators only: rewords a criterion when the right solution turned out different (e.g. the fix moved to another migration), with a reason. It goes back to pending, the old wording is kept and shown, and findings anchored only to it are closed. |

Coordinators also get **`start_cycle(fixer, verifier, tester?, max_rounds?)`**. From then on ProjectN drives the request by itself, one step at a time: open or reopened findings go to the **fixer**; fixed ones to the **tester** (default: the verifier) to close or reopen; then the **verifier** checks every criterion and opens findings for what isn't met. It repeats until every criterion is met, or stops when the fix rounds run out (default 3) or agents stop updating anything. Steps run as delegated tasks of the coordinator (their progress shows in the same Slack thread), but their results aren't handed back one by one: the coordinator gets **one message when the cycle ends**, with criteria met, rounds and what's left, and tells you. The fixer can't verify or retest its own work, and can't mark criteria.

### Until merge

After you accept a delivery, a coordinator can hand its pull request to an agent with **`ship_pr(pr, agent)`**. ProjectN reads the PR with `gh pr view` every 2 minutes and, whenever **checks fail**, the branch **conflicts** with its base or **new review comments** arrive, gives the agent a task with what to fix (how to read the failed logs and the comments). For that PR the agent may push to its branch without asking — only `git push origin HEAD:<branch>`, never a force-push or another branch. When checks are green, it merges cleanly and nothing new is pending, the coordinator is told it's **ready** (and tells you); the merge is yours. Checks pending for 45 minutes are reported as **stuck**; after 5 fix tasks (`max_fixes`) it stops and reports. *Stop* in the delivery (or `stop_ship`) ends it. Deliveries shows the PR's state, status and every step.

### Review lists

What to check whenever certain files change, written once per project and given to the verifier every time:

```
~/.projectn/reviews/<project folder name>/<name>.md    one project (e.g. reviews/pavirigido/seguridad-saas.md)
~/.projectn/reviews/_all/<name>.md                     every project
```

The first line may say which files trigger it — `when: saas/src/**, saas/migraciones/**` (`cuando:` works too; `**` = any folders, `*` = anything but `/`); without it the list always applies. The rest is the checklist. The cycle's verify step gets the lists that match what changed in the request's worktrees (also worktrees created before ProjectN saw them, found by the fix commits) and the files its findings and criteria point at, with the instruction to open a finding for every point that fails; any agent can ask for them with `review_lists`. Deliveries shows which lists were applied.

### Decisions

When you answer an agent's question (`ask`), the question and your answer are saved as a project note starting with *Decisión*, so every agent working on the project finds it later (`project_notes`), and the delivery lists it. Notes agents save that start with *Decisión* / *Decision* are listed too.

### Agents (Settings → Agents)

Each profile has: name, role, provider (Anthropic / OpenAI / other compatible), runtime (Claude Code / Codex CLI), model, reasoning effort, instructions, allowed tools, access level, project access, context sources, session policy, concurrency limit, timeout and an on/off switch. Profiles can be created, edited, duplicated and deleted.

**Auto mode decisions** — a delivery lists what Claude and Codex agents decided or did on their own in Auto mode: decisions they record (`record_decision`), questions they didn't ask, assumptions labelled in their answers and the actions approved automatically. Also in *Reviews & Decisions → Decisions*.

**Model picker** — an agent offers the newest model of each family (up to four); older ones are under *More models*.

**Default agent pack** — a fresh install starts with no agents. The Agents view offers the pack with a checkbox per agent, so you add only the ones you want (or "Not now"); it's also in the **+** menus (Agents sidebar, Settings → Agents → *Default Agent Pack…*). An agent you already have under the same name or a common alias (*PM*, *Dev*, *Desarrollador*, *Tester*, *Verifier*…) shows as already added and is never created again; the menu item is off once you have them all. Each comes with template instructions that work for any user and project (`AgentStarterPack.swift`), editable afterwards:

| Agent | Model | Access | Role in a request |
|---|---|---|---|
| **Project Manager** | Opus 5.5, high | Read only, can delegate, works outside the projects | Understands the request, sets acceptance criteria, delegates, starts the fix → retest → verify cycle |
| **Developer** | Sonnet 5.5, high | Read & write | Implements and fixes, tests, commits (no push); the cycle's *fixer* |
| **QA** | Sonnet 5.5, medium | Read & write, work zone `.qa` | Runs builds/tests and the app, opens findings, retests fixes; the cycle's *tester* |
| **Verificador** | Sonnet 5.5, high | Read & write, work zone `.qa` | Checks every criterion with evidence and writes the delivery summary; the cycle's *verifier* |

All four work in every project with one session per project. QA and the Verificador can run commands but only write in `.qa/` (evidence), so they never change the code they check. Installs from before the pack keep their agents and don't get the offer.

**Your agents are never lost** (`AgentProfileStore.swift`) — an agent only leaves `agents.json` when you delete it. Every change of the list is copied to `backups/agents` (the last 60), and if the file is ever missing, damaged or emptied, ProjectN brings your agents back from the newest copy and says so in the Agents view. Deleted one by mistake? **+ → Restore Deleted Agents…** lists every agent in the backups that you don't have now. The first time a new version opens it also copies your agents, workspaces, settings, integrations, canvas and MCP servers to `backups/versions` (the last 8).

**Create with AI** (the **+** menu in the Agents view or in Settings → Agents): describe the agent in a few words, answer 2–4 quick questions (with options to pick), and Claude designs the whole profile — name, role, detailed instructions, access, tools, model and effort, context files, MCP servers, projects, emoji and schedules. Review and edit it, then create it. Uses your Claude Code login (`claude -p`, no tools).

The editor is split into tabs: **General** (name, role, model, effort, limits) · **Instructions** · **Access** · **Integrations** (MCP servers, CLI tools, API keys) · **Projects** (where it may work, context files) · **Schedules**.

- **Access** has three levels — *Read only*, *Read & write — ask first*, *Read & write* — and picking one ticks the matching tools automatically (read-only agents can't get the editing tools). Untick anything to customise; *Reset* goes back to the preset.
- **Schedules**: an agent can run tasks by itself — every few hours, every day, weekdays, or on chosen days, at a set time, in a chosen project. Each run is a new task under the usual approval rules. Optionally it posts to a Slack channel or DMs you (start + result in a thread). Schedules run while ProjectN is open; a run missed while it was closed happens once at the next launch (*Run if missed*). *Run Now* starts one immediately.

- **Models are read from the runtime**: Claude models (and the effort levels each supports) come from your Claude login's live model list; Codex models from Codex's own cache. The built-in list is only a fallback when offline. An unknown model is rejected; an unsupported effort is dropped with a note.
- **One session per agent and project** (default): the first message opens a terminal with the agent's instructions (as Claude's system prompt), the request and the project's README + context files (marked as untrusted data). Later messages about the same project are typed into **that same terminal** — no new process, no re-read context (Claude's prompt cache makes the earlier context cheap). A message for a busy session waits for it; a closed terminal is resumed (`--resume`). A new session starts when you say *"sesión nueva"* / *"desde cero"*, switch project, or after 12 h unused (Settings → Agents → Autonomy). Profiles can instead use *Always a new session* or *Resume only when asked*.
- Tasks run as normal panes in a workspace named **Agents** (max 8 panes per space; new spaces are added, and only the harness's own finished panes are ever recycled). Open a task's pane from Settings → Agents → Tasks to watch it or answer an approval prompt.
- **Access levels**: *Read & plan only* (enforced by the hook; Codex read-only sandbox), *Ask before any change*, *Edit project files (commands ask)*. Modes that skip approvals (bypass, full access, auto) are never used for agents. Agents that can write never run at the same time in the same project.
- Agents refuse to run in personal/system folders (home, Desktop, Documents, Downloads, Library, ~/.ssh, …); context files must be inside the project and secret files (.env, keys) are skipped.
- Results, usage, errors and timeouts are recorded in Settings → Agents → Tasks / Audit Log (`~/.projectn/agents/`). *Run Task…* runs a profile locally without Slack.

- **Several tasks in one project**: an agent can take independent tasks in the same project at once (*In the same project*, 2 for the developer). The first works in the project; the others each get their own copy — a git worktree in `.worktrees/` with its own branch, with `node_modules` and `.env` cloned — and are named *Developer #2*… You decide when to merge; a copy that's merged and clean is removed on its own. Without git, tasks take turns.
- **Which CLI**: Claude Code, Codex or Cursor per agent, per task (Run Task, or the coordinator's `cli`), and which one to continue on when the first reaches its usage limit. Cursor (`cursor-agent`) runs each task in one go, without ProjectN's tools or approvals, so it only edits with Full access.
- **Doesn't stay stuck**: a session that hangs is interrupted, then started over once with a new session; after that you're told. When the Mac is short on memory, idle sessions close and no new copies start.

### Autonomy, delegation & approvals (Settings → Agents → Autonomy)

Every tool call of a Claude Code agent passes ProjectN's approval hook (`pn-agent hook`, shipped inside the app) before it runs — enforced in code, not only in the prompt:

| Tier | Examples | Who decides |
|---|---|---|
| Automatic | reading the project, edits (agents allowed to edit), tests/builds/lint, the agent's own CLI tools, MCP tools that only read | nobody — runs |
| Gray area | other commands, web fetches, MCP tools that change things | the orchestrating agent (or you — switch in Autonomy) |
| **Always you** | **deleting anything** (files, folders, branches, packages, records, posts — inside the project too), publishing, deploying, pushing, sending, anything outside the project folder, sudo | you: Slack **Aprobar / Rechazar** buttons, a reply in the thread, or Settings → Agents → Tasks |

**Full access** (agent editor → Access → Autonomy) never asks, in ProjectN or Slack: the agent also deletes, publishes and changes things on its own. Only deleting outside its project (or the whole project or its `.git`), administrator commands and erasing or shutting down the Mac are refused.

- **Delegation**: agents with *Can delegate* (the Project Manager by default) get ProjectN's MCP tools `list_agents`, `delegate_task`, `wait_for_tasks`, `get_task`, `answer_request`, `request_review`, `cancel_task`. Their CLI's built-in subagents (Codex `spawn_agent`, Claude Code's Agent and Workflow tools) are turned off, so every agent they start has its own pane. Delegated tasks are new sessions of the chosen agent; their progress appears in the same Slack thread. Limits: delegation depth and tasks per request.
- **Questions go up**: any agent can call `ask`; it reaches the agent that delegated the task, or you (answer in the Slack thread). The session continues with the answer.
- If Claude Code still shows its own prompt for a command ProjectN already approved, ProjectN confirms it (only that command).
- Unanswered approvals expire as "no" (default 60 min). Read-only agents can't change files at all.
- **Work zone** (Settings → Agents → Access): folders of the project an agent may write in, e.g. `.agentes, .worktrees` for a reviewer. Edits, redirects (`> file`), `tee`, `cp` / `mv` / `mkdir` / `touch` targets anywhere else — other project files, `/tmp`, outside the project — are refused, and the agent is told where to write. Empty = the whole project, as before. Relative paths after `cd dir && …` are judged from that folder.
- **Its own processes**: `pkill -f <pattern>` doesn't ask when the pattern matches a command the same task started in the background (a test server it ran with `run_in_background` or `&`).
- **New projects**: "Project Manager, crea el proyecto *Landing García* y …" in Slack creates the folder (with a README) in your projects folder, adds it to ProjectN and runs the task in it — you asked, so no extra confirmation. Agents that can delegate have `create_project`, which always asks you first. Folders are only created inside the projects folder (default: where most of your projects live; Settings → Agents → Autonomy), never overwritten.
- **Per-agent MCP servers, CLI tools and API keys**: each profile picks servers from Settings → MCP Servers (only those are loaded — `--strict-mcp-config`), commands it may run without asking, and which stored API keys are in its environment.
- Codex agents get their MCP servers and ProjectN's tools, but not the approval hook; they rely on Codex's sandbox and prompt in their pane.

### Slack (Settings → Integrations)

Uses **Socket Mode** (an outbound connection from your Mac, no public server). It only works while ProjectN is open.

1. api.slack.com/apps → *Create New App → From a manifest* → paste the manifest from Settings → Integrations → *How to create and connect the Slack app* (Copy button).
2. *Basic Information → App-Level Tokens*: create one with scope `connections:write` → **App Token** (`xapp-…`).
3. *Interactivity & Shortcuts* is on (in the manifest; needed for the approval buttons). *Install App* → copy the *Bot User OAuth Token* → **Bot Token** (`xoxb-…`). Both are stored in `~/.projectn/secrets.json` (readable only by your user), never in pane environments.
4. Add your Slack member ID to **Authorized users** (nobody is authorized while it's empty). For channels, `/invite @ProjectN` and add the channel ID to **Authorized channels**. DMs can be turned on/off.
5. Press **Check Connection** (verifies both tokens, scopes and Socket Mode), turn on **Enable Slack**, then DM the bot or mention it:
   `@ProjectN Project Manager, revisa el proyecto seleccionado, consulta su README y dime qué tareas pendientes identificas`

Replies go **straight into the conversation** (turn on *Reply in threads* if you prefer threads); answer questions, approvals (*aprobar* / *rechazar*) and "which project?" by just writing. Not naming a project keeps the one you were talking about with that agent.

**One channel**: you write to the coordinator in its private channel (`#project-manager`) — no need to mention it — and every agent reports there, signed with its own name and emoji. Each request has one status message that's edited as its agents move; only approvals, questions, errors and the answer are new messages. An agent you want to write to directly can have its own channel (Settings → Integrations → Agent channels). *Use Only #project-manager…* archives the others.

**Files**: attach images, PDFs, Markdown or any other file to your message (with or without text) and the agent gets them. ProjectN downloads them (up to 10 per message, 50 MB each), saves them in the task's project under `.slack-files/` (git-ignored) and adds their paths to the instruction; files sent as the answer to an agent's question reach that session the same way. Needs the scope `files:read` (in the manifest — existing apps: add it under *OAuth & Permissions* and reinstall; *Check Connection* tells you if it's missing).

The message's first words pick the agent (else the *Default agent*). The project is the one named in the message, else the project focused in ProjectN, else the agent's only project; otherwise the bot asks in the thread. Progress, approval requests, the result and errors are posted in the message's thread. Duplicate deliveries (Slack retries) are ignored, also across restarts; tasks interrupted by quitting ProjectN are reported on the next connection.

To add an agent: Settings → Agents → **+** (or duplicate one), set role/runtime/model/instructions/access, Save. To change a model: pick it in *Model* (⟳ reloads the list) and Save; running tasks keep the model they started with.

## Voice dictation (built-in NVoice)

While ProjectN is open, **hold fn anywhere, talk, release** — the text is pasted at your cursor in any app (⇧ + fn enhances that one dictation with Claude/Codex, Esc cancels). It is NVoice's own code (`Sources/ProjectN/NVoice/`), so you no longer need NVoice.app running.

- Settings › **Voice (NVoice)**: on/off switch, menu bar icon on/off, and NVoice's pages — General, AI, People & Words, History, Metrics.
- The shortcut is configurable in Settings › Voice › General: fn (the default), a right-side ⌘ ⌥ ⌃ on its own, an F-key, or a key with ⌃ ⌥ ⌘ such as ⌃⌥D.
- Shares NVoice's data and preferences (`~/Library/Application Support/NVoice/`, defaults domain `dev.projectn.nvoice`): people, dictionary, corrections, history and settings carry over both ways.
- Only one of them listens to fn at a time (same lock file). If NVoice.app is running, Settings › Voice offers *Quit NVoice App & Use ProjectN*; launching NVoice.app while ProjectN has dictation on just opens ProjectN's Voice settings.
- First run: allow **Microphone**, **Input Monitoring** and **Accessibility** for ProjectN. `build.sh` signs with a stable local identity (`ProjectN Local Signing` if present, or `SIGN_IDENTITY=…`) so these grants survive rebuilds.
- Requires macOS 26+ (Apple's on-device `DictationTranscriber`).

## Assistant voice and “Hey N”

Say **“Hey N”** to open the Assistant, then give your prompt. You can also say it in one breath: “Hey N, open Codex in this project.” First record yourself saying “Hey N” at least 3 times in **Settings → Assistant → Listening** (**Record**); until then the microphone stays closed. Switch it off with **Wake with “Hey N”**. Its status appears beside the setting.

Wake listening works in two stages, like a smart speaker. While ProjectN is open the microphone stays on, but the audio only goes to a light sound matcher that compares it with your recordings (MFCC features and dynamic time warping, on this Mac). Nothing is transcribed. When something sounds like “Hey N”, Apple's on-device recognizer transcribes the last ~2 seconds plus what follows to confirm it. If it confirms, that recording moves straight into the prompt, so words right after the wake command are kept. Otherwise the transcript is dropped within 3 seconds. Only your recordings are saved (`hey-n-samples.json` in the ProjectN home). If it wakes when it shouldn't, lower **Sensitivity**; if it misses you, raise it or add recordings (up to 6 are kept). It pauses for regular dictation and spoken replies. Microphone permission and the chosen language's speech assets are required.

The Assistant applies the same saved corrections and dictionary matching as dictation, including during interruptions. Personal terms and app names share Apple's 100-phrase recognition-hint budget; in the Assistant, up to 60 of those go to ProjectN's names (projects, workspaces, named spaces of every workspace, how they're said — “Vibe Voice” for Vibevoice, “project N” for projectN — agents and open panes) and the rest to your personal terms. All dictionary entries remain available for matching afterward. To resolve an ambiguous everyday word, add an explicit **heard → replacement** correction in NVoice's People & Words settings.

### Names, even when dictation gets them wrong

The Assistant finds projects, workspaces and spaces by name without the AI, and it doesn't need the exact spelling:

- **By sound.** Names are compared by how they sound in Spanish or English (b/v, c/k/s, i/y, silent h…), not only by letters: “Vamos al espacio de Bible Boys” opens **Vibevoice**. Spaces of every workspace count, not just the open one (“ve a Videos” from anywhere).
- **Asks when it isn't sure.** If what you said only sounds close (“Boys”, “aseo cap”), it asks “¿Quisiste decir Vibevoice?” or “¿Cuál? NVoice o Vibevoice”. Answer “sí”, “el segundo” or the name. With the AI on, the AI makes that call instead, with the same names and spoken forms in its snapshot.
- **Learns what you confirm.** After you say yes, what it heard goes straight to that place next time (`assistant-names.json` in the ProjectN home; only the Assistant uses it, never dictation).
- **Says what exists.** “Lista los espacios”, “¿qué proyectos tengo?”, “list the workspaces”, “qué paneles hay abiertos”, “dime los agentes” read the names out. If a name isn't found at all, it says so instead of “not a command”.
- **However you ask.** “Necesito que vayas al proyecto Florina”, “¿puedes ir a Solar Devs, por favor?”, “quiero un Codex”, “En Donald, quiero que le mandes este prompt: …”, and “alto” to stop. Pane names match by sound too (“Catherine” → Katherine) when sending a prompt; closing and reconfiguring still need the exact name.

### How a conversation works

- **One microphone session per conversation.** Clicking the orb (or ⌥⌘A, or “Hey N”) opens the mic once; it stays open while you talk, while the Assistant thinks and while it answers, and closes when the conversation ends (“gracias”, a click, or ~8 s of silence). A small mic icon next to the status shows it's on. Each turn is transcribed on that open mic, so there's no gap or lost first word between turns.
- **You see what it hears.** Your words appear in a light bubble as you speak and become the final text when you pause. Click the orb to send right away.
- **Smarter pauses.** The pause setting is the base; a finished sentence (“…en Blog.”) ends your turn sooner, a trailing “y”, “que”, “and”, “the” gives you a moment more. If you carry on talking right after it decided you were done, it waits for the rest and treats both parts as one request.
- **Interrupt by talking.** Answers play through the Assistant's own audio player, so it knows exactly what it's saying at every moment. It compares that with the microphone to tell its own voice (from the speakers) from yours. When you talk over an answer, its voice drops at once. When your voice or words that aren't its own confirm it's you, the answer stops and it listens. “Stop”, “wait”, “espera” and “detente” work too. On a MacBook's own speakers and mic, a whole answer produced no false interruptions in testing. Headphones make it even more reliable.
- **fn always wins.** Pressing your dictation key ends the conversation and gives the microphone to dictation.
- **Voices.** The most natural installed voice is used by default (Siri voices first; their real names, e.g. Carmen, are shown instead of “Voz 2”). Voices are loaded in advance, so the first answer doesn't wait ~4 s for a Siri voice to load. If only basic voices are installed for a language, Settings › Assistant says so; download a Siri or Premium voice in System Settings › Accessibility › Spoken Content.
- **Opening the panel doesn't switch the mic on by itself.** “Listen as soon as it opens” applies when you open the Assistant yourself (its rail button, ⌥⌘1, the floating window), not when the panel reappears after Settings.
- Problems (no microphone audio, the AI not answering) appear as small notes in the conversation instead of being read out; a mic that stops sending audio mid-conversation is reopened automatically.

To check interruptions on your own Mac's speakers: `PROJECTN_LIVE_AUDIO=1 ./scripts/test.sh --filter LiveAudio` (plays ~15 s of speech).

## Assistant pane controls

The Assistant (voice or typed commands, in English or Spanish) can close ordinary Claude/Codex panes and change their model or effort:

- “Close Ada” / “Cierra el panel Ada”.
- “Close all Codex panes” / “Cierra todos los Claude”.
- “Change Ada to Opus 5.5 low” / “Cambia Ada a Sonnet con esfuerzo alto”.
- “Set Ada effort to high” / “Cambia el esfuerzo de Ada a bajo”.
- “Set model to Sonnet” changes the focused pane. “Close last” closes the last pane opened by the Assistant.

Names must match a single pane exactly, including across spaces and workspaces. Tool groups (“all Codex”, “todos los Claude”) apply to the **current space**; a singular tool name requires one matching pane there. “All” by itself means the panes the Assistant opened last. Agent-task panes remain managed through the Agents view.

Models must appear in the app's catalog; efforts must be supported by the selected model. Invalid requests leave every pane unchanged. A model-only change adjusts an incompatible inherited effort as the Model menu does. Permissions are preserved. Claude changes live; Codex restarts and resumes the conversation, with the existing confirmation if it is working. The Assistant reports how many panes accepted the settings, including cancelled restarts. Closing stops and removes the pane just like its close button.

## The app's own directory: `~/.projectn`

```
~/.projectn/
  state.json     projects, workspaces, spaces, panes (+ their Claude/Codex session ids)
  scrollback/    saved terminal output, restored on relaunch
  settings.json  app settings
  agents.json    agent profiles (no credentials)
  backups/       copies of your agents, of your files before each new version, and of any file that got damaged
  agents/        task history, audit log, model list cache, handled Slack events,
                 deliveries/ (criteria, findings, cycle and worktrees of each request)
  integrations.json  Slack settings (tokens are in secrets.json)
  secrets.json   API keys and Slack tokens (file mode 0600, only your user can read it)
  mcp.json       MCP servers for every Claude & Codex session started here
  mcp/           npm prefix for installed MCP server packages (node_modules/.bin is on PATH)
  bin/           your own scripts, on PATH in every session
  claude/        CLAUDE_CONFIG_DIR, only if "Isolate Claude config" is on
  codex/         CODEX_HOME, only if "Isolate Codex home" is on
```

Override the location with `PROJECTN_HOME=/some/path`.

**MCP servers.** Manage them from the puzzle-piece button on the home screen, or edit `mcp.json` directly (same format as Claude's `.mcp.json`). **Import JSON…** (Settings → MCP Servers, or *Add from JSON…* in an agent's Integrations tab) takes the JSON from a server's docs — `{"mcpServers": {…}}` (Claude/Cursor), `{"servers": {…}}` (VS Code), a bare `"name": {…}` or a single server — keeping headers and env. `mcp.json` is readable only by you.
- Claude gets them through `--mcp-config ~/.projectn/mcp.json`. They're added on top of your normal Claude MCP setup.
- Codex gets them as per-launch `-c mcp_servers.<name>.*=…` overrides, so your `~/.codex/config.toml` is never modified.
- "Install" runs `npm install --prefix ~/.projectn/mcp <package>`. Then add a server whose command is the package's bin name.

Every session also gets `PROJECTN_HOME`, `PROJECTN_WORKSPACE`, `PROJECTN_PROJECT` and `PROJECTN_MCP_CONFIG` in its environment.
