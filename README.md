# Copilot Projects

A native macOS terminal workspace for keeping coding-agent sessions organized,
with a [transcript view](#transcript-view) of their Copilot conversations.
Projects and sessions occupy separate navigation columns, and status indicators tell
you what is running, what needs input, and what finished while you were away.

![Two-Level Browser with separate project and session columns beside the native terminal](docs/workspace.png)

Native workspace captures use isolated sample projects, illustrative terminal text,
and an invented conversation. No live workspace content is shown. Each is an
unfocused-window capture of the app's own views, made by a separate capture host
that is given only that sample data; its origin is embedded in the PNG.

## Install

Requires **macOS 26 or later on Apple Silicon**.

Download the latest `Copilot-Projects-<version>.dmg` from
[Releases](https://github.com/sirfergy/copilot-projects/releases), open it, and drag
**Copilot Projects** into **Applications**. Published release builds are Developer
ID–signed, notarized, and stapled.

## Transcript view

The transcript view shows a session's Copilot conversation as turns of rendered
Markdown. Use it alongside the terminal to read a reply with its tables and code
blocks laid out, to scroll back while Copilot keeps working, or to answer Copilot
without going to the terminal.

![Transcript view open as a drawer over the right side of the terminal, showing a prompt, a collapsed Thinking row, Copilot's reply with a table and a code block, a collapsed Tools row, quick-reply suggestions, and the message field with its Steer button](docs/transcript.png)

Open it with **Show session details** in the session's heading. It opens as a drawer
over the terminal's right edge; **Expand to full terminal area** puts it in the
terminal's place. **Copilot Projects ▸ Default View ▸ Transcript** opens it for each
session the first time you select it, and **Full-Width Transcript View** in the same
menu sets whether it opens expanded.

Each turn shows the prompt and its images, Copilot's replies, and collapsed
**Thinking** and **Tools** sections for its reasoning steps and tool calls. A prompt
that a schedule sent is collapsed too, behind a line.
A turn whose request failed ends with the CLI's message in a red box; right-click the
box to copy the message. The running turn is included, followed by a line that shows
Copilot is working and any messages Copilot has not taken yet. In the view you can:

- **Answer a question** by its choices, a text field, or a form. When Copilot's
  `ask_user` question is answered, the answer becomes the next turn.
- **Send a message** that steers the running task or queues after it, and attach
  screenshots or text files to it. Return sends it; `⇧Return` or `⌥Return` adds a line.
- **Send a quick reply** by clicking one of the suggestions above the message field.
  Option-click one, or use its **Edit Before Sending** accessibility action, to put its
  prompt in the field and change it before sending. **Customize Quick Replies…** in the app
  menu sets them.
- **Send a queued message now, or take it back**, with **Send now** and **Take back**
  on a message marked **Queued**; see [Command-line access](#command-line-access) for
  what each does and its limits.
- **Restart the session** with `/restart`; see [Session restart](#session-restart).
- **Rename the session** with `/rename <new name>`, while Copilot is working too; see
  [Native session workflows](docs/usage.md#native-session-workflows).
- **Switch autopilot** with `/autopilot`, `/autopilot on` or `/autopilot off`, while Copilot
  is working too; see [Native session workflows](docs/usage.md#native-session-workflows).
- **Open an ended session** in a new tab with `/resume <session id>`, or find one with
  `/resume`; see [Native session workflows](docs/usage.md#native-session-workflows).
- **Ask a side question** with `/ask <question>` or `/btw <question>`, while Copilot is
  working too: Copilot answers from the conversation and nothing is added to it. The answer
  shows by the composer until you close it; see
  [Native session workflows](docs/usage.md#native-session-workflows).
- **Select and copy text** across messages, and open an image in a larger preview;
  see [Transcript images](#transcript-images).

Permission prompts stay in the terminal. So do other slash commands: the composer
sends anything but `/restart`, `/rename`, `/ask`, `/btw`, those three forms of `/autopilot`
and those two of `/resume` to Copilot as a message. A tool's output is
not shown, apart from images it returned. The view holds at most 200 turns of a
conversation. It needs the session's tracker, which requires Copilot CLI experimental
extensions, so a plain shell or another command-line tool has no transcript.

## Session restart

The transcript composer's `/restart`, **Restart Session**,
**Restart Idle Sessions** and `copilot-projects restart-session` request
`session-restart`. The host and tracker require an idle session without
pending questions or background agents. Waiting schedules do not block it: the
CLI re-arms a persisted session's schedules when it resumes. The tracker
must finish recovering questions for the current conversation before accepting a restart;
incomplete or unavailable recovery blocks it.
Stalled question reads reject the restart request without cancelling shared recovery.
A native message submitted during preflight cancels the restart rather than being overtaken by it.
Session-wide SDK activity must also report no active work, including child tasks;
missing or unavailable activity status blocks a restart even after a tracker reload.
Questions that are too large to display outside the terminal still block a restart until they are
answered in Terminal.
It rechecks readiness and question history, then queues Copilot's own `/restart` through the
SDK for the identified session; it never types into the terminal or sends a
model prompt. Copilot itself owns restarting and resuming.

The tracker publishes an explicit pending-restart marker with its accepted receipt.
This fences new model switches and prompt delivery. Older trackers without this
marker must be reloaded before they can accept a restart; ordinary commands remain
compatible.

The correlated receipt confirms that the command was queued, not that the
restart finished. An ambiguous dispatch blocks further native actions in that
conversation rather than replaying the command. Check Terminal and recover
there if it does not resume. Save unsent text before restarting.
A session whose tracker has stopped cannot be restarted this way; run `/restart`
in its terminal.

When the tracker's own checks refuse a restart or MCP reload, or answer no when a park
or a scripted close asks whether Copilot is idle, the receipt reports
`target-unavailable` whichever check failed. The tracker writes what each check read to its
process log (`~/.copilot/logs/process-<start ms>-<tracker pid>.log`) as
`[copilot-projects] refused <kind> <operation ID>:`.

## Screenshot attachments

The [transcript view](#transcript-view) composer can attach or paste PNG/JPEG
screenshots and send them to an existing Copilot conversation through the native
SDK message path. This needs a Copilot tracker advertising
`image-attachments-v1`. The tracker verifies
the selected model's image limits and resolves session/epoch-bound upload IDs to
inline image bytes before sending. Missing or unsupported images reject the
whole message, never fall back to terminal input.

Uploads are limited to four images, 2 MiB each, and 16 megapixels, further reduced
by the selected model's limits. They live outside project repositories in the
private state directory, expire after seven days, and are reclaimed on subsequent
uploads. Storage is capped at 128 MiB/128 entries without evicting unexpired
uploads.

## Transcript images

The transcript view displays retained inline terminal images beneath
their associated turn. It also shows the PNG and JPEG images attached to a prompt,
under that prompt, and the images a tool returned, under that tool's row in the
turn's Tools section, whose collapsed header counts them. Both are
read from that session's own Copilot event log, so they do not depend on what the
terminal still holds. A sub-agent's tool images are not shown. A turn that has
images the app could read from the event log shows only those: the terminal draws
its own copy of them, so its images for that turn are left out. A turn with no such
image shows the terminal's images as before.
Select an image for a larger, zoomable native preview;
Done, Command-W, or Escape dismiss the preview without ending the session.
Loading and unavailable states keep their space, and decoding is bounded and
off the main actor. No Markdown image URLs are fetched. The only file path read is
one a prompt attachment names, and only while it is a regular file last modified
before its turn began.

Transcript images keep their original turn when the terminal retransmits
unchanged, still-advertised image data. A redraw does not move an older image to
the newest reply. This retains the existing one-image-per-terminal-ID model;
it does not reconstruct attachment history after image data has been discarded.
Images restored from disk without a recorded display origin remain available in
the terminal but are not guessed into a historical transcript turn.
An open preview pins the image being inspected, even if the terminal later
discards it. Closing the view or switching sessions dismisses that preview.

## A workspace for parallel work

- **Projects, sessions, and work.** Choose a project, scan its vertically listed
  sessions, and work in the terminal beside them. Hide the project column to
  reclaim space; background sessions keep running.
- **Attention at a glance.** Running and waiting indicators (including a live
  turn elapsed timer while running, the age of the question a waiting session waits
  on, and clickable `#PR` pills when linked to pull
  requests), unread markers, failed-request markers, a line a session leaves you with
  `ask-user`, a line that says how many prompts are queued for a session, and native
  notifications help you find the session that needs you. Pending
  questions keep the waiting indicator visible even while other activity continues.
  Marks and pills that do not fit on their line go on to another, so a row grows taller
  instead of wider.
- **Session details.** Read each turn as Markdown in the
  [transcript view](#transcript-view), and see usage, background agents, and
  schedules when the connected Copilot CLI supports them.
- **Find any session.** Press `⌘K` to search every project's sessions by name,
  project, folder, or what you worked on. Luna suggests matches by meaning.
- **Pull requests by goal.** Press `⇧⌘P` to open Copilot Pull Requests, a companion
  app that lays out your open pull requests as goal lanes across Draft, Checks,
  Review, and Ready, flags the ones that need you, and takes you to the session
  working on them.
- **Notifications by reason.** Press `⇧⌘N` to open Copilot Notifications, a
  companion app that mirrors your GitHub inbox in lanes by why it reached you,
  splits what was sent to you from what was sent to your teams, and keeps a Dock
  badge and banners current even when its window is closed.
- **Local pull-request reviews.** Choose **Review Pull Request…** from the split
  button's dropdown to open a Copilot CLI session for a GitHub pull request.
  That session starts with the prompt from **Copilot Projects ▸ Pull Request Review
  Prompt…**. Put `{url}` where the pull request URL goes.
- **Resumable terminals.** The bundled `dtach` backend keeps shells and agents
  alive when the app quits or relaunches. You can also reattach over SSH.
- **Remote SSH hosts.** Run Copilot or plain-shell sessions on **This Mac**, any
  SSH host discovered from `~/.ssh/config`, or hosts registered manually in
  **SSH Hosts**. Set a default host per project or choose a host when starting a
  session.
- **Updates.** A published build asks the repository that published it for its
  latest release shortly after launch and every few hours. When a newer one is
  out, a line under the version in the project column names it, and that line or
  **Copilot Projects ▸ Check for Updates…** offers to install it. Installing
  downloads the release's disk image and checks the copy in it: the image's size
  and SHA-256, the publisher, the version, the running app's own Developer ID
  signature, and notarization. Then the app quits, and Copilot Pull Requests and
  Copilot Notifications with it; the copy takes its place and opens as from the
  Dock, without the variables of a shell that started the app; sessions keep
  running. A failure before the new version runs leaves the installed app in
  place, or puts it back, and says why. Where the app or its folder can't be
  changed, the offer opens the release page instead. Releases that need an
  account are read with the accounts signed in to `gh`.

A local tracker supplies automatic status and session details. Other
command-line tools work as ordinary terminal sessions.
Status, alerts, tracker-backed session details and resuming Copilot
conversations after a reboot require Copilot CLI 1.0.113 or newer with
experimental extensions; enable them with `/experimental on` and restart
existing Copilot sessions. Terminal reattach after an app relaunch remains
available without them.

### Compact project navigation

<img src="docs/project-status.png" alt="Compact project rail with selected project, session count, and a labeled waiting-status indicator" width="176">

The rail stays compact while session names have their own scrollable column.
Full project names and activity summaries remain available through tooltips and
accessibility labels.

## Everyday controls

| Action | Shortcut |
|---|---|
| New project | `⌘N` |
| New Copilot session | `⌘T` |
| New plain terminal | `⌥⌘T` |
| End the current session | `⌘W` |
| Reopen closed session | `⇧⌘T` |
| Mark the current session unread / read | `⇧⌘U` |
| Next / previous session | `⌃Tab` / `⌃⇧Tab` |
| Find a session | `⌘K` |
| Show pull requests | `⇧⌘P` |
| Show notifications | `⇧⌘N` |
| Jump to a project | `⌘1`–`⌘9` |
| Jump to a session | `⌃1`–`⌃9` |
| Show / hide Projects | `⌘0` |

Hold `⌘` or `⌃` to reveal numbered navigation hints. Use **Show session details**
in the session's heading to open the [transcript view](#transcript-view).

**Send to Several Sessions…** in the Session menu sends one prompt to the sessions
you check in a list of every session, under its project. Nothing is checked to
begin with, and a parked session can't be checked. Each checked session gets the
prompt as a script's `send-session-prompt` would give it: an idle session starts on
it and a busy one queues it. A quick reply chosen from the pop-up fills in the
prompt, and nothing is sent until you choose **Send**. When a session can't be
handed the prompt, one alert names it and says why. A session whose answer could
not be confirmed is listed there too and counted apart, since it may have the
prompt: look at it before you send again. The prompt is yours, so a session that
is handed it no longer shows the line it left you with `ask-user`, as after a
message from its transcript composer; a session the alert names keeps its line.
Every session the prompt reaches runs a
turn on it. A prompt that decides something, such as approving a merge, decides it
in every session you checked, including any you didn't read first.

**Ask Several Sessions…**, below it in the Session menu, asks the sessions you check
one [side question](#transcript-view) in the same dialog, all at once:
each answers from its conversation as it does for `ask-session`, no turn runs, and
nothing is added to any history. A column at the right of the window lists the
sessions in the dialog's order, each named with its project, with the seconds it has
been asked for and then its answer, or with why it has none in the words of
`ask-session`. The column stays while you work in any session, and the terminal is
narrower while it is shown; **Close** hides it, and the next question shows it
again. Each answer costs what that command costs: the session's Copilot reads its
whole conversation again. Until every session in the list has its answer or its
reason, choosing the command again asks nothing and says so; the next question's
list then replaces the one before.

### Find a session

**Find Session…** (`⌘K`, also in the Session menu) lists every session across
your projects, most recently active first. Type to filter instantly by session
name, project, folder, or the text of its conversation. Use `↑`/`↓` (or
`⌃N`/`⌃P`) to move, Return to switch to that session, and Escape to clear the
search or close the finder.

When you pause typing, Luna (`gpt-6-luna`, always) also suggests sessions that
match what you described rather than the exact words, with a short reason.
Its picks never reorder the instant matches; extra picks appear below them.
First, Luna runs a fast pass with no tools over each live and recent ended
session's name, project, folder, and short excerpts of its first and recent
requests and latest reply. Once that pass finishes, Luna searches your full
local `session-store.db` history using `session_store_sql` against a disposable
snapshot of the database, surfacing older ended sessions that can be resumed
with Return. Both runs execute in a temporary Copilot home that is deleted
afterwards, so these lookups don't add sessions to your Copilot history or load
your MCP servers. If the Copilot CLI is missing or signed out, the instant
results still work and the finder says why Luna couldn't help.

### Pull requests by goal

**Pull Requests** (`⇧⌘P`, in the Window menu and the menu bar extra) opens
**Copilot Pull Requests**, a separate app that ships inside Copilot Projects, or
brings it forward when it's already open. It has its own Dock icon and stays in
`⌘Tab` while it's open, so you switch between it and your sessions like any other
app. To keep it in the Dock, Control-click its icon and choose **Options ▸ Keep in
Dock**. Closing its window quits it; that never ends a session.

It shows your open pull requests. Each row is a goal: a set of pull requests
working toward one outcome. Its columns are the stages Draft, Checks, Review, and
Ready, so one row shows how far a goal has got and what is holding it up.
Non-draft PRs in **Checks** also show an eye icon and **Ready for review** below
their check status or blocker. This means reviews can start, not approval or
merge readiness. It does not change the column, and avoids repeating readiness
in **Review** and **Ready**.

- **Goals come from your sessions.** A pull request belongs to the live Copilot
  session whose conversation keeps naming its head branch: the session that pushes
  the branch, not one that merely reviews or lists it. Pull requests sharing a head
  branch across repositories join the same goal. To regroup one, open its
  menu and choose **Move to Goal ▸** another goal or **New Goal…**.
- **What needs you** is ranked: a linked session waiting for your input, merge
  conflicts, failing *required* checks (optional failures don't count), changes
  requested, unresolved review threads (Copilot's are called out), ready to merge,
  and behind its base branch (only after review, and never with a merge queue).
  Pull requests with no live session, or with no activity for three days, are
  flagged more quietly. Goals whose sessions need you come first.
- **Act from it.** **Go to Session** brings Copilot Projects forward on the goal's
  session. A goal with no session offers **Start Session**, which opens Copilot in
  the current project (or one you pick), in its selected tab's folder or else the
  project's default, with the pull request links as its prompt,
  then shows it. When an ended Copilot session worked on the goal, it offers
  **Resume Session** instead, reopening that session in a new tab in the folder it
  worked in (its menu still has **Start New Session**). Ended sessions are found
  through the Copilot CLI's local session store; one whose folder is gone, or that
  another Copilot CLI has open, isn't offered. Double-click a pull request, or press
  `⌘Return`, to open it on GitHub. Use `↑`/`↓` to move and Return to go to its session.
- **Focus without losing context.** **All** keeps every goal visible; **Needs you**
  keeps goals with at least one PR needing attention, including their quieter
  sibling PRs. A shared session's status appears beside the goal, leaving each PR
  to show its own blocker or readiness. **Resume in _project_** names the destination
  before you click. GitHub freshness, incomplete status, and the connection to Copilot Projects are
  shown separately, and session creation waits until matching finishes.
- **Copilot Projects closed?** The lanes keep the sessions it last reported, with
  their states unknown, and their buttons become **Open Copilot Projects**.
- **Owners** limits the window to one or more organizations or users, such as
  `github` and `my-org`; each is its own token in the Owners popover. Only pull
  requests in those owners appear. Leave it empty to include every owner, up to
  your hundred most recently updated pull requests. It's saved with Copilot
  Projects' settings.

The window reads GitHub with the accounts you signed in to with the GitHub CLI
(`gh auth login`); every signed-in github.com account is included. Tokens stay in
memory, and requests go straight to the GitHub API. It refreshes when opened
and every five minutes while open, or on demand with `⌘R`. It reads your sessions
from Copilot Projects over its local control socket every two seconds while its
window is visible. Matching pull requests to sessions reads each live session's
Copilot CLI event log once, then only what was added since. Looking for an ended
session reads, in the background and 1 GB at a time, only the event logs of
sessions the Copilot CLI's session store ties to a pull request, each once. The
match counts and any goals you name are kept under
`~/.local/state/copilot-projects/pull-requests/`. Only one copy of the app writes
there; opening another brings the first forward. If that folder can't be locked,
the window opens anyway and says that it saves nothing.

### Notifications by reason

**Notifications** (`⇧⌘N`, in the Window menu and the menu bar extra) opens
**Copilot Notifications**, a separate app that ships inside Copilot Projects
beside Copilot Pull Requests. Unlike Pull Requests it keeps running after you
close its window, like Mail, so its Dock badge and banners stay current; quit it
with `⌘Q`. Once you've opened it, Copilot Projects starts it in the background
whenever it launches; turn that off with **Start Notifications with Copilot
Projects** in the app menu.

It mirrors the GitHub notifications inbox of every account signed in to `gh`.
Each row is a reason, grouped by how it reached you:

- **To you:** review requests, mentions, assignments, activity on pull requests
  and issues you opened, and conversations you took part in.
- **Via your teams:** review requests and mentions that reached you only because
  you're on a team, named on each thread (for example `@github/reviewers`).
  GitHub's `review_requested` reason doesn't say which, so each pull request's
  review-request history decides: a request is yours if you were ever asked by
  name, and stays with **To you** until that's known.
- **Watching:** new threads in repositories you watch and threads you subscribed to.
- **Quiet:** CI activity and everything else. Quiet threads are listed but never
  badged or bannered.

Its columns are **Since you looked** (unread changes you haven't acted on yet),
**Today**, **This week**, and **Older**. Looking at the window moves nothing: a
thread leaves **Since you looked** once you open it, mark it read or done,
unsubscribe, go to its session, or copy its link, and comes back when something
new happens on it. Each cell shows
five threads, unread and newest first; **Show more** reveals the rest.

- **Act from it.** Double-click a thread, or press `⌘Return`, to open it on
  GitHub; that marks it read there too. Return goes to the Copilot session working
  on a pull request when there is one (the same match Pull Requests uses), else opens
  it; going to the session marks it read too. `E` marks the selected thread done and
  moves to the next, `⇧I` marks it read, and `⇧M` unsubscribes (it ignores the
  thread, even in a repository you watch, until you're mentioned or asked again).
  Each lane's menu marks the whole lane read or done. Read and done are written to
  GitHub, so your inbox matches everywhere. GitHub keeps listing done threads among
  read ones, so the app remembers what it marked done and keeps those out after a
  restart too, until something new happens on them.
- **Already answered threads clear themselves.** A review request, mention, team
  mention, or assignment is marked done on GitHub once your latest review (approve,
  request changes, or comment), comment, merge, or close on it came after the last
  time you or a team you're on was mentioned, asked to review, or assigned. Others
  approving or replying afterward doesn't bring it back; being mentioned, asked, or
  assigned again does, including an @mention in a description, comment, review, or
  inline review comment (an edit counts from when it was made). It's judged from
  each pull request or issue's newest 60 timeline events and 20 reviews (20 comments
  each); when that history is cut short, it assumes you might have been asked at its
  oldest point, and a thread with nothing aimed at you is left alone. Each thread is
  checked again just before it's cleared, so one that changed meanwhile waits for
  the next read. The filter row counts what was cleared this run, and its tooltip
  lists them; GitHub's Done view keeps them all.
- **Hide CI, your own PRs, drafts, what's settled, or other owners.** CI activity and
  activity on your own pull requests (the Pull Requests window already covers
  both; a mention or review request on one still shows), draft pull requests
  (review requests on them too), merged pull requests, closed pull requests, and
  closed issues are hidden by default; the filter row's **Hide** menu turns each
  back on, and its tooltip lists what's hidden. **Owners** in the header (like the
  Pull Requests window's, but its own list) keeps only threads from repositories in
  the organizations or users you name. Hidden threads stay in your GitHub inbox
  (threads you'd already answered are still cleared) but don't show, count toward
  the badge, or raise banners; "N of M threads" counts them, and its tooltip says
  what's hidden and why. A thread whose state couldn't be read is never hidden,
  and neither is one that's changed since it was last seen closed, until it's
  read again.
- **Badge and banners.** The Dock badge and Copilot Notifications' own menu bar
  item (a bell with the count; **Banners** turns it off) count unread threads that
  need you: To you, Via your teams, and Watching. A review request whose pull
  request is already merged or closed, or whose request to you and your teams was
  withdrawn, has nothing left to review, so it stays listed, quietly, and the
  header counts it separately; a mention or reply on a closed thread still counts. **Banners** chooses which of those raise a banner when
  something new arrives; more than three at once become one summary banner, and
  nothing already waiting when an account is first read is announced. When only the
  newest threads were read and none needs you, the header says so rather than
  claiming nothing does.

It reads each account's unread threads you take part in (up to 1,000), the newest
200 unread threads of every kind, and up to 200 threads read in the last three days. When
an inbox holds more, the footer says so and links to your inbox on GitHub. It
asks GitHub whether anything changed once a minute, or less often when GitHub asks
(an unchanged answer is free), and reads the inbox again when it did, or every five
minutes. Pull request and issue states, and who was asked to review, come from
batched GraphQL queries, each subject read again when it changes; an unread review
request on an open pull request is checked again every fifteen minutes. Its last
look, banner choices, and the count Copilot Projects' Window menu shows are kept under
`~/.local/state/copilot-projects/notifications/`. Only one copy writes there;
opening another brings the first forward.

VoiceOver exposes each session's selection and attention state, with separate
select and end actions. The transcript view opens and closes without animation
when Reduce Motion is enabled.

The **+** side of the split button starts an interactive Copilot CLI session immediately,
inheriting the current session's working directory. Its dropdown offers
**Start with Prompt…** (a multiline composer), **New Terminal** (just a shell), and
**Review Pull Request…** (a GitHub pull request URL dialog).
The composer has a **Start in autopilot** checkbox, off each time, and once a prompt template
is saved (**Copilot Projects ▸ Prompt Templates**), a **Template** pop-up that starts at
**None**. With a template chosen, Copilot is sent the template's text, a blank line and your
prompt, the prompt may be as long as the template leaves room for, and the session's starting
prompt is your prompt alone.
The composer's **Model** pop-up starts at **Default** each time, which starts the session as
any new session is started: on the project's default model when one is set (right-click the
project, **Default Model ▸**). The other items are the models a Copilot session running on the
chosen host reports, read when the composer opens and when Host changes; with none, the
pop-up is disabled. Under it, an **Effort** pop-up and a **Request long context (otherwise use
Copilot settings)** checkbox offer what that list gives for the chosen model, and name nothing
until you choose. [docs/usage.md](docs/usage.md) says what each choice sets, and what
happens with a model Copilot does not offer.
To change the review prompt, choose **Copilot Projects ▸ Pull Request Review Prompt…**.
Put `{url}` where the pull request URL goes. **Restore Default** returns the built-in
adversarial-review prompt. Copilot Notifications and the CLI use that
same prompt.
The Session menu and project context menus also offer Copilot, starting-prompt,
and plain-terminal creation. New projects
created with `⌘N` also start with Copilot. Copilot Projects never adds `--allow-all`;
tool approvals follow your normal Copilot CLI permission settings.

### Park idle sessions

An idle session's Copilot keeps its memory. Parking quits Copilot in an idle session
and keeps the session in your list with its transcript. Copilot starts again in the
same row, with the same conversation, when you open the session. That takes a few
seconds. Parking closes the session's terminal, so anything else running in it ends too.

Parking is off by default. Turn it on with **Copilot Projects ▸ Park Idle Sessions**. With
**Only When I Choose**, the Session menu has **Park Session**, **Park All Idle
Sessions…**, and **Resume Session**, and right-clicking any session offers **Park
Session** for that session. A script can do both with `park-session` and
`unpark-session`, described under [Command-line access](#command-line-access).

**After 4 Hours** and **After 24 Hours** add a timer to all of that: a session that has
been idle that long is parked without you choosing it. A session counts as idle from the last
time anything was written to its conversation, or from when its Copilot process started,
whichever is later. So a session that is resumed by the app or restarted gets the full
time again, and looking at a session without sending anything changes nothing. Time the
Mac was asleep counts. The app looks about every ten minutes, starting ten minutes after it
launches, and parks one session at a time. Parking is explained only the first time it is
turned on: where it is already on, choosing a timed option says nothing, and sessions
already idle that long start being parked within about ten minutes. The timer parks only
what **Park All Idle Sessions…** would: it follows the rules below and leaves alone the
session on screen, a session open in another client, and one whose Copilot is running
another session too.

A session is parked only after Copilot confirms it is idle. Sessions that are working,
waiting for you, scheduled, or running background work are
left alone, and so is one whose latest request failed. A session with something you
haven't seen can be parked, and its row keeps the unread mark. Text typed in a session's
terminal but not sent is not kept.

### Remote SSH hosts

Copilot Projects discovers remote execution hosts automatically from `~/.ssh/config`
(and any `Include` files), skipping wildcards, loopback addresses, and Git hosting
providers (`github.com`, `*.ghe.com`, `gitlab.com`, `bitbucket.org`, Azure DevOps).
You can disable `~/.ssh/config` auto-discovery or register and remove SSH hosts
manually from **Copilot Projects ▸ SSH Hosts** or the **+** split button's
**SSH Hosts** menu (persisted in `~/.local/state/copilot-projects/hosts.json`).

Add an optional `# copilot-projects:` comment above a `Host` entry to customize its
display name, default working directory, or visibility:

```sshconfig
# copilot-projects: name="woodhaven" cwd="/root/Repos"
Host woodhaven.thefergies.com
  User root

# copilot-projects: ignore=true
Host jumpbox.internal
```

- **Per-project default host:** right-click a project and choose **Default Host ▸**
  to run new sessions in that project on a remote host by default.
- **Per-session host override:** choose a host under **Run on Host** in the **+**
  split button menu, or pick a host in **Start with Prompt…** and **Review Pull
  Request…**. Projects and sessions running on a remote machine show a host badge on
  their own line in the sidebar.

In the composer, Return adds a line, `⌘Return` starts Copilot, and Cancel creates
no session. Failed preflight checks keep your draft. If Copilot or its backend becomes
unavailable, choosing **New Terminal** discards the draft and opens a plain shell
without submitting it. Each session remembers its starting prompt across restarts and
reopened tabs; right-click its row to choose **Copy Starting Prompt** or **View
Starting Prompt…**. It is never automatically resubmitted.

**Ending a session stops its processes. Quitting the app does not**, when the bundled
`dtach` backend is available. Closing the last window quits by default; enable
**Keep Running When Window Closes** to leave the host in the menu bar.
Plain-shell scrollback does not survive a detach; full-screen tools can repaint
when reattached.

**End Session** (including `⌘W` and the session row's x button) asks for confirmation when
the app reports running, waiting, background, scheduled, or pending-input work.
A single idle session ends immediately; unread completion markers alone do not
trigger a prompt. **Reopen Closed Session** (`⇧⌘T`) reopens the most recently
closed session in its original project and tab position, resuming its Copilot CLI
conversation when one was recorded; **Recently Closed Sessions** in the Session
menu and the **+** split button's dropdown lists recently closed sessions so you
can reopen any of them directly. **End Project** also confirms whenever it contains multiple
sessions. Cancel ends nothing, and a project that gains sessions while the dialog
is open must be reviewed again. Ending removes sessions from the workspace and
stops their processes; project files are not deleted. A phone ends a project under the
same rule, after its own confirmation, and the Mac asks nothing.

These are user-interface safeguards based on reported activity, not a new process
detector. Automation and raw terminal commands retain their existing behavior.

## Command-line access

On first launch, the app installs a launcher at `~/.local/bin/copilot-projects`.
Add that directory to your `PATH` if needed.

```bash
copilot-projects ping
copilot-projects list-projects
copilot-projects list-hosts
copilot-projects list-hosts --json
copilot-projects session-host
copilot-projects set-pull-requests https://github.com/owner/repo/pull/12
copilot-projects ask-user "Pick the rollout: a flag or a ramp"
copilot-projects watch-pull-requests owner/repo#12
copilot-projects list-status
copilot-projects list-status --json
copilot-projects new-project myapp --default-host woodhaven
copilot-projects set-default-host woodhaven --project <id>
copilot-projects new-session --project <id> --cwd /path/to/repo --host woodhaven
copilot-projects focus --session <id>
copilot-projects doctor
```

Inside a session, `session-host` prints the host that session runs on and its project's
default host (add `--session <id>` to ask about another session; any other argument is
refused):

```text
host: woodhaven.thefergies.com
project-default-host: local
```

Both are the ids `list-hosts` prints and `--host` takes; `local` is this Mac. A saved host
that matches none in that list is still printed by the id saved for it. A session keeps the
host it was started on: changing its project's default host changes where later sessions
start, not where this one runs.

A session's `#PR` pills are collected from the prompts it is given and from a plain
`gh pr create` it runs. To say which pull requests are a session's own, run
`set-pull-requests` inside it with their URLs or `owner/repo#N`. Its pull requests become
exactly those named, three at most, and none when none is named; with `--add` those named
are added to the ones it shows now. From then on the session shows what was set, and
nothing collected is added. A pull request opened through a script is not collected, so the
script, or Copilot after it, runs the command. A name is one argument, and the command
prints the pull requests it set. A flag it does not take, or a blank name, is refused.

A pill shows what GitHub last said of its pull request: a merged one has a circled check
mark in place of the pull request symbol, and one closed without merging a circled cross.
An open one looks like one whose state the app does not know. VoiceOver says the state of
each pill it knows, `open` too, with the session's status. How the app learns the states,
and how old one can be, is under `pullRequestStates` below.

A session that waits for a pull request can ask to be told when it is merged or closed, and
when the checks of its head come to rest, in place of a scheduled prompt that looks at it:
`copilot-projects watch-pull-requests`, run
inside the session, with the pull requests' URLs or `owner/repo#N` (add `--session <id>`
for another session). With no name it takes the session's own pull requests. The app asks
GitHub for each one once, with the accounts `gh` is signed in to, and watches those that are
open or closed. The command prints each with the state it read, one to a line as
`owner/repo#12 open`: that is the state the session has been told. They join the ones the
session watches already, and one named again is watched from the state read now. A pull
request that is already merged, or a name that none of those accounts can read or that is
not a pull request, is not watched, and no longer if the session watched it: the command
says which and why, lists those of them it does watch after `Watched:`, and exits 7. When
GitHub could not be asked about one of them, because it did not answer for it or `gh` is
signed in to no account, the command changes nothing, says so and exits 5. A name that is
neither a URL nor `owner/repo#N`, and a session with no pull request when none is named,
exit 2 and ask GitHub nothing. For a session the app does not have the command exits 1, and
4 when the session ends while GitHub is asked. The command waits for GitHub's answer for up
to 30 seconds. It can fail at its client, when the answer takes longer or the command is
interrupted, while the app still stores the watch once GitHub answers: `list-status --json`
shows whether it did. An `--off` that is run for the session meanwhile wins: the command it
overtook changes nothing, and exits 3 if it still waits. Two commands for one session that
overlap are stored in the order GitHub answers them: the last answer decides for a pull
request both name, and `list-status --json` shows what is watched.

The app then reads the state of a watched pull request with the others, also when it is not
one of the session's own (how and how often is under `pullRequestStates` below). A pull
request a session has just named shows no state on any session's row or in
`pullRequestStates` until the app's next read, which can be 15 minutes: what the app held
of it could be older than the state the session was told, so the app drops it, also when it
was the same. Another session that watches the same pull request, and was not yet told of a
change the app had read, is told only after that next read, and not at all if the change is
undone by then. When a state the app reads is no longer the one the session was told, the
app sends the session one prompt:

```text
[Copilot Projects, pull request watch] What GitHub last told the app:
- owner/repo#12 merged
- owner/repo#15 closed without merging
This session was to be told. It is all the app knows: read the pull request before you act. These are no longer watched. If a schedule in this session still polls them, stop it.
```

A pull request is `merged`, `closed without merging`, or `open again` for one that was
closed when the watch was set. The prompt holds those words and each pull request as
lowercase `owner/repo#N`, also when a URL named it, and nothing that anyone wrote on GitHub.
One prompt names every such pull request of the session, forty at most, with the rest in a
prompt that follows once the session is free again. Each one a prompt names is watched no
longer: run the command again to hear of it again. The prompt is sent as
`send-session-prompt --steer` sends one, and only to a session
that the app's last reading found between turns and whose Copilot takes a prompt: a turn
that begins as the prompt is handed over takes it as a steer. A session in a turn, its own
or a scheduled prompt's, one that waits on a question or a permission request, and one whose
Copilot is not running are told at the first reading of the session, a few seconds apart,
that finds it free. The app goes by the state it last read, so a change that is undone
before a read, or before the session is free, is not told. A parked session is not started
for it: it is told once it runs again.
A watch does not hold off the timer of **After 4 Hours** and **After 24 Hours** as a
scheduled prompt does, so with either set a session that only watches is parked once it has
been idle that long. A session whose Copilot never takes a prompt from the app, such as one
on a remote runtime, is never told. A watched pull request that no account can read any
longer stays watched and is not told; `pullRequestStates` keeps the last state read. A state
can be about 15 minutes old, so the prompt can come that long after the merge, and later
while the app's reads fail (see `pullRequestStatesReadAt` below).

The app also tells the session when the checks of a watched pull request's head have come to
rest. Every watch does: there is no way to hear of a merge or a close alone, and a watch that
was saved before the app told of checks is told of them too. With each read it asks GitHub
about each watched pull request, in the same request, for its head commit, GitHub's one
state for all the head's checks, and how many check runs and how many commit statuses GitHub
counts in each state. It lists no check, so it reads no name. Once GitHub counts no check run
of the head as queued, in progress or pending, and the pull request is open, the app sends
the session a prompt of another kind, at a reading where it has no news of a state for that
session:

```text
[Copilot Projects, pull request watch] GitHub last told the app that no check run of these heads is queued or running:
- owner/repo#12 at 1a2b3c4: none failed
- owner/repo#15 at 9f8e7d6: none failed, and at least one check still waits, for a person or for a service that still runs
- owner/repo#18 at 5e6f7a8: GitHub counts at least one check as failed or cancelled, which can be an older run of a check that has passed since, and another can still wait
This session was to be told. It is all the app knows: read the pull request before you act. These stay watched: this session is told again when the checks of a head come to rest in another way, and of a new head.
```

Each line has the pull request, the first seven characters of its head commit, and one of
those three sentences, by GitHub's state for the checks together: the first for success, the
second for pending or expected, the third for failure or error. The prompt holds nothing
that anyone wrote on GitHub. GitHub's state counts every run of a check on the head: when a
workflow has run again as a new run, the run before it that failed or was cancelled still
makes the state a failure, though the check has passed since, so the third sentence claims
no more than GitHub does. A job that is run again within its workflow run takes the place of
its earlier attempt. One prompt names 25 heads at most, with the rest in a prompt that
follows once the session is free again.

A pull request the session is told of in this way stays watched. The session is told again
when what GitHub says is no longer what the session was last told for that pull request: a
new head, or another state or other counts for the same head. So it hears of a check that is
run again and passes, of a job that began after the others had ended, and of a person's
approval. It also hears of a workflow that a label or a review request starts again, once
that ends, also when it ends as it did before. A job run again within its workflow run that
ends as it did is not told: GitHub then says what it said.

These are the limits. A commit status never holds the prompt back, because one that waits
for a person does not end by itself: so a service that reports by commit status and still
runs is told as "still waits" where nothing failed, and the session is told again when it
ends, and before that at each read by which more of its statuses have ended. A check run
that a service leaves in progress until a person acts holds the prompt back for good. A read
in the moment between two jobs of one workflow, when one has ended and the next does not
exist yet, finds no check run running and tells early; the session is told again when the
later job changes a count. A head with no check is not told. The checks are read as the
account that reads the pull request's state: where that account may not read checks, the
session is not told of them, also when another account that `gh` is signed in to could read
them. A pull request that a session has just named is told of its checks after the app's
next read, which can be 15 minutes, also when they came to rest long before. A session that
must not miss the end of the checks keeps a slow scheduled prompt of its own.

The pull requests a prompt names count as told once the app has handed the prompt to the
session's tracker: it is not sent again, also when Copilot then does not take it. A session
can be told twice of the same change in two cases. Where the app cannot tell whether the
tracker has the prompt, it sends another at a later reading. And an app that is stopped
between handing a prompt over and saving the shorter watch sends it again when it starts.

The watch is saved with the session, each pull request with the state the session was told,
so it is there after the app restarts, and a change from while the app was not running is
told after its first read. `list-status --json` has it as `pullRequestWatch`. What the
session was last told of the checks of each pull request's head is saved with the session
too, so a restart does not tell it again. The app keeps it while the session watches that
pull request and forgets it when the watch of it ends: a pull request that is watched again
is told its head's reading once more, exactly as one that is watched for the first time is.
`list-status --json` does not print it. The watch
belongs to the session in the app, not to its Copilot conversation: it stays when the
conversation changes, as with Copilot's `/new` or `/resume`, and the prompt then reaches a
conversation that did not ask, as it does when another session set the watch with
`--session`.
`copilot-projects watch-pull-requests --off` ends the session's watch of every pull request
and takes no name; ending the session ends it too. An older build of the app does not read
the watch and drops it the next time it saves the workspace, with nothing said: after going
back to one, run the command again once a build that knows it runs. A build that reads the
watch and tells no checks keeps the watch and drops what the session was told of the checks:
back on a build that tells them, the session is told once more of each head at rest. An app
left running from before it learned the command answers `unknown command`, so restart the
app after updating.

A session can leave you one line to decide on without stopping for it:
`copilot-projects ask-user "<one line>"`, run inside the session. Unlike a question Copilot
asks with its own question tool, it does not hold the turn: the session goes on, and its
scheduled prompts and queued messages keep arriving. The line shows under the session's name
in the sidebar (hover it for **Asks you** and the whole line), the status bar and the
project column count the session, and **Next Session Needing Attention** visits it after
sessions that wait for input, beside failed requests, whether the session is running, idle
or parked. A child session's line is on the child's own row, which shows under a collapsed
parent. `list-status` prints it after the status, as `idle — Asks you: <line>`, and as
`idle — Parked; asks you: <line>` for a parked session; `list-status --json` has it as
`ask`. The app keeps one line of at most 200 characters: line breaks, control characters
and runs of blanks become single spaces, and a longer text is cut. The command prints the
line it kept, and the line is saved with the session, so it is there after the app
restarts. A new line (one where none stood, or one that differs from the line that stands)
posts a notification titled **Asks you**, under the rule every notification of a session
follows: no Mac banner while that session is on screen. The same line again posts nothing.

The line stays until the session runs `copilot-projects ask-user --clear`, until it asks
again (the new line replaces it), until you send the session a message from the transcript
composer or a prompt with **Send to Several Sessions…**, or until the session is ended (a
scripted `close-session` leaves a session alone while its line stands). A quick reply sent
from the composer counts as your message.
The line goes when you send: a message that Copilot then does not take leaves
it cleared. A session that the alert of **Send to Several Sessions…** names keeps its
line. Nothing else clears it. A message typed into the session's terminal does not:
the app cannot tell it from a prompt another session or a script sent. A message from a
client connected through remote access does not either: the session clears the line when it
has its answer. Neither do the buttons under **Usage and background work** that send a
fixed prompt (**Run Now** and **Stop** on a schedule, **Stop & Poke**), a scheduled prompt,
a prompt sent with `send-session-prompt`, parking, or restarting or quitting Copilot in the
tab. To take a line back yourself, run `copilot-projects ask-user --clear --session <id>`
in any terminal (`list-status` prints the id). Give the line as one quoted argument that
does not begin with two dashes. The command takes a line or `--clear`, not both, and
`--session <id>` for another session; any other argument that begins with two dashes is
taken as a flag and refused.

The mark shows only what sessions run, so a session's instructions should say when: run
`copilot-projects ask-user` when a turn ends with a decision left for the user; run
`copilot-projects ask-user --clear` when it is answered or the session has decided it; a
step that is the user's by rule, such as a merge the user keeps, is not an ask. A session
that follows this runs the command again when your message was not the answer.

`list-status` prints one line for each session: its project and title, its status and its
id. For a script, or a session that coordinates others, `list-status --json` prints the
same sessions in the same order as one line of JSON, `{"sessions":[…]}`, with what the app
holds of each, and beside them `pullRequestStatesReadAt` once a read of the pull requests'
states has reached all of them:

```json
{"pullRequestStatesReadAt":"2026-12-05T20:58:40.000Z","sessions":[{"activeSubagentCount":0,"contextTokenLimit":200000,"contextTokens":81234,"copilotSessionId":"0f1e2d3c-4b5a-4000-8000-000000000001","foregroundTurnActive":true,"host":"local","id":"<session id>","mode":"autopilot","oldestQuestionAt":"2026-12-05T21:02:11.000Z","openPermissionCount":0,"openQuestionCount":1,"parentSessionId":"<session id>","project":{"id":"<project id>","name":"Fleet"},"pullRequestStates":{"owner/repo#12":"open"},"pullRequestWatch":{"owner/repo#12":"open"},"pullRequests":["owner/repo#12"],"queuedPromptCount":1,"scheduleCount":1,"scheduledTurnActive":false,"status":"waiting","title":"Child","unread":true}]}
```

| Key | Value | Absent when |
|---|---|---|
| `id`, `title` | The session's id, which `--session` takes, and its title | never |
| `project` | The `id` and `name` of its project | never |
| `parentSessionId` | The session it is grouped under | it is grouped under none |
| `host` | The id of the host it runs on, as `session-host` prints it: `local` is this Mac | never |
| `status` | `idle`, `running` or `waiting`, the word the table prints | never |
| `parked` | `parking`, `parked`, `resuming`, or `failed` when it could not be started again | it is not parked |
| `ask` | The line it left you with `ask-user` | it asks nothing |
| `unread` | Whether it shows as unread, the table's `[unread]` | never |
| `pullRequests` | Its pull requests as `owner/repo#N`, set or collected; `[]` when it has none | never |
| `pullRequestStates` | What GitHub last said of those pull requests: an object from each one's `owner/repo#N`, written as in `pullRequests`, to `open`, `merged` or `closed`. It holds only the ones whose state the app knows | the app knows the state of none of them |
| `pullRequestWatch` | The pull requests it is to be told about, set with `watch-pull-requests`: an object from each one's `owner/repo#N` to the state it was last told, `open` or `closed` | it watches none |
| `copilotSessionId` | The Copilot session recorded for it | none is recorded: Copilot's tracker never ran in it, or Copilot was exited there |
| `mode` | Copilot's mode in its own word: `interactive`, `plan` or `autopilot` | no reading, or Copilot names none |
| `foregroundTurnActive` | Whether Copilot is in a foreground turn, which the turn of a scheduled prompt is not | no reading |
| `scheduledTurnActive` | Whether Copilot is in the turn of a scheduled prompt | no reading |
| `activeSubagentCount` | How many subagents it is running | no reading |
| `scheduleCount` | How many scheduled prompts it has | no reading |
| `openQuestionCount` | How many questions and forms it waits on, which `questions` lists | no reading, or its tracker does not list them |
| `openPermissionCount` | How many permission requests it waits on | no reading, or its tracker does not list them |
| `oldestQuestionAt` | When the earliest of those questions and forms was asked, an ISO 8601 time in UTC; a permission request carries no time | no reading, its tracker does not list them, or no question or form is open |
| `queuedPromptCount` | How many prompts are in Copilot's queue, which `queued-prompts` lists | no reading, or its tracker does not list the queue |
| `contextTokens`, `contextTokenLimit` | The tokens in Copilot's context, and the size of that context | no reading, or Copilot has not reported them |

"No reading" means the app holds nothing fresh from the session's tracker: the session is
parked, runs no Copilot or one without its tracker, its Copilot has stopped reporting, its
tracker has lost its connection to Copilot, or its tracker's file does not name the Copilot
recorded for the session. What comes from the tracker is then left out, and never printed as
`0` or `false`, so a script can tell "none" from "not known". A key with no value is always
left out; none is `null`.

A session that reads `idle` may not be done: `foregroundTurnActive`, `scheduledTurnActive`
and `activeSubagentCount` say whether a turn is still open or subagents are running. One
that reads `waiting` with both counts at `0` waits on something that is neither a question
nor a permission request, such as a budget decision, unless `status` is keeping its last
word (below). A count is of what the tracker lists. It lists at most a few dozen questions,
forms, permission requests and queued prompts, so such a count that high can be short.
Where they are printed, `scheduleCount` and `queuedPromptCount` are of the tracker's last
successful read of them from Copilot: `0` until the first, and unchanged after one that
fails.

Whether a reading counts is judged when the document is asked for: it counts until its
tracker's last report is 15 seconds old, so a Copilot that has just stopped can still be
printed for that long. What a reading says is what the app read at its last scan, normally
under a second old and never older than those 15 seconds. `status` keeps its last word
while the app holds no reading it can use, or while the reading's own check of Copilot is
not usable, so it can stand beside no tracker keys, or beside keys that disagree with it,
until the app takes the session's Copilot as gone.

To find the sessions that hold a pull request, match its name in `pullRequests` as it is
printed there, `owner/repo#N` with the owner and the repository in lower case (a URL, or
another case, matches nothing):

```bash
copilot-projects list-status --json | jq -r --arg pr 'owner/repo#12' '.sessions[] | select(.id != env.COPILOT_PROJECTS_SESSION and (.pullRequests | index($pr))) | .id'
```

It prints the id of each such session, one to a line, and nothing when there is none. It
prints nothing too when `list-status` fails, which is not none. Run in a session's
terminal, it leaves that session out, which can hold the pull request too once its URL was
in a prompt it was given.

Holding is not owning: a session whose pull requests were not set can hold one only because
its URL was in a prompt it was given, several sessions can hold the same one, and a session
shows three at most, so it can work on one that it does not hold. Send a prompt to a
session found this way only when the line prints exactly one id. One holder is still only a
holder: read its title in `list-status` before you send, and ask the user when the title
does not say that the session works on the pull request. When the line prints none or
several, stop and list them: never pick one.

`pullRequestStates` does not come from the tracker, so a parked session has it like any
other. The app asks GitHub for the states when it starts and then at most every 15 minutes,
with the accounts `gh` is signed in to, so a state can be about 15 minutes old. A read that
fails keeps what was known, and a state is then older. `merged` is final, and the app does
not ask for that pull request again while a session holds it. `closed` is closed without
merging, and can be opened again. A pull request that a session watches is read with the
ones sessions hold, and counts as held below. Each time it looks, the app forgets the state
of a pull request that no session holds, so one that a session takes up later has no state
until it is read. One that is given up and taken again before that look keeps what was last read
until the look, which is still about 15 minutes old. A pull request that is missing from
the object is not known to the app, which does not say that it is open: GitHub has not
answered for it yet, or none of those accounts can read it.

`pullRequestStatesReadAt` is when the last read began that could ask GitHub about every
pull request, as an ISO 8601 time in UTC. A read could not ask about one when no account
gave its state and GitHub did not tell each account that it cannot read it, because a
request failed or GitHub answered with an error of its own for that pull request, or when
`gh` is signed in to no account; an account that got no answer does not count when another
account gave the state. The accounts are those `gh` lists as good at that moment; one whose
check by `gh` fails or times out is not asked.
It is absent until the first such read after the app starts. The app reads only while a
session holds or watches a pull request that is not merged, so the time stands still while
there is none to ask for, and a session that then takes one up is beside that old time
until the next read, up to 15 minutes later. Otherwise a time much more than 15 minutes old
says that reads fail, as when `gh` is signed out or GitHub cannot be reached, or that one
has not ended: a state can then be as old as that time, and a session that watches a pull
request may not be told of a change.

If the app could not load its saved workspace, the command prints no document and exits
non-zero, saying that the workspace state is unavailable: an empty list would say that
there are no sessions.

Keys may be added later; none is removed or changes its meaning, so ignore the ones you do
not know. An app left running from before it learned `--json` prints the table instead, so
check that the output parses.

`list-hosts` prints one line for each host a session can run on: its id, whether it is this
Mac or reached over ssh, and its name. For a script, or a session that decides where to
start others, `list-hosts --json` prints the same hosts in the same order as one line of
JSON, `{"hosts":[…]}`, with the health the app holds of each and the sessions it carries:

```json
{"hosts":[{"health":{"cpuUsagePercent":41,"diskAvailableBytes":212300000000,"diskTotalBytes":994600000000,"level":"healthy","measuredAt":"2026-12-05T21:02:11.000Z","memoryUsagePercent":63,"reachable":true},"id":"local","loadAverage":[7.8740234375,6.44140625,5.98046875],"local":true,"name":"This Mac","parkedSessionCount":3,"sessionCount":14,"swapUsedBytes":18446811914},{"health":{"cpuUsagePercent":12,"diskAvailableBytes":55100000000,"diskTotalBytes":105000000000,"latencyMilliseconds":45,"level":"healthy","measuredAt":"2026-12-05T21:02:11.000Z","memoryUsagePercent":38,"reachable":true},"id":"build-host","local":false,"name":"Build","parkedSessionCount":0,"sessionCount":2}]}
```

| Key | Value | Absent when |
|---|---|---|
| `id` | The host's id, which `--host` takes and `list-status --json` prints as `host`: `local` is this Mac | never |
| `name` | Its name as the app shows it | never |
| `local` | Whether it is this Mac, the one the app runs on | never |
| `sessionCount` | How many sessions `list-status --json` prints this id as the `host` of, parked ones included | never |
| `parkedSessionCount` | How many of those it prints a `parked` key for, whatever its value | never |
| `health` | What the app last measured of the host, the keys below | the app holds no measurement of it |
| `health.measuredAt` | When the pass that measured it began, an ISO 8601 time in UTC | never |
| `health.reachable` | Whether the host answered; always `true` for this Mac | never |
| `health.level` | `healthy`, `warning` or `critical`: the color of the host's dot in the app's Host Health popover, whose pill shows the worst level of all hosts | never |
| `health.cpuUsagePercent` | The share of its processors in use, from 0 to 100: on this Mac and on a Linux host since the app's last reading of it, or since the host started when the app has no earlier reading to compare with, and on another Mac as `ps` reports it | it did not answer, or the number could not be read |
| `health.memoryUsagePercent` | The share of its memory in use, from 0 to 100 | the same |
| `health.diskAvailableBytes`, `health.diskTotalBytes` | The available bytes and the size of the volume of your home directory on this Mac, and of the directory an ssh login starts in on another host, in steps of 100 MB. On this Mac the available bytes include space the system can free on demand, so they can be more than `df` reports | the same |
| `health.latencyMilliseconds` | The round trip of one line over ssh, or the time the whole command took when that could not be timed, in steps of 5 ms | this Mac; it did not answer |
| `loadAverage` | This Mac's load averages over 1, 5 and 15 minutes, as the system reports them | another host; the number could not be read |
| `swapUsedBytes` | The swap this Mac uses, in bytes | the same |

The two counts are made when the document is asked for, from the `host` and the `parked`
that `list-status --json` prints for each session, so the two documents agree. A session
whose saved host matches none in the list keeps the id saved for it as its `host`. That is
no listed host's id, so the session is counted under no host, and the counts can add up to
fewer than there are sessions.

`health` is as old as its `measuredAt` says. The app measures every host in one pass, this
Mac at once and each other host by one command over ssh, about every 30 seconds, and
`measuredAt` is when the pass began: every host was asked at or after it. That is
normally well under a minute ago. It is longer when the app's timer is late, as after the
Mac slept, and the app does not expire a measurement: read the time and judge. A host has
no `health` until a pass that began with it in the list has ended. One that did not answer
has a `health` with `reachable` as `false`, `level` as `critical` and no number. The
thresholds behind `level` are the app's and may change.

`loadAverage` and `swapUsedBytes` are read at the moment of the answer, so `measuredAt`
dates only `health`. The app does not measure them on another host.

As with `list-status --json`: a key with no value is left out and none is `null`; keys may
be added later and none is removed or changes its meaning; if the app's saved workspace
state is unavailable, the command prints no document and exits non-zero, since its counts
could not be trusted; and an app from before it learned the flag prints the list instead.

The automation command `new-session` still creates a plain shell. To start Copilot
with a prompt from a script, use `new-copilot-session` (pass `--host <host>` to
override the project's default host):

```bash
copilot-projects new-copilot-session --project <id> \
  --request-id <uuid> --prompt-file prompt.md --title "Review owner/repo#123" \
  --host woodhaven
```

It launches Copilot with the file's contents (UTF-8, at most 8 KiB, not blank, and with
no control characters other than line breaks and tabs) as the starting
prompt, then prints the session id. With `--cwd DIR`, the session starts in that absolute
directory on its host; a local directory the app cannot enter exits 7, and the request id is
bound to it. Without `--cwd`, local sessions use `COPILOT_PROJECTS_DEFAULT_DIR`
from the app's environment, or `~/Repos` when unset; the path must expand to an
existing absolute directory. The app must inherit the variable at launch; an rc
export does not affect an already-running app or Finder/Dock launches. The request id
is the session id, so retries are idempotent while the app remembers the request
(about a week, and its 512 most recent requests): replaying the same id and prompt prints the existing session, a
different prompt or project exits 3 (conflict), and an id whose session has since
ended exits 4 (gone, not recreated). Exit 5 means
Copilot or persistence is temporarily unavailable; retry with the same id. Other
exits: 2 invalid arguments, 6 unknown project, 7 missing or invalid working directory, 1 anything else
(including an older app that does not support the command). Unknown flags are
rejected before anything is sent.

Without `--model`, the session starts as every new Copilot session does: on its project's
**Default Model** if one is set, otherwise on the default model and effort saved in the
Copilot CLI's settings; see
[Copilot CLI integration](docs/usage.md#copilot-cli-integration-automatic-status). To start
it on a model you choose, add `--model <id>`, and with it `--reasoning-effort <level>` and
`--context-tier default|long_context` if you want them:

```bash
copilot-projects new-copilot-session --project <id> --request-id <uuid> \
  --prompt-file prompt.md --model gpt-5.4 --reasoning-effort high --context-tier long_context
```

The app passes them to Copilot as its own `--model`, `--reasoning-effort` and `--context`
launch flags, on this Mac and on a remote host alike, and the request id is bound to
them too: replaying it with another model, effort or context size exits 3. The session
id is printed once the session is saved and its terminal has been asked to start Copilot
with those flags, not once Copilot has accepted them. Copilot checks them itself as it
starts. An effort or a context size it does not know stops it from starting (seen on
Copilot CLI 1.0.115): on this Mac the session's terminal shows its error and a shell. With a
model it does not offer, Copilot says so when it starts and does not run the session's prompt
(also seen on 1.0.115). To check, run `list-session-models`
(below) once the session has started: it prints the model Copilot is on, and keeps
exiting 8 for a session whose Copilot never started. A wrapper set through
`COPILOT_PROJECTS_REMOTE_WRAPPER` must pass its arguments on to Copilot. An app left
running from before it learned these flags ignores them and starts Copilot on its
default model, so restart the app after updating.

To put a saved prompt template before the prompt, add `--prompt-template <name>`. To start
Copilot in autopilot, add `--autopilot`:

```bash
copilot-projects new-copilot-session --project <id> --request-id <uuid> \
  --prompt-file goal.md --prompt-template Orchestrator --autopilot
```

Prompt templates are saved in the app: **Copilot Projects ▸ Prompt Templates** lists them,
opens one to change, rename or delete it, and adds one. There can be 12, each with a name of
at most 24 characters and a text. With `--prompt-template`, Copilot is started with the
template's text, a blank line and the prompt file's contents. The two share the 8 KiB a prompt
may have, so a template leaves the prompt less room. The session's starting prompt is the
file's contents alone; its conversation shows everything Copilot was sent. The name must match
a saved template exactly. With a name that matches none, or a prompt that does not fit after
the template, the command exits 2, says which, and starts nothing. The request id is bound to
the template's name, not to its text: a replay prints the session it made even if the template
has since been changed, renamed or deleted, and a replay that names another template exits 3.
A pull request URL in a template's text links every session started with it to that pull
request, so put such a URL in the prompt instead.

`--autopilot` passes Copilot its own `--autopilot` launch flag, on this Mac and on a remote
host alike, and the request id is bound to it too. Without it nothing is passed, and Copilot
starts in its own default mode. A resumed session is given no mode. Copilot CLI 1.0.117's
documentation says that a resumed session keeps the mode it had, that in autopilot a tool
request that would have asked for approval is denied, and that Copilot answers its own
questions there instead of waiting for you. So autopilot works unattended only under a
permission mode that already allows what the session needs; the app still never passes
`--allow-all`.

An app left running from before it learned `--prompt-template` and `--autopilot` ignores
them and starts Copilot with the prompt file alone, so restart the app after updating.

To resume a Copilot session that has ended, in a new tab, use `resume-copilot-session`:

```bash
copilot-projects resume-copilot-session --project <id> --request-id <uuid> \
  --copilot-session <copilot-session-id>
```

It opens a new tab in the project, on this Mac and in the folder the session worked in,
starts `copilot --resume` for that session there, and prints the tab's session id. The id
is printed once the tab is saved and its terminal has been asked to start Copilot, not
once Copilot has resumed the session. The new tab is selected only if the project had no
tabs, and it has no parent session; `set-parent-session` groups it. When a tab already has
the session, in this project or another, that tab's session id is printed and nothing is
opened.

An app left running from before it learned to leave the selection alone selects the new
tab, so restart the app after updating.

A Copilot session id is not a tab's session id. The tracker records it for a tab in
`~/.local/state/copilot-projects/sessions/<session id>.copilot-session`, and the file is
deleted when you exit Copilot in the tab or close the tab, so read it while Copilot is
still running there.

The request id makes retries idempotent while the app remembers the request (about a week,
and its 512 most recent requests): replaying it prints the same tab, another project or
Copilot session exits 3, and an id whose tab has since ended exits 4, so resuming the same
session again takes a new request id. Exit 4 also means the Copilot CLI on this Mac has no
record of the session, 7 that the folder it worked in is missing, and 10 that a running
Copilot has it open and no tab has it. Exit 5 means the app is quitting, could not start
Copilot, or could not save the session, and 8 that the app is busy; retry with the same
id. An exit 1 that reports a failed read or an empty response leaves the outcome unknown:
the tab may have opened. Run the command again with the same id, which prints that tab or
opens it. Other exits: 2 invalid arguments, 6 unknown project, 1 anything else. Unknown
flags are rejected before anything is sent.

To end a session from a script, use `close-session`:

```bash
copilot-projects close-session --session <id> --project <id>
```

It ends the session the same way **End Session** does, but without a confirmation
dialog. The session is always named explicitly; the calling terminal's session is
never implied. Because no one confirms the close, a session that has active or
pending work (running, waiting for input, background agents, or scheduled turns)
or is the selected tab of the selected project is left alone and the command
exits 8 (busy); retry later. A session whose line from `ask-user` still stands is left
alone as well (exit 8), since ending it would drop the line: when the line is answered or
no longer needed, take it back with `copilot-projects ask-user --clear --session <id>`, or
end the session in the app. A session those rules would end is first asked, as a
park asks it, whether its Copilot is idle. A shell Copilot started in the
background and is still waiting on counts as work; one it started detached does
not. The command waits for the answer, usually under a second and 20 at most, and
no answer counts as busy. Only a Copilot the app has seen running on this Mac,
whose tracker is taking the question, is asked: a session on a remote host, a
parked one, one without a Copilot, and one whose tracker is not offering the
question are judged by the rules alone. The command also exits 8 while a park is asking
the session's Copilot whether it is idle. `--project` refuses (exit 3) a session that has
since been moved to another project. Exit 4 means the session no longer exists, 5 means
the workspace state is unavailable (retry), 2 invalid arguments, and 1 anything
else.

To restart an idle session's Copilot from a script, use `restart-session`:

```bash
copilot-projects restart-session --session <id> --project <id>
```

It makes the request described under [Session restart](#session-restart) and
exits 0 once the session's tracker has been handed it; the session coming back
is what shows that it restarted. A session that is parked or not idle, or whose
tracker is not ready, is left alone and the command exits 8 (busy). The other
exit codes are those of `close-session`.

To reload an idle session's MCP servers from a script, use `reload-session-mcp`:

```bash
copilot-projects reload-session-mcp --session <id> --project <id>
```

It hands the session's tracker a request to queue Copilot's own `/mcp reload`,
under the idle rules and with the exit codes of `restart-session`, so a running
turn's MCP calls are never cut off. Copilot keeps running: the session's terminal
says when the servers have restarted. The app has no menu item for it.

To park a session from a script, and to start its Copilot again, use `park-session`
and `unpark-session`:

```bash
copilot-projects park-session --session <id> --project <id>
copilot-projects unpark-session --session <id> --project <id>
```

`park-session` parks the session as **Park All Idle Sessions…** would: under the rules
in [Park idle sessions](#park-idle-sessions), with **Park Idle Sessions** turned on, and
never the session on screen or one whose Copilot is running another session too. It
waits for the result, usually a few seconds and 40 at most. It exits 0 once Copilot has
quit, or 20 seconds after it was told to if it has not: the row then reads "Parking…"
until it does. It exits 0 at once for a session that was already parked, and 8 when the
session was left alone, with the reason the Mac gives on stderr.

`unpark-session` does what **Resume Session** does and waits until the session can take
a prompt, usually a few seconds and 110 at most. It exits 0 then, and at once for a
session that is not parked. It exits 8 while the session is still being parked, or when
Copilot is back but cannot take a prompt by then, and 1 when Copilot did not start
again; running it again tries again. The other exit codes of both commands are those of
`close-session`.

To send a prompt to a session's Copilot from a script, use `send-session-prompt`:

```bash
copilot-projects send-session-prompt --session <id> --prompt-file prompt.md
copilot-projects send-session-prompt --session <id> --steer --prompt "Rebase before you push"
```

Without `--steer` the prompt is queued, and Copilot takes it only once the session
is fully idle: no turn, background agent or background shell. `--steer` delivers it
as the composer's **Steer current task** does: into the turn that is running, or as
a new turn at once when none is. A session that is parked, restarting, waiting for
input or without a running Copilot refuses either kind, and a refused steer is never
queued instead: the command says why and exits non-zero (8 when busy). A parked
session exits 9 instead: run `unpark-session`, then send the prompt again. It exits 0
once the session's tracker has been handed the prompt. Replaying a `--request-id`
does not send twice while the app remembers the request (about a week); replaying it
with a different prompt, session or `--steer` exits 3.
An app left running from before it learned `--steer` ignores it and queues the
prompt, so restart the app after updating.

When the app cannot tell whether Copilot took the prompt, the command exits 1 and says
on stderr:

```text
copilot-projects: Could not confirm whether Copilot received the prompt. Inspect the terminal before trying again.
```

The prompt may have arrived. So may one whose command ended without the app's answer,
as when it gave up waiting for one. A script that then sends it as a new request, under
another `--request-id` or with none, sends it twice if it did. Run the same command
again with the same `--request-id` instead: for a request the app remembers, it sends
nothing more, and answers with what it can tell of that request by then. So a script
that may have to ask again gives every prompt a `--request-id` of its own. If the
answer is the same again, read the session before you send the prompt anew.

A prompt sent from inside a session's terminal reaches the other session under one
line that the app puts before it, which says who sent it and when:

```text
[from your parent, session 6F9619FF-8B86-D011-B42D-00C04FC964FF at 2026-03-01T14:05:09-08:00: Ship the importer - GitHub Copilot]
```

So write neither a sender nor a time into such a prompt. The id is the sender's
whole id, which a reply passes to `--session`. `your parent, ` or `your child, `
stands before `session` when the sender is the receiver's parent or its child, and
nothing otherwise. The time is the Mac's clock when the app hands the prompt to the
receiver's tracker, as local time with its offset from UTC. The title is the
sender's as `list-status` prints it, with control characters and line breaks made
spaces and each run of spaces one. A title of over 80 bytes is left out, not cut;
in a script of several bytes to the character that is fewer than 80 characters.
The line and the
prompt share the 8,192 bytes a prompt may have, and a prompt that leaves the line no
room is sent without it: with the app's own session ids the line has at most 175
bytes, so a prompt of up to 8,000 bytes always has room. Replaying a `--request-id`
adds no second line. An app left running from before it learned to write the line
sends the prompt without it, so restart the app after updating.

The sender is the session that `COPILOT_PROJECTS_SESSION` names, which the app sets
in each session's terminal. A session that sends itself a prompt is named as any
other sender, with no words before `session`. A prompt sent from outside any
session, or under a value the app has no session for, gets no line, and
`env -u COPILOT_PROJECTS_SESSION copilot-projects send-session-prompt …` sends one
without it from inside a session. The line is no proof of who sent a prompt: any
program can set that variable or write such a line itself, and a prompt without the
line is not thereby the user's own.

The line is part of the prompt's text. The transcript and the list of queued prompts
show it, **Take back** puts it in the composer with the prompt, and it begins a
session's starting prompt when the prompt is the session's first. A pull request URL
in the sender's title counts as one the prompt names.

To see the prompts a session's Copilot has not started yet, and to send one now or take
it back, use `queued-prompts`:

```bash
copilot-projects queued-prompts --session <id>                          # the pending prompts, as JSON
copilot-projects queued-prompts --session <id> --send-now <messageId>
copilot-projects queued-prompts --session <id> --remove <messageId>
```

The list is `[{"messageId": …, "text": …, "mode": …}]`, and only an entry whose `mode`
is `enqueue` can be named. `--send-now` delivers the prompt as a steer is delivered: into
the turn that is running, where Copilot stops waiting on a shell command to take it and
the command carries on in the background, or as a new turn at once when none is running.
That starts a prompt that is queued behind a background shell. `--remove` takes the prompt
back before Copilot starts it. Both wait for Copilot's answer and exit 0 only when it did
as asked. If Copilot had already started the prompt, or it was already taken back, they
print "That prompt is no longer queued." and exit 1. `--send-now` is refused while Copilot
waits on a question, as a send is. A refusal that never reached Copilot, such as that one
or a tracker that is not ready, exits 8: try again. A parked session exits 9: nothing is
queued in it.

The list is what the session's tracker last read from Copilot's queue. For a moment after
the tracker starts or the conversation changes, or while it cannot read the queue, the list
can be empty or out of date.

While that list holds a prompt whose `mode` is `enqueue`, the session's row in the sidebar
says how many it holds on a line under the session's name, `3 queued`, and the line goes
when it holds none. A steer that Copilot has not yet put into the running turn (`immediate`)
is not counted, so the row's number can be less than `queuedPromptCount` of
`list-status --json`, which counts both. VoiceOver says the number with the session's
status. A child session's line is on the child's own row, so it does not show while that
row is hidden under a collapsed parent.

Three limits. `text` is cut at 8,192 characters, so a longer prompt typed in the terminal is
listed, and comes back to the message field, without its end. A prompt's attachments are
not listed and do not come back: attach them again. A prompt sent to Copilot as part of a
batch can't be sent now or taken back on its own: Copilot would act on the whole batch, so
the action is refused. Both requests are experimental in
Copilot's SDK and were run on Copilot CLI 1.0.113; a Copilot without them refuses the
first attempt, and its tracker stops offering that action.

To ask a session's Copilot a question without giving it a prompt, use `ask-session`:

```bash
copilot-projects ask-session --session <id> --question "What do you need from me?"
```

Copilot answers from the session's conversation, and the conversation stays as it was: the
question and the answer are not added to it, no turn is started and nothing is queued. The
answer is printed on standard output, and nothing else is. Copilot answers while the session
is idle, while a turn is running and while it waits on a question or a form. It answers
without tools, from what the conversation holds: a tool call that is still running is left
out, so in the middle of a turn it may not know what that turn is doing.

**What a question costs.** Each one has Copilot read the session's whole conversation again,
uncached, on the session's model, and the session's own usage count does not show it. The
longer the conversation, the more a question costs and the longer it takes.

The command waits for the answer. Copilot is given 120 seconds: a long session answers
slowly, and a question that times out still costs. For as long as a question is being
answered, the app does not restart or park that session's Copilot or reload its MCP
servers, and its tracker does not reload. That lasts as long as Copilot's own call does,
which can be longer than the 120 seconds.

One question at a time is answered for a session. A second is refused until the first has
been answered or its 120 seconds are over (exit 8). A question asked after that ends a call
that is still running. Copilot itself keeps one side question going and ends the one before
it, whichever way each was asked. A `/ask` typed in the session's terminal ends a question
asked here, which then exits 1 and says that Copilot gave no answer or a newer question
replaced it. A question asked here ends one that the terminal is still answering, and that
`/ask` box then says its query failed. While such a box stays open, Copilot's terminal (seen
in 1.0.121) keeps the answer to the question asked here as the answer to the box's
own question, and `/ask` typed alone shows it. A box that already shows its answer is left
as it is.

A question that the session's tracker has not taken up within 15 seconds is taken back (exit
1), and so is one whose wait ends without the tracker's last word. Left where it was, it would
be asked whenever a tracker found it, with nobody waiting for the answer, and until then the
next question would be refused.

A session on another host is asked the same way. Its tracker runs on that host, and the
question and the answer travel with what mirrors that session's files to and from this Mac.
Where that does not carry side questions the question stays on this Mac, and is taken back
after those 15 seconds. Taking a question back removes this Mac's copy: one that had already
reached the host is not recalled, and its tracker there may still ask it and file the answer.
The answer can reach this Mac after the word that Copilot has answered, so for such a session
the command looks for it again every half second, for up to 2.5 seconds, before it says that
the answer could not be confirmed. The answer may still arrive in the session's answer file a
moment later, where it can be read, so a caller need not pay for the same question twice. The
answer file is on that host too.

The command exits 0 with the answer. Otherwise it says why, and prints nothing on standard
output:

| Exit | When |
| --- | --- |
| 1 | Copilot did not answer: it gave no answer or a newer question replaced this one (one message for both), no answer came in 120 seconds, the answer could not be confirmed, the session's tracker refused the question or did not take it up in 15 seconds, or its Copilot turned out not to offer side questions (the next question exits 7, or 8 while the app does not find the session idle) |
| 2 | The question is empty, or longer than 8,192 bytes |
| 7 | The session's Copilot started before side questions were available (run `/restart` in it), or its version does not offer them (update it). Or the session runs on another host and its tracker there does not offer them: update the tracker on that host, then run `/restart` in the session |
| 8 | Another side question to the session is within its 120 seconds, or its tracker is not ready: try again (a Copilot that takes no requests from the app at all gets this answer every time). Or the app does not find the session idle and its tracker does not offer side questions, as after an update until the session is next idle, when its tracker reloads by itself: ask again then, and do not restart it |
| 9 | The session is parked. It stays parked: run `unpark-session` first |

Exits 3, 4 and 5 are those of `close-session`.

The session's tracker files its last answer in
`~/.local/state/copilot-projects/sessions/<session>.side-answer.json`: the request's id, the
conversation it was asked in (`copilotSessionId`), the question, the answer, and when it
was asked. The command prints an answer only when the file names its own request. The file
is replaced by the session's next answer and removed when the session is ended. Nothing
else removes it: it is still there after `/clear`, `/new` or a restart, so read it as the
session's answer only while the conversation it names is the one the session is in, as
`/ask` on its own in the composer does.

The request is experimental in Copilot's SDK and was run on Copilot CLI 1.0.121; a Copilot
without it refuses the first question, and its tracker stops offering it.

To see the questions a session's Copilot waits on, and to answer a form among them, use
`questions` and `answer-question`:

```bash
copilot-projects questions --session <id>                     # --request-id <requestId> lists that one
copilot-projects answer-question --session <id> --request-id <requestId> --values-file values.json
copilot-projects answer-question --session <id> --request-id <requestId> --decline
```

`questions` prints `{"questions": […], "forms": […], "answersChildQuestions": true}`: the
first two as the session's tracker lists them, and `answersChildQuestions` is false for a
session that was told not to answer the questions of its child sessions, as described below.
With `--request-id` it prints the two lists and nothing else:
they hold only the entry of that id, and are empty for an id that
the session does not list. A form has `requestId` and `message`, and a `schema` when it
takes values: answer it with `--values-file` and a file that holds a JSON object with a
value for each required property of the schema, and for any other property you answer, or
`--decline` it. The command answers only a form that a parent session can be told of, as
described below: a question that Copilot asks with its question tool and that the session's
question card shows as a form. Every other entry is answered in the session, and the command
refuses its id. A question has `requestId`, `question`, `choices` and `allowFreeform`:
Copilot asks one with choices or for a typed answer, as it can for a consent of its own. A
form whose `mode` is `terminal` or `terminal-default` is a question Copilot handles in its
terminal, where an answer counts as yours. A `message` or `question` longer than 16,384
bytes is listed with the end of it, under a first line that says its start is left out.
A permission request is not answered this way.

An answer goes through the app's checks for an answer, which every answer to the session
passes, and the command waits for Copilot to take it. The question card has one rule of its
own that the command does not apply: a values file may name a value twice in a multiple
choice. `answer-question` exits 0 when Copilot took the answer, and 4 when the session
listed no open question of that id when the command looked. It exits 2 for a question that
is answered in the session, and when the values file holds no JSON object. A request to the
app can be up to 64 KiB: for a values file that makes it larger the command sends nothing,
names the file's size, and exits 2. It exits 1, with a message, when the answer does not
fit the question, when another answer is on its way or got there first, when Copilot refused
it, and when the outcome is unknown. Both commands exit 9 for a parked session. They exit 8
when the session's tracker is not ready: try again. Their other exit codes are those of
`close-session`.

While a session waits on a question or a form, its row in the sidebar says how long the
oldest of them has been open, at the right end of the line that holds its name: `45m`, and
after the first hour in whole hours, `3h` or `27h`; under a minute it counts seconds. The name gives the age its room, so a
long name wraps or is cut a little sooner. The question's card in the transcript says
`Asked 3h ago`, and VoiceOver says the age with the row's state, `Waiting for input 3h`. The
time is the one Copilot's event carries, which `list-status --json` prints as
`oldestQuestionAt`. A permission request carries no time, so a session that waits on one
alone shows no age. A question stamped ahead of this Mac's clock shows no age until the
clock passes it. The age is on the row whoever is to answer: it stays while the session's
parent has the question.

A session is told of the questions its child sessions ask, to answer them, unless you turn
that off for it:

```bash
copilot-projects answer-child-questions --session <parent-id> --off    # without --off: on again
```

Unless it is off, the parent is told of each question a child's Copilot asks: it is sent a
steer that says which child asks and waits, and holds the `questions` command that reads
that question alone, by its request id, and the `answer-question` command for it. The steer
holds no text of the question, so that text reaches the parent's Copilot as a command's
output and not as a message of yours. It says that only that request is the parent's to
answer, and that the session's other questions stay with you. A parent is told only
of a form that the session's question card shows as a form: not of a form the card cannot
show, a question that opens a link, a permission request, or an entry of the `questions`
array. Of the forms, it is told only of one that names a tool call and no source (it has a
non-empty `toolCallId` and no `elicitationSource`), as a question that Copilot asks with its
question tool does. A form that a tool such as an MCP server asks for names that tool as its
source, and a form that an extension asks for, or a consent that Copilot asks as a form, names
no tool call: those are requests to you, and `answer-question` refuses them. An extension's
form whose request names a tool call itself is not told apart from Copilot's question.

The child goes on waiting until someone answers, and the first answer wins, yours or the
parent's. It shows as waiting and counts as a session that waits, and its question card stays
yours to answer. But while the parent has all that the child waits on, the child does not
notify you and gets no unread mark. The parent has a question once the app has handed the
prompt for it to the parent's tracker, or while the question waits behind another prompt to
that parent. It has it until its turn ends: the turn the prompt joined, or the turn the
prompt started in an idle parent. A parent that goes from that turn straight into its next
request, with no idle reading between them, has the question until it is idle.
The child notifies you, as it does with the setting off,
when a question is open and the parent no longer has it: the parent's turn ended, its tracker
refused the prompt or does not know what became of it, its Copilot exited or its tracker is
gone, it was parked or closed, it no longer answers its children's questions, or it is no
longer the child's parent. While that notification stands the question is yours: what the
parent does brings no second one, though the parent can still answer first. A child that also
waits on something a parent is not told of notifies you as it does with the setting off, and
a permission request that joins a question the parent has notifies as a permission request.
A child that is waiting on you for a permission request when its parent stops having the
question notifies you of the question then. A child that had already notified you of another
of its questions, which is still open, notifies you of this one once that other question is
answered, if this one is still open and the parent does not have it then. A parent that is in
a later turn by then has the question again, and the child notifies you when that turn ends.
The app cannot tell that the other question is answered when its tracker lists it under no
request id the app can follow: that notification stands until the child's turn ends, and this
one is not posted. Questions that the parent stops having at the same time get one
notification between them. A notification names the child's oldest open question, whoever has
it, one that Copilot asks with choices or for a typed answer before any form.
While the app has no reading of the parent's tracker, nothing changes, also for a child whose
own wait was interrupted and resumes with the same question. An app that starts again
notifies of nothing at its first reading. At the next it notifies of a question that
its first reading took for the parent's and whose parent no longer has it, which can repeat,
once for each start of the app, a notification from before it quit.

A conversation of the parent is told of a question once, for as long as the app remembers
the prompt (about a week): a parent that starts a new conversation, or whose Copilot is
started again, is told again of the questions that are still open. A parent that the app
sees cannot take a prompt at that moment is tried again while the question is open. A parent
whose tracker never offers a send, such as one whose Copilot is on a remote runtime, is
never told: its children's questions stay with you. A prompt the app has handed to the
parent's tracker is not sent again in that conversation, also when the tracker then refuses
it. A parked parent is not woken, and is sent nothing while it is parked. Only off is saved
with the parent session. A session that an earlier version turned on and then off has nothing
saved, so it is told again: turn it off once more. When the workspace cannot be saved,
`answer-child-questions` exits 5 and leaves the setting as it was.

To see the models a session's Copilot can use, and to switch it to one, use
`list-session-models` and `set-session-model`:

```bash
copilot-projects list-session-models --session <id>
copilot-projects set-session-model --session <id> --model gpt-5.4 \
  --reasoning-effort high --context-tier long_context
```

`list-session-models` prints what the Mac's model picker shows for the session, as one
JSON object on one line (wrapped here):

```json
{"availableModels":[{"category":"powerful","defaultReasoningEffort":"medium","id":"gpt-5.4",
                     "longContextAvailable":true,"name":"GPT-5.4",
                     "supportedReasoningEfforts":["low","medium","high"]}],
 "currentModel":{"contextTier":"default","name":"gpt-5.4","reasoningEffort":"medium"}}
```

`currentModel` is the model Copilot is on, under the id Copilot reports, with its
reasoning effort and context size when Copilot reports them. It is left out until Copilot
has reported a model. Each entry of `availableModels` is a model the session can switch
to: `id` is what `--model` takes, `supportedReasoningEfforts` are the values
`--reasoning-effort` takes for that model (left out for a model that has none),
`longContextAvailable` says whether `--context-tier long_context` is offered, and a model
with `"disabled": true` cannot be chosen. The list is what the session's tracker last
read from Copilot.

`set-session-model` makes the switch the model picker makes and waits for Copilot's
answer, 20 seconds at most. Without `--reasoning-effort` Copilot keeps the session's
effort, and without `--context-tier` it uses the model's normal context size. The session
is always named; the calling terminal's session is never implied. It exits 0 once Copilot
has switched, 7 for a model, effort or context size the session does not offer, and 8
when the session's tracker is not ready or did not take the request: try again.

It exits 1 when Copilot refused the switch and when the outcome is unknown, and says
which on stderr. While a turn is running (a session that is working, one waiting on a
question, a session switching its own model) Copilot puts the switch off until the turn
ends, and a switch that was put off cannot be confirmed, so the command reports the
outcome as unknown although the model normally changes when the turn ends. After an exit 1, run
`list-session-models` to see the session's model before trying again; do not repeat the
switch blindly.

`list-session-models` exits 8 until the session's Copilot has reported its models. Both
commands exit 9 for a parked session and leave it parked: run `unpark-session` first.
Their other exit codes are those of `close-session`.

Commands inside an app-managed terminal automatically target its current
project and session. Hooks for other tools can post a notification:

```bash
copilot-projects notify "Build finished"
```

For SSH reattachment:

```bash
ssh you@mac
copilot-projects ls
copilot-projects attach <id-or-prefix>
```

Use `Ctrl-\` to detach without ending the session.

### Coordinating parallel sessions from Copilot CLI

The bundled [`coordinate-copilot-sessions`](.github/skills/coordinate-copilot-sessions)
skill teaches Copilot CLI to stagger-launch child sessions (`--parent-session`),
queue or steer prompts to them over the control socket (`send-session-prompt`), or
spin off a tangent into a standalone tab (`--no-parent`). Symlink it into
`~/.copilot/skills/` to make it available in every repository:

```bash
mkdir -p ~/.copilot/skills
ln -s "$(pwd)/.github/skills/coordinate-copilot-sessions" ~/.copilot/skills/coordinate-copilot-sessions
```

## Studio Console visual system

Studio Console frames the native terminal workspace with adaptive graphite/satin
surfaces, steel session selection, and readable system type. The Two-Level Browser
replaces horizontal tabs with Projects | Sessions | Terminal, preserving native
controls, keyboard shortcuts, drag/drop, and ending safeguards. The project column
can collapse without recreating the terminal; session details stay secondary. The source-grounded
[design record](DESIGN.md) and [token sidecar](.impeccable/design.json) accompany
the [product context](PRODUCT.md). Appearance follows macOS rather than a separate
theme picker.

## Build and contribute

Requires Xcode 26 or later and macOS 26 or later. The test suite is run on macOS 27;
one transcript test is known to fail on macOS 26.

```bash
git clone https://github.com/sirfergy/copilot-projects.git
cd copilot-projects
./scripts/build-app.sh --launch
```

The app uses [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) for terminal
rendering, with Metal and a CoreGraphics fallback. Local builds use an available
Developer ID identity, falling back to ad-hoc signing. Ad-hoc builds do not
preserve the signing identity of a published release.

```bash
swift test --package-path Packages/SessionDomain
./scripts/check-tracker.sh
python3 scripts/test-release.py
swift test
swift test -c release --filter SessionCloseIntegrationTests
```

The session-close integration covers the Command-W action with real terminal
processes and asynchronous cleanup. It runs against the optimized build, since
the sleep-specialization crash depends on the optimized binary's linked modules.

See the [usage and development guide](docs/usage.md) for hook behavior, tracker
upgrades, troubleshooting, rendering, and release instructions.

## Storage

Workspace state and session artifacts live under
`~/.local/state/copilot-projects/`. The local control socket is restricted to the
current user. Review terminal contents, transcripts, notifications, and screenshots
before sharing them; they can contain the work you are doing.

## License

[MIT](LICENSE). The bundled `dtach` helper is licensed under GPLv2; its source is
included in [`vendor/dtach`](vendor/dtach).
