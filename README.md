<p align="center"><img src="docs/logo.png" width="128" alt="T3 Notch icon"></p>

<h1 align="center">T3 Notch</h1>

A Dynamic-Island-style prompt bar for [T3 Code](https://github.com/pingdotgg/t3code). Press **⌥Space** in
any app and an island grows out of your MacBook's notch. Type a prompt, clip parts of your screen, and send
it to a T3 chat without leaving what you're doing. The agent's reply streams into the island, and a small dot
beside the notch shows the chat's status.

It is a small native Swift app (SwiftUI and AppKit, no dependencies) that talks to the T3 Code desktop app
running on the same Mac.

![T3 Notch demo: open the island, pick a chat, send, clip the screen, and answer an approval](docs/demo.gif)

The keys being pressed show in the bottom-right corner. [Watch the full-quality video](docs/demo.mp4).

## Features

- **Prompt from anywhere.** ⌥Space opens the island over any app, fullscreen ones included. The input appears
  when you start typing. After you send, the island stays open on the chat; Esc or a click elsewhere closes it.
- **Live replies.** While the agent works, the island shows its thinking (or, with **While an agent works**
  set to Step in settings, its current step: `$ swift test`, `Editing Store.swift`). Then the reply streams in, sliding the old one out as it blurs in.
  Images the agent puts in its reply (screenshots, charts) show in place; click one to open it.
- **Steer or queue.** ⏎ steers the turn that is running; ⌘⏎ queues your message after it. A setting swaps the two.
- **Pick the chat.** ⌘K opens a list that mirrors T3's sidebar: pinned, then active, then the rest, with
  project, status, time, branch and provider. With no chat picked, the island opens on this list. Type a
  project's name and the list also offers a new chat in that project, marked with a plus, after the chats: a
  message sent there starts the chat in T3 with it as the first message, and the island goes to that chat.
  ⌘N (alone or in the list) shows only the projects, on every machine, as T3's ⌘N does.
- **Comment on anything.** Hold ⌃⌥ in any app and the element under the pointer lights up (scroll to grow or
  shrink it, or drag a rectangle). Click it, type a comment, and ⏎ puts the picture of it with your comment in
  the island, ready to send to the chat; ⌘⏎ sends it to the chat at once. The island does not have to be open.
  Tap ⌃⌥ (or press ⌘P in the island) and select mode stays on with your hands free: ⎋, a second tap or a
  finished comment ends it. Settings → Select sets the keys to hold, freezes the screen while you pick, skips
  the comment, or swaps what ⏎ and ⌘⏎ do.
- **Answer approvals.** When the agent asks for permission or has a question, the island opens with the
  request. ⏎ accepts, ⌘⏎ accepts for the session, ⌘⌫ declines. ⎋ only closes the island, and ⏎ accepts
  only when the message field is empty and the request has been in view for a moment. A request in another
  chat opens that chat when the island is closed and holds no draft; else the dot shows it.
- **Answer questions.** A question card shows one question at a time, with its place (2/3) and a way back,
  as T3 does. The keys alone do it: ↓ and ↑ (or ⌃J ⌃N and ⌃K ⌃P) move between the options, Space picks
  one, Tab goes to the answer field and on to the next question, ⇧Tab goes back. A letter goes into the
  answer field. ⏎ goes to the next question once this one has an answer, and sends on the last one. Picking
  the answer to a single choice goes on by itself. A long question scrolls inside the card. Answers you have
  not sent stay, also after a restart.
- **Mention anything, as in T3.** Type `@` for a file, a project, a chat, a machine or a model, `$` for a
  skill, `#` for a pull request of the chat's repository, and `/` for T3's own commands, the agent's
  commands (at the start of the message) and its skills (while T3's "Show skills in the slash menu" is on).
  `/model` switches the chat's model, `/clear` makes the next message start a fresh session, and `/side` or
  `/btw` asks in a new side chat, as in T3; a short notice says what happened. A list opens beside the caret and
  filters as you type. ↓ ↑ (or ⌃J ⌃K, ⌃N ⌃P) move, ⏎ or Tab takes the item, ⎋ closes only the list. The item
  becomes a chip that ⌫ deletes as one unit. The message carries T3's own text for each reference, and a chat
  or a machine also goes as T3's context record, so the agent sees what T3 would send. The list shows the
  destination chat's own files, skills and commands, and changes when you pick another chat. For a new chat
  in a project, it shows that project's files and the skills and commands of its default model's provider. Chips stay in
  the saved draft and in the draft shared with T3. An older `@path` mention shows as a file chip, as in T3.
- **Nothing is lost.** Each chat keeps its own draft and selections, also after a restart. A click outside the
  island or a switch to another app closes it and keeps the draft; the pin in the header keeps it open. A
  paperclip beside the dot shows that selections wait in the island. A message that could not be sent comes
  back with Retry.
- **Hand off to T3.** ⌘O opens the chat in T3 and carries your draft text and clips into T3's chat box.
- **Status dot.** While the island is hidden, the notch grows a small black ear on its right that holds a dot
  with the chat's state. It hides while an app is fullscreen.

<table>
  <tr>
    <td><img src="docs/screenshots/island.png" alt="The island open on a chat, showing its latest reply"></td>
    <td><img src="docs/screenshots/chats.png" alt="The ⌘K chat list, mirroring T3's sidebar"></td>
  </tr>
  <tr>
    <td align="center">The island on a chat</td>
    <td align="center">⌘K: pick the chat</td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/typing.png" alt="Typing a prompt; the input appears as you type"></td>
    <td><img src="docs/screenshots/reply.png" alt="A finished reply popping up from the notch"></td>
  </tr>
  <tr>
    <td align="center">The input appears as you type</td>
    <td align="center">A finished reply pops up</td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/clip.png" alt="Clipping: a code function highlighted on the frozen screen"></td>
    <td><img src="docs/screenshots/approval.png" alt="An approval request with Decline, For session and Accept"></td>
  </tr>
  <tr>
    <td align="center">Select mode: pick an element of the screen</td>
    <td align="center">Answer approvals in place</td>
  </tr>
</table>

![Status dot states](docs/status-dot.png)

## Requirements

- macOS 26 or later, on an Apple silicon Mac. A notch is optional: without one, the island grows from a
  drawn notch at the top of the screen.
- The [T3 Code](https://github.com/pingdotgg/t3code) desktop app, running on the same Mac.

## Install

Download `T3-Notch-<version>.zip` from the [latest release](https://github.com/lille-morille/t3-notch/releases/latest),
unzip it, and move **T3 Notch.app** to Applications. It is signed and notarized, so it opens without warnings.
Then turn on **Launch at login** in settings (right-click the status dot).

**Updates.** T3 Notch checks for new releases. When one is out, a green ↓ button appears in the island, left of
the – button (and in settings). One click downloads it, checks that it is notarized and from
the same developer, replaces the app and relaunches.

### With an agent

Paste this into Claude Code, Codex, T3 Code or another coding agent on the Mac you want it on:

```text
Install T3 Notch, a macOS notch overlay for T3 Code, from https://github.com/lille-morille/t3-notch.

1. Check the requirements: macOS 26 or later (`sw_vers -productVersion`) and the T3 Code desktop
   app installed and running (`~/.t3/userdata/server-runtime.json` exists). Stop and tell me if
   either is missing.
2. Download the .zip asset of the latest release
   (https://api.github.com/repos/lille-morille/t3-notch/releases/latest lists it), unzip it with
   `ditto -x -k`, move "T3 Notch.app" to /Applications (or ~/Applications), and open it.
3. Confirm it runs (`pgrep -x T3Notch`); right-clicking the status dot beside the notch opens
   settings, which should say "Connected".
4. Tell me how to use it: ⌥Space opens the island; ⌘K picks the chat; holding ⌃⌥ (or ⌘P in the
   island) selects something on screen and asks once for Screen Recording and Accessibility (the island shows a button that opens the right
   System Settings page); right-click the dot (or ⌘, in the island) for settings, including
   "Launch at login"; updates show as a
   green button in the island.

If there is no release yet, build from source instead: clone the repo to ~/code/t3-notch and run
`make install` there (needs Xcode 26 / Swift 6.2). Do not change the code; if anything fails, show
me the error.
```

### From source

Needs Xcode 26 or its command line tools (Swift 6.2).

```sh
git clone https://github.com/lille-morille/t3-notch.git ~/code/t3-notch
cd ~/code/t3-notch
make install   # builds, signs, copies to ~/Applications and starts it
```

A source build is **T3 Notch Dev** (bundle id `dev.t3notch.app.dev`). It has its own permissions,
settings and logs (`~/Library/Logs/T3Notch-Dev`), and it never updates itself. It and the release never run
together: the copy that starts last quits the other.

**Signing.** `make app` signs with the first *Apple Development* certificate in your keychain, else with
"T3 Notch Dev Signing", a self-signed certificate that `scripts/make-dev-signing-cert.sh` makes once. Either
way macOS keeps the Screen Recording and Accessibility permissions across rebuilds. Without one it signs ad hoc,
which works, but each rebuild asks for those permissions again. Choose an identity with
`make SIGN_ID=<hash> install`.

Releases are built by CI; see [RELEASING.md](RELEASING.md).

## Keys

| Key | Action |
| --- | --- |
| ⌥Space | Show or hide the island (rebind in settings) |
| ⏎ | Send, steering the running turn (or queue after it, if set so in settings). Accepts a pending approval when the input is empty. On a question: the next question, or send the answers on the last |
| ⌘⏎ | Send the other way: queue after the running turn (or steer). Accepts an approval for the session when one is showing, or sends a question's answers |
| ↓ ↑, ⌃J ⌃K | On a question: move between its options |
| `@` `$` `/` `#` | Open the mention list: files, projects, chats, machines and models; skills; commands; pull requests |
| ↓ ↑, ⌃J ⌃K, ⌃N ⌃P | In the mention list: move. ⏎ or Tab takes the item, ⎋ closes only the list |
| ⌫ after a chip | Delete the whole reference |
| Space | On a question: pick the highlighted option |
| Tab, ⇧Tab | On a question: the answer field, the next question, back |
| ⎋ | Back one step, then close. It never declines |
| ⌘⌫ | Decline a pending approval |
| ⌘W | Close the island |
| Page Up / Page Down | Scroll the reply |
| ⌘K | Pick the chat (rebind in settings) |
| ⌘N | A new chat: pick its project, as in T3. The likeliest project is first (from the window in front, the draft, your routing rules and the chat in view), so ⏎ alone starts there. Also from the chat list; ⎋ or ⌫ goes back to it |
| ⌘⏎ in the chat list | Move the whole draft (text and selections) to the highlighted chat, after what waits there. A right-click on a row does the same |
| ⌘Z after a move | Send the draft (or a routed selection) back to the chat it came from. Also the arrow beside the chat's name |
| ⌘P | Select mode, as a tap of ⌃⌥ starts it |
| Hold ⌃⌥ | Select mode, from any app: point, click, comment, ⏎ (other keys or off in Settings → Select) |
| ⌘O | Open the chat in T3, taking the draft and clips along (rebind in settings) |
| ⌘. | Stop the running agent |
| ⌃J ⌃N / ⌃K ⌃P | Down / up in the chat list. With an empty message field: scroll the reply |
| ⌘V | Paste. A copied picture becomes a selection (you can also drop a picture on the field) |
| ⌥⇧Space | Hide or show the status dot, from any app (rebind in settings) |
| ⌘, | Open settings (also: right-click the status dot) |

### Select mode

Hold **⌃⌥** in any app (Settings → Select can set two or more other keys of ⌃⌥⇧⌘). A tap of the keys, or ⌘P
in the island, keeps it on until ⎋. The element under the pointer gets an outline that follows the pointer. The app keeps
the keyboard and nothing is sent. Let go, and the outline goes away.

| While you hold ⌃⌥ | |
| --- | --- |
| Scroll | Grow the selection out to its parent, or shrink it back |
| Click | Keep the selection and open a comment field beside it |
| Drag | Select a rectangle, then comment on it |

After the click you can let go of the keys. The screen dims, and the comment field has the keyboard.

| In the comment field | |
| --- | --- |
| ⏎ | Put the selection and its comment in the island |
| ⌘⏎ | Send the selection and its comment to the chat now, as its own message |
| ⇧⏎ | New line |
| ⎋ | Back one step: to pointing if you still hold ⌃⌥, else out |
| ⌃K ⌃P / ⌃J ⌃N | Select the parent / the child |
| ⌃H / ⌃L | Select the previous / the next sibling |
| ⇥ / ⇧⇥ | Pick the next / the previous chat |
| ⌘K, or a click on the chat's name | The chat list, under the card: search, ⌃J ⌃K or arrows, ⏎ picks, ⎋ back to the comment |
| Click, drag, ⌃⌥ scroll | Select something else. The comment stays |

Settings → Select changes this: **Freeze the screen** makes the screen a still picture while you pick, **Ask
for a comment** off makes the click the whole pick, and **A pick goes to** Chat swaps ⏎ and ⌘⏎.

The selection flies into the island, which opens on the chat you last opened in T3 or picked in the island;
its name is under the field. With **Route picks to their chat** on (Settings → Routing), a decision model can
send it to another chat (see *Routing* below). There it is a chip. Select more, write a message, and ⏎ sends all of it. Each
selection keeps its own comment: click a chip to read or change it, and click its ✕ to remove the selection.

Sent to the chat now (⌘⏎, or ⏎ when the keys are swapped), the selection does not open the island. Once T3
has the message, the notch widens for about 2 s with the selection's picture and the chat it went to (in the
accent colour when routing chose it). If the send fails, the island opens with the error, and the selection
and comment wait in its draft. An island that was open stays open.

The agent gets one picture per selection (the selection with what is around it), the app, the element and
its text, and your comment. In a browser with the extension it also gets the page element: its selector,
its HTML, the styles that decide its look and, on a development build, its components with file and line.
T3 shows these as chips, not as text. Text you selected in the app is the selection while the pointer is
on it.

Select mode shows after the keys are down for 0.15 s with nothing else pressed, so an app's own ⌃⌥ shortcut
still works. It is off while VoiceOver runs and while a password field has the keyboard. It needs
**Accessibility** and **Screen Recording**; when one is missing, the island shows a button that opens the exact
System Settings list, so only the toggle is left.

### Status dot

| Dot | Meaning |
| --- | --- |
| Grey | Idle, no chat picked, or T3 not running |
| Dark green | The agent is working |
| Orange ! | It needs you: an approval, a question, or a protocol break |
| Red ✕ | The last run failed |
| Blue ✓ | A reply you haven't opened yet |

When two or more chats wait for you, a small number beside the dot says how many. When a chat finishes, the
ear shows its title for a few seconds; click the title to open that chat. Turn the titles off with **Show
finished chats** in settings.

Click the dot to open the island. It hides while an app is fullscreen, and ⌥⇧Space (or the **Status dot**
switch in settings) hides it until you show it again.

### Settings

Right-click (or ⌃-click) the status dot, press ⌘, in the island, or click the gear in the island's header.
Settings open in their own window, and the island folds away. Tabs along the top (⌘1 to ⌘7), the settings on
the left, and on the right what the setting under the pointer does. Esc or ⌘W closes it.

- **General**: launch at login, open on hover, the status dot, finished chats and the dot's shortcut, the welcome tour, and the
  command line tool (`t3notch`, see "For agents").
- **Island**: its shortcut, open when a chat finishes, steer or queue on ⏎, share the draft with T3, and
  thinking or step while an agent works.
- **Select**: hold to select and the keys to hold, freeze the screen, ask for a comment, where a pick goes,
  the permissions and the browser extension.
- **Routing**: **Route picks to their chat** (off by default). When it is on: the **API key** (paste it and
  press ⏎; it goes to the Keychain, and the line under it says if the provider takes it), the **Endpoint** and
  the **Model** (⏎ saves, empty means the default), and your rules. A line under them says what the model
  reads; it is not a switch.
- **Shortcuts**: click a shortcut, then press new keys (⎋ cancels). The dot and Open in T3 can be unbound.
- **Connection**: T3 Code, linked environments, a new token and the logs. **About**: updates and quit.

## Routing

With **Route picks to their chat** on (Settings → Routing) and a key saved, select mode asks a decision
model which chat a selection belongs to. The default is OpenRouter's Decisions endpoint (`https://openrouter.ai/api/alpha/decisions`) with
`google/gemini-decision-1`. You can set another endpoint of the same shape and another model.

- The first call goes at the click or at the end of the drag, before you type: its answer is the anchor.
  ⏎ sends to the chat the card shows at that moment. It waits only for the anchor when that is not back
  yet (a click with no card), at most 1.5 s, and never for an answer to your comment. A pick sent to the
  chat now (⌘⏎) goes to the chat routing names, too.
- **While you type, the card stays.** Your comment changes the chat only when it says so, or when the model
  is clearly surer with it:
  - Words count at once after a pause (0.45 s): "new chat", "in a new thread" or "start a new chat for
    this" (and "ny tråd"), a chat by its title near "chat" or "thread" ("the release notes thread"), a
    project by its name ("in meld", "the notch app"), and "this chat". A project goes to its most recent
    chat, or to a new chat there when it has none. Delete the words and the card goes back. "Start a new
    thread on fable that…" in a longer comment is a task for the agent, not a route.
  - With no such words, the model reads the comment after a pause, from four words on. Its answer changes
    the chat once at most, and needs more than the anchor needed to move: at least 0.95 for its chat when
    the anchor had no other chat (or suggested that same chat), rising in a straight line to 1 as the
    anchor was surer of another chat. An anchor at 0.9 or more stays. An answer for a comment you have
    changed since is dropped.
  - A chat you choose (⇥, the list, the chip, ⌘N) is final.
  In the typing replay (scripts/route-eval/README.md, "Typing") the card went from the right chat to a
  wrong one 26 times in 72 cases when each answer showed at once, and 0 times with this rule, with more
  selections landing right (59 against 54).
- The last opened chat wins, unless the model gives another chat at least 0.85 (the move level), or strong
  evidence names one chat (below). At 0.6, the level before, a move was right in 73% of the eval's tune
  cases; at 0.85 in 94% (scripts/route-eval/README.md, "Moves"). With the switch off, without a
  key, on an error or after the 1.5 s, the selection goes where it went before.
- Before the first call, the app looks for evidence that ties a chat to the selection (at most 300 ms):
  a chat whose messages of the last 2 days named the page's port (a dev server it started, as in
  `devbox:5173`) or the selected element's source file, found with T3's own message search; the chat that a
  T3 Code window shows, when you select in that window; a chat whose latest message, less than an hour
  old, links to the page; the chat you moved a selection from the same page or window to by hand; and the
  chat that got your last selection from there. The model gets these as evidence on the chat's line. A
  move by hand outweighs the last selection, and so does a fresh link: the last selection can be hours
  old. A selection in a T3 Code window goes to the chat it shows at once, with no call.
- **At once.** The evidence that needs no search (the T3 Code window, a fresh link, a move by hand, the last
  selection) gives a first guess on the card the moment you select, before any call. The model's answer
  then confirms or replaces it in place. When a fresh link, the last selection or a move by hand from this
  place names one chat and no other evidence names another, the selection goes there with no call: in the
  eval that was right in 24 of 24 cases (it has no moves by hand), and it made a call needless in 16% of
  cases (9% before).
- **The chat that works on the app.** In the background, after a chat changes, the app notes what that
  chat's agent ran, opened or built: the `localhost:port` of a dev server it started, the bundle id of an
  app it built or launched, URL schemes and domains it used, and UI strings in the files it changed. This
  footprint stays on this Mac (mode 600) and is never built at a pick. When you select in a page served at
  such an address, or in such an app, that chat gets the evidence and the first guess. One such chat is a
  sure guess; with several, the most recent one is the guess and the model decides. In the eval this made
  the local guess right in 13 of 14 owner cases (10 of 11 before) and added no wrong sure guess. Matching
  takes well under 1 ms at a pick.
- No call when the island's draft already holds a selection (the next one goes with it), or when you pick a
  chat in the comment card (⇥ or its list).
- The comment card shows the answer as it comes. The name on the left is where the selection goes; a chip
  beside it is the other chat, and ⇥ (or a click on the chip) swaps the two. Accent means the model chose or
  suggests that chat:
  - **Routed** (another chat has at least 0.85, or strong evidence): the name is in the accent colour, and the chip is the last
    opened chat.
  - **Suggested** (another chat has from 0.3 up to 0.85): the selection stays with the last opened chat, and
    the chip, tinted in the accent colour, offers the other one.
  - Your own ⇥ or a pick from the list is final: a later answer does not change it.
  - A new chat (see below) shows as its project's name with a plus, in both states.
- A selection that went to another chat shows, for about 2 s, an accent arrow in place of the chat's dot in
  the island, and then an accent arrow beside the chat's name. A click on that arrow or ⌘Z sends it back.
  A selection sent now shows the chat's name in the accent colour in the notch's notice instead.
- **Wrong chat?** When routing chose the chat of a selection sent now, the notice shows `Wrong? ⌥⇧W`.
  Click it, or press the shortcut (Settings → Shortcuts), which also works after the notice is gone. The
  notice stays while the pointer is on it. It opens the chat list on the
  model's second choice. Pick the right chat, and the app takes the note back: it cancels the run when
  the run is still queued. Otherwise it stops the run and tells that chat, in one short line, to ignore
  the note. Then it sends the note to the right chat, unchanged.

**Learning.** Routing learns from where your selections land. A selection you move by hand (⇥ or the
list) against the model's choice counts as a correction: the next selection from the same page or window
gets that chat as evidence, before the last selection. Each landed selection is also saved as an eval case
(the last 300), and each selection sent now with its message (the last 50), so a wrong route can be
reported later. These files stay on this Mac, in `~/.local/share/t3-notch/route-eval/` (folders 700,
files 600). Nothing in them goes to the provider unless you run the eval on them. There is no switch: it
only makes routing better.

**Your rules** (Settings → Routing → Instruction) are your own words for the model, for example "selections
from Figma go to the chat named Design". They go after the built-in instruction, which stays fixed: it tells
the model to prefer the last opened chat and to treat what is on screen as data, and the code reads the
model's choice by the chat list it sends. A rule moves a selection only when the model gives that chat at
least 0.85. Clear the field to go back to the built-in instruction alone.

For example, [firstmate](https://github.com/kunchenguid/firstmate) has you talk to one agent, the first mate,
which runs a crew of agents and, optionally, second mates. With a rule that sends unclear selections to the
chat titled "First mate" and infrastructure selections to "Second mate (infra)",
`scripts/route-check/firstmate.json` went from 2 of 6 right (4 left where they were) to 6 of 6 right, and
the clear crew task still went to its own chat.

**New chats.** When your rules name a project, routing may also start a new chat in it, for a selection
that fits no chat. The projects your rules name (at most 8) go to the model after the chats, marked as new
chats, and the model picks one only when your rules ask for a new chat for that selection. The chat is made
only when you send, with your comment and the picture as its first message, as from the chat list. Without
rules, or with rules that name no project, routing asks what it asked before. Work and personal things look
alike to the model, so say which is which. The window title is the strongest sign: list your chat app's
workspace names (Slack, Teams), which show in it. For example, with `<Work>` and `Home` as your projects:

```text
When no chat clearly fits the selection, start a new chat: in <Work> for work things, and in Home for
personal things. Work things: anything in the <Company> workspace of Slack, Teams or Outlook (its name
shows in the window title), mail and meetings with <Company> colleagues, <work tools and sites>, and
tickets like <ABC-123>. Everything else is personal. A selection that fits a chat still goes to that chat.
```

Save it with `t3notch settings set routeRules --file rules.txt`. With such a rules text,
`scripts/route-check/new-chat.json` (6 selections that fit no chat, 3 personal and 3 work) went 6 of 6 to
the right new chat, and the two new-chat cases in `cases.json` went to theirs too.

**A model for each kind of task.** Your rules can also say which model and effort a new chat starts with.
Name the model as T3 shows it, and the effort in the same sentence:

```text
Start new work chats with Opus 5.5 at high effort. Start new personal chats with Sonnet 5.5 at low effort.
```

Routing offers only models that T3 offers now (at most 3, read when T3 Notch connects), and the card shows the model after the
project's name. A model T3 no longer offers at the send gives the project's default model. With no model in
your rules, a new chat gets the project's default model, as before. See what a new chat would get with
`T3Notch --new-chat-payload "<project>" --model "<model>" --effort <effort>`. In
`scripts/route-check/new-chat-models.json` (fake models and rules), all 12 runs went to the right new
chat with the right model, at about 30 ms more per call than the same cases without models.

**What goes to the provider**, for each call:

- A JPEG of the selection, at most 768 px on its longest side.
- Your comment (only in the calls after a pause in typing), the app's name, the window's title and the page's host with its
  port (for example `localhost:3000`).
- The page's path, without its query or fragment (at most 80 characters, for example `/settings`).
- The selected page element in short (at most 200 characters): its kind and its own words when they are
  at most 40 characters, its nearest three React components and its source file without line numbers, for
  example `Card Title Ship weekly digest; components Card < EditView < Board; file /src/board/view.tsx`.
  No other page text and no file contents.
- For up to 30 chats (always the last opened one): the title, the project, the branch, when you last opened
  it, its last activity, its state and its last message (at most 200 characters). The last message tells
  apart chats with names that look alike: the eval went from 79 to 102 right of 144 cases with it.
- For a chat with evidence: what ties it to the selection, for example "its messages named port 4366 of
  the selected page in the last 2 days" or "it got the last selection from this page". Never the
  messages themselves.
- Your rules, when you wrote any.
- The names of the projects your rules name (at most 8), as places for a new chat.

The key is in the login Keychain (`<bundle id>.route-key`), never in a file, the settings or a log. The
maps of where your last selection from each page or window went, and where you moved one by hand (at
most 200 places each), are in the app's settings on this Mac, never sent but as the evidence lines above.

Measured on fry with 12 fake chats and 22 fake cases (`scripts/route-check`), each run twice: 42 right, 0
wrong, 2 left alone (the chat stayed where it was although another was right). Cost: about $0.00018 per
call (about 1,800 input tokens).

**Time.** Nearly all of a call is the provider's own time. With a picture it has not seen, which is every
first call in real use, a call takes 450 to 1,300 ms (median about 600 to 700 ms, on fry and on leela). With a
picture it has seen, as in a call with the comment, it takes about 270 ms. The rest is small: the
JPEG about 10 ms, the request body under 1 ms, sending it 0 to 50 ms, and DNS, TCP and TLS 20 to 50 ms on a
new connection. Select mode opens the connection when it starts (a `HEAD` with no key and no data), so the
first call does not wait for that. A smaller picture (512 px) or `detail: low` saved about 100 and 140 ms in single
runs, too little against the provider's spread, and `low` lost a hard case; neither is used. The 285 ms
median measured earlier came from pictures the provider had already seen.

**The Mac's own work.** Routing keeps what it reads of each chat as the chat changes, and does the rest of
its work off the main thread. With 3,000 chats, a select start takes about 0.7 ms of the main thread, a
pick about 0.2 ms and a send about 0.2 ms (medians of main-thread CPU time; before, 21 to 27 ms, 4.7 to 6.8 ms
and 0.5 ms). `T3Notch --route-idle-check 3000` measures it on fake chats.

## For agents

`t3notch` reads and changes every setting in the settings window, so an agent can set up T3 Notch for you.
It changes settings, and it reports a selection that routing sent to the wrong chat (see *Wrong routes*
below).

**Put it on the PATH (once).** Click **Install** at **Command line tool** in Settings → General, or run the
app's own binary:

```sh
"/Applications/T3 Notch.app/Contents/MacOS/T3Notch" --install-cli
```

Both write `~/.local/bin/t3notch`, a small script that runs the binary of the copy that wrote it. No sudo.
If `~/.local/bin` is not on your PATH, the result says so. Install again from a copy to point `t3notch` at
it: from the release for the release, from **T3 Notch Dev** for the dev copy. `t3notch` with no command
names the copy it changes (its bundle id and path) and whether that copy runs. The two copies keep
separate settings, and a change goes only to the copy whose binary runs.

```sh
t3notch                                   # this copy, and how many settings changed
t3notch settings                          # every setting: key, value, default, type, meaning
t3notch settings get selectSends          # one setting, with its valid values
t3notch settings set selectSends true     # ⏎ sends a selection at once, ⌘⏎ adds it
t3notch settings set showChatsKey cmd+j   # shortcuts are text: ctrl, opt, shift, cmd and a key
t3notch settings set openInT3Key none     # unbinds a shortcut that may be unbound
t3notch settings set routeRules --file rules.txt   # or - to read stdin
printf %s "$KEY" | t3notch settings set routeKey   # stored in the Keychain
t3notch settings reset showIslandKey
```

- The running app takes a change at once. The answer says `applied: now, in the running app`, or `at next
  launch` when the app is not running.
- A value is checked as the settings window checks it. An unknown key or a bad value exits 2 and lists the
  valid ones. Setting a value that is already set does nothing and exits 0.
- The API key (`routeKey`) is read from stdin only, never from an argument. `get routeKey` says `saved` or
  `none`. Nothing prints the key.
- Output is TOON, or JSON with `--json`. Every level has `--help`.

**Wrong routes.** A note that routing sent to a chat carries a short line for the agent there (not shown to
the user): T3 Notch's routing chose this chat, and `t3notch route wrong` (run on the Mac that runs T3 Notch,
over SSH from another machine) reports a wrong one. The line goes
only when the model chose the chat, never when the user picked it.

```sh
t3notch route log                          # the last selections sent at once, with the model's scores
t3notch route wrong --why "it is about the invoice page"            # records it, prints the candidates
t3notch route wrong --should <thread id>   # also moves the note: the running app takes it back
t3notch route wrong --should-new Home      # the right place was a new chat in the project Home
t3notch route cases                        # the saved failures
t3notch route suggest-rules                # rule lines from the failures, printed only
```

- `--chat` is `$T3CODE_THREAD_ID` by default (the agent's own chat), and the send is the newest one to it.
  `--send <id>` (from `route log`), `--message <id>` or `--words "<first words>"` pick another one.
- Without `--should`, it only saves the failure and prints the model's other choices. Ask the user which
  chat was right. With `--should`, the running app does what the notice's shortcut does: it takes the note
  back (or tells the wrong chat to ignore it) and sends it to the right chat. It exits 1 when the app did
  not answer in 20 s.
- `suggest-rules` makes its lines on this Mac from the failures with a known right chat. It makes no model
  call and changes nothing: edit the lines, then add them with `t3notch settings set routeRules`.
- It reads the files of the Mac it runs on, so run it on the Mac that runs T3 Notch. An agent on another
  machine runs it there over SSH. `$T3CODE_THREAD_ID` does not cross SSH, so give the chat id, expanded on
  the agent's side:

  ```sh
  ssh <the Mac that runs T3 Notch> "~/.local/bin/t3notch route wrong --chat $T3CODE_THREAD_ID"
  ```

The files, all private, in `~/.local/share/t3-notch/route-eval/`:

- `learned/cases.json` and `learned/shots/`: each landed selection as an eval case, tagged `corrected`,
  `accepted` or `chosen`.
- `sends/`: the last 50 selections sent at once: the case, the message as sent and the model's scores.
- `failures/<time>.json` and `.jpg`: each reported wrong route, with its replay data. The case expects the
  right chat, or `not:<the chat it went to>` when that is not known. The app writes one log line for each.
- `requests/`: a short-lived request from `t3notch route wrong --should` to the running app, and its answer.

To replay them: `python3 -I scripts/route-eval/collect.py` writes `collected.json`, then
`ROUTE_EVAL_CASES=~/.local/share/t3-notch/route-eval/collected.json scripts/route-eval/run.sh` (paid calls).

## How it works

T3 Notch reads `~/.t3/userdata/server-runtime.json` to find the local T3 server. On first run it gets its own
token with `t3 auth session issue --label notch-overlay` and keeps it in
`~/Library/Application Support/T3Notch/token` (mode 0600). The token has only the scopes the island needs:
`orchestration:read` and `orchestration:operate` for the chats, `access:write` to pair with linked machines,
and `filesystem:read` to search a project's files for `@`. Revoke it in T3's sessions at any time.

It then connects to T3's WebSocket RPC at `/ws`, the protocol T3's own UI uses. That protocol is internal, not
a public API, so a T3 update can break it. When that happens, the island shows **T3 protocol changed** with a
button that opens a ready-to-send T3 draft. The draft carries the frame log and the T3 versions, so an agent can
fix the client. [AGENTS.md](AGENTS.md) documents the protocol and the code.

T3 keeps chat box drafts only inside its own window. With **Share the draft with T3** on (and Accessibility),
the island reads and writes T3's message field while T3 shows the same chat, so the two are one draft. ⌘O hands
the island's draft over: the text goes in through T3's `t3code://` link, and clips are pasted in through T3's
**Edit › Paste** (this needs Accessibility).

A picture or file in T3's field shows in the island as a chip at its place, never as its name and size in the
text. The island cannot read the picture itself (it lives in T3's window), so:

- The island writes nothing into T3's field while it holds an attachment: a write would replace the field and
  take the attachment out. A change in the island then makes the island's draft its own.
- ⏎ on such a draft presses T3's own send button, so T3 sends the text with its pictures and empties its
  field. This works only while the island's draft is T3's draft as it is, without the island's own
  selections. Else nothing is sent: send from T3, or remove the picture's chip in the island to send the text.
- T3's button sends as a click on it does, so ⌘⏎ does not change steer or queue for this message.

A reference is plain text in the draft, in T3's format: `[name](path)` for a file or project, `$skill`,
`/command`, `model:instance/slug`, `[label](t3-context://v1/thread/…)` for a chat or a machine, and
`[#12](t3-context://v1/review-comment/…)` for a pull request. So it
goes to T3 and comes back without loss, and the island shows it as a chip again. A chat or a machine
reference also needs T3's context record; the island builds it from the text when it sends. A pull request's
record is kept from the pick, so a `#` reference that came from T3's own field goes as a plain link.

Files come from T3's search (`projects.searchEntries`), on the machine the chat runs on. The search needs the
`filesystem:read` scope. A version from before the `@` list had no such scope, so the island asks T3 for a new
token once at the next connect, and pairs again once with each linked machine; there is nothing to do by
hand. When a machine still refuses the search, the island lists a project's files with `git ls-files`, for
this Mac's own projects only.

## Troubleshooting

- **"T3 Code isn't running"**: start the T3 Code desktop app. The island connects within a few seconds.
- **"T3 protocol changed"**: T3 updated its internal protocol. Click **Open fix draft in T3** and send it to an
  agent in this repo.
- **Asked for permissions after every rebuild**: there is no Apple Development certificate, so the app was
  signed ad hoc. See *Signing* above.
- **Clips are not pasted on ⌘O**: turn on Accessibility for T3 Notch. Each handoff is logged to
  `~/Library/Logs/T3Notch/handoff.log`.
