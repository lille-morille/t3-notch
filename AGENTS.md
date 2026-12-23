# T3 Notch: notes for agents

A Swift Package with no dependencies. The UI is SwiftUI inside an AppKit `NSPanel`. Build it with
`make app`, or install and run it with `make install`. Both make **T3 Notch Dev** (bundle id
`dev.t3notch.app.dev`, `BuildInfo.isDev`), which does not self-update. The dev copy and the release never
run together: the one that starts last quits the other (`quitOtherCopy` in `main.swift`). `make install`
replaces only the dev copy.

`make app` signs the dev copy with an Apple Development certificate, else with "T3 Notch Dev Signing"
(self-signed, made once by `scripts/make-dev-signing-cert.sh`), so its permissions last across builds.

`swift test` runs the unit tests: no screen, no T3 and no permissions, in a few seconds after the build.
`scripts/release.sh` runs them before it builds. `Tests/T3NotchTests` holds the app's: `ConnectionTests`
runs `Store` against a small T3 server in the same process (`FakeT3`), and `SelectPicksTests` drives a
real `ClipController` with captures the test gives it (`ScreenPicker.capturesForCheck`).

When the work is pushed and done, ask the user whether to go back to the release. On a yes, quit the
dev copy (`pkill -f "/T3 Notch Dev.app/Contents/MacOS/"`) and start the release
(`open "/Applications/T3 Notch.app"`).

## Files

- `Sources/T3Notch/RPCClient.swift`: T3's Effect RPC over WebSocket, with JSON serialization.
- `Sources/T3Notch/LinkedEnvironments.swift`: pairs with and connects to the environments the local T3
  links to, and keeps their tokens.
- `Sources/T3Notch/Store.swift`: the state. Covers the shell and thread streams, which thread prompts go
  to, sending, approvals, and protocol-break handling.
- `Sources/T3Notch/NotchPanel.swift`: the panel, notch geometry, and keyboard shortcuts.
- `Sources/T3Notch/OverlayView.swift`: the SwiftUI view.
- `Sources/T3Notch/StatusDot.swift`: the status dot of the closed notch, on the main display. On a hardware
  notch the notch grows black ears that hold the dot (`EarView`); without one the dot stands alone. The ear
  also holds the count of waiting chats (from two on), the paperclip of waiting selections and, for a few
  seconds, a finished chat's title (`DotLayout.notice`). The ear's window is a fixed transparent canvas
  centred on the notch that never takes the mouse: the ear moves inside it with one spring (`Motion.ear`),
  with no window change. Small clear windows over the ear's black (`EarHitArea`) take its clicks and hover,
  never over the notch. While the pointer is on the ear, or on the dot's notch through the hover sensor
  (`DotLayout.onNotch`), the ear says in words what the dot means (`Store.dotCause`: "Approve: <chat>",
  "2 chats wait for you", "Done: <chat>", "T3 protocol changed") in its notice's place, at once, with no
  timer; the peek's morph takes the words away. The same words name the hit windows for VoiceOver. There
  is no tooltip. A protocol break has its own glyph (`Indicator.broken`, a yellow triangle), apart from
  the orange "!" of an approval. `--render-notch <dir>` draws the ear's states to PNG files and
  quits; `--render-dots <file>` draws the README's picture.
- `Sources/T3Notch/EarShape.swift`: the ear's geometry. `EarSpec.make` lays out the shape and the content for
  one state: even ears on both sides (the dot left, the count right) and a title or the dot's words under the
  notch, or without a hardware notch the dot and the count beside the drawn notch. There is one layout and no
  switch for it. `NotchShape` draws the notch, its ears, a part under the notch and the open
  island as one black shape; `EarFace` puts the content at fixed places and fades it. The open and the close
animate `NotchShape.progress` only. The body starts as the whole closed bar (the notch, its ears and any
  wider ear) and grows out of the bar's bottom: each edge goes from the bar's edge to the open edge, and the
  bottom and the corners from the bar's to the open ones, by the same progress. So the body is never
  narrower than the bar over it and the outline is one rounded shape on every frame. A title under the
  notch stays until the body's bottom passes it. While the island's window is on screen its frame keeps the open size: the content lays out for
  the mode it opens to before the spring starts (`ui.layoutMode`) and keeps it through the close, so nothing
  but `progress` moves. Do not let a mode change resize the frame during the motion, or the height lags the
  width. `NotchShape.hold` keeps the ear the island opened from while it is shown, without animation.
  Progress animates in thousandths (`progressUnits`): in units of 0 to 1 SwiftUI ends the spring at a 1 %
  overshoot and the last points snap. `Motion.pace` stretches every island motion in time, for the check. The island draws the same spec when it is on the dot's screen (`OverlayUIState.ear`,
  `islandOnDotScreen`), so it opens out of the ear's exact shape and closes into it, and the ear stays under
  it. Keep the island and the ear on the same spec, or the handoff shows a seam.
- `Sources/T3Notch/HeaderCounts.swift`: the island's top row. The chat's title has its own line under the
  notch; the left wing has the project (`HeaderProject`) and, open, the other chats by state
  (`HeaderCounts`, `Store.otherCounts`), which are in the right wing in the peek: question, approve, failed
  and working, for chats of T3's active list (`Store.shown`: not settled, snoozed, archived or a child). The
  counts leave out the waiting chat that the elsewhere row names ("Question: <chat>"): each fact shows once.
  `HeaderCounts` reads every chat, so keep it a child view: the island must not draw again on each chat
  change. `--ear-check <dir> --ear-header` runs only the top row's pass of the ear check.
- One status rule: every place that shows a chat's state reads `Store.chatState` (T3's
  `resolveSidebarRowStatus`: a usage limit is "Limited", not a failure; a failure shows only until T3 shows
  the chat again) and `Store.shown` (T3's `resolveSidebarThreadSection`: settled only by
  `settledOverride`). The places: the list rows (`ThreadRow.status`, words in `ChatState.label`), the top
  row's counts, the ear's count and its waiting set (`Store.waits`), the elsewhere row (`Store.asks`), and
  the dot and its words (`Store.indicator(for:)`, `dotCause`). Do not add a second rule. The ear's done dot
  stays event based (`unseenReply`, `doneElsewhere`). `--header-live [--titles]` prints, on the real chats
  and read-only, how many chats each place shows other than the rules before it. The header pass of the ear
  check checks each place on fixtures.
- Child chats (`ChildWaits.swift`, T3's `pendingSubagentRequestsByThread`): a subagent's approval or
  user-only question, a side chat's request and a task delegated from another environment mark the parent row
  with T3's field `pendingSubagentRequest`, which `chatState` reads. The marks are kept in `Store.setRow`
  from the chats that ask, not from a pass over all chats, and the saved copy of the rows leaves them out
  (`ChildWaits.plain`). A delegated task whose parent is in the list shows under it (`listed`). A row, the
  ear or the elsewhere row that waits only through a child opens that child (`Store.chatToOpen`); the row
  shows a branch, and a number when more than one child asks. `--status-check <dir>` checks the states,
  counts and pictures of the list on fixtures, and writes `status.txt`.
- A finished chat not seen yet (T3's "Done", `Store.finishedUnseen`) shows a muted check in place of the
  time, with no word. It goes when T3 shows the chat (`lastVisitedAt`) or the island does
  (`Store.shownInIsland`, in memory: the island sends T3 back its own read mark).
- A snooze ends with no change to the row: one timer fires at the next end (`Store.snoozesEnded`, also on
  wake) and takes the chat back into the ear's count, the counts and the list. Do not poll for it.
- `Sources/T3Notch/EarCheck.swift`: `--ear-check <dir> [--ear-header] [--ear-no-film]` puts the
  ear and the island through every motion that involves the ear (dot, count, notice, open, close, peek) on a
  fake store, measures the black shape's reach on each frame of the display (120 a second; from pixels for
  the ear alone, from the shapes' geometry with the island), and fails on a step over 36 pt a frame, a jump, a side that
  turns back, or a gap in the shape. Steps next to a late frame do not count; late frames are
  counted on their own. For each island motion it also fails when the body's width and height are more than
3 % apart as shares of their travel, when an edge of the body is more than 0.5 pt inside the closed bar's
  edge (or the open island's where that is nearer), when a body row is narrower than the bar's row in the
  picture, or when an edge or the bottom turns back(the open's spring may overshoot once by 1.5 % of the travel). It clicks and hovers each hit window of the ear through its
  window and tracking area, and checks that the island opens and that the ear's hover words are the dot's
  (`Store.dotCause`), also on the notch hover and gone in its peek. It hovers the ear in each state of the
  dot and writes a still of each to `<dir>/words/`, with the peek and the open island where
  another chat waits. Then it draws the open and the close at 1/6
speed (`Motion.pace`) from an ear with the dot, with the count and with a title, so every frame is a real
  one, and writes 12-frame strips with real times, the first frame of each open, and `slow.mov`. It writes no user defaults. It writes stills, frame
  strips, `cycle.mov` and the numbers into `<dir>`. It needs no screen picture, so it runs on a locked screen; keep the
  pointer off the notch.
- `Sources/T3Notch/IdleCheck.swift`: `--idle-check [--idle-seconds S] [--idle-hover]` runs the closed island
  and the dot on 3,000 fake chats (no T3, beside the installed copy; the focused chat asks a question, so the
  island keeps its answers): quiet, other chats changing four times a second, the focused chat changing as its
  agent works, then the pointer moving 60 times a second. It prints the CPU and wake-ups and fails when the
  closed island or the dot draws, a pointer move reaches the app, or the CPU goes over 0.3 % (quiet, pointer)
  or 0.6 % (busy, focused). Then it measures one change of the ear's count, one open and close of the island
  (its body runs a few times, not on each frame: a frame read during the animation goes in an object that only
  the view using it reads, as `ComposerFrames`), one small and one full peek with its close, and the encoding of
  all chats as a linked server's saved shell.
  The island holds its content only while its window is on screen (`ui.canvasOnScreen`). `--idle-hover` also moves the real pointer slowly over the notch (no peek: the
  pointer must rest still for `hoverRestMs`), then onto the notch and back, and checks that the island peeks.
  Each open, peek and close logs one line with its cause under the `island` category (`log stream --predicate
  'category == "island"'`), so a burst of CPU can be tied to what opened the island. Run it after a change to the store or the closed notch. Its rules: what shows while the island is
  closed reads `store.targetThread` and the kept `store.indicator`, never `store.threads` (each change to any
  chat reaches every reader of it); work for each shell update is kept with `setRow`, not a pass over all
  chats; a global event monitor runs only while the island shows (`NotchHoverSensor` hears the pointer on the
  notch while it is closed); a timer has a tolerance and stops while nothing can change.
- `Sources/T3Notch/SettingsWindow.swift`: the settings window: tabs on top, settings on the left, and on the
  right what the setting under the pointer does (`ExplainerPanel`). Check it with `--open-settings`
  (`-settingsTab routing` opens a tab). It is a standard resizable window (window managers move and
  size it through Accessibility); SwiftUI never sets its size (`sizingOptions = []`), and the
  explainer has a set width, so what the pointer is on never moves anything.
  `--settings-check <dir>` (`SettingsCheck.swift`) points at every row of every tab at three sizes,
  fails if the window or the list moves, saves pictures to `<dir>` and quits; `--settings-hold S`
  keeps the window open S seconds after, for an Accessibility check from another process.
  The Routing tab holds routing's switch, key, endpoint, model and rules, and a line on what the model
  reads (`RoutingPage`). Routing has no switch for what only makes it better: each chat's last three
  messages always go (`--route-without message,messages` leaves them out in an eval).
- `Sources/T3Notch/Permissions.swift` and `PermissionGuide.swift`: Screen Recording and Accessibility. A
  request resets the app's own TCC entry first (a grant made under another signature shows on but never
  matches), then asks again; the guide card sits by System Settings until both are on. Check the card with
  `--permission-guide [accessibility]`.
- `Sources/T3Notch/Onboarding.swift`: the welcome tour, in the island. Real key presses drive it. A step's
  success is one moment: the keys bottom out and spring back, light spreads from the last key, the island
  stretches, and a note and a trackpad tap land with it. Check a step with `--onboarding [step]`.
  Its Select step runs the real select mode while ⌃⌥ is held: the hold lights the keys, a scroll and a click
  move its words on, and the step ends when the comment field closes. There ⏎ sends nothing; the selection
  and the comment go to the island. It draws the keys from `SelectTrigger.keycaps` and is left out while
  the hold is off.
- `Sources/T3Notch/ClipMode.swift`: clip mode (⌘P) and select mode (hold ⌃⌥), and the overlay that draws
  both. What is under the pointer comes from `ScreenPicker` (see "The picker"). `TextSelection.swift`
  draws words dragged over as a text selection, and `SelectLookCheck.swift` is its `--select-look` check.
- `Sources/T3Notch/Picking/`: the picker (`ScreenPicker.swift`), its sources (`AXSource.swift`,
  `PageSource.swift`, `ImageSource.swift`), the chain they share (`ElementChain.swift`), screen space and pictures
  (`ScreenFrames.swift`), text in pictures (`ScreenText.swift`), drags over text (`TextDrag.swift`, `DragSwitch.swift`,
`TextContainer.swift`), `--pick-check` (`PickCheck.swift`) and select mode's eval (`SelectCase.swift`,
  `SelectViz.swift`, `SelectEval.swift`).
- `Sources/T3Notch/OwnAccessibility.swift`: an Accessibility call to T3 Notch's own process runs in this process,
  on the thread that makes it, and the app's views and SwiftUI's hosting views stop the app off the main thread
  (EXC_BREAKPOINT in `_dispatch_assert_queue_fail`). So every Accessibility call from a background queue that can
  reach the app's own windows goes through `OwnAccessibility.run`: select mode's sources, the text drag, the pick reader, the
  selection read and the new-chat front window read. An accessibility override in a view of the app is
  `nonisolated` and touches the view's state only on the main thread (`EarHitView`, `NotchApplication`).
  `--ax-thread-check <dir>` calls the app's accessibility API from a background thread at every view of every
  window, with the island closed and open; run it after a change to a view's accessibility or to an AX call.
- `Sources/T3Notch/CrashReports.swift`: at start the app logs a line (category `crash`) for each crash report
  of its bundle id since the last start: the file, the exception and the top frame in the app (`log show
  --predicate 'category == "crash"' --last 1d`). `scripts/crash-reports.sh [host] [count]` prints the crashing
  thread of the newest reports of a Mac over ssh; `--crash-reports <dir>` prints the lines for a folder of
  reports. Nothing leaves the Mac.
- `Sources/T3Notch/SelectTrigger.swift`: reports while the select keys are held in any app. They are ⌃⌥ by
  default; the settings window records others (two or more of ⌃⌥⇧⌘, `Settings.selectHoldKeys`).
- `Sources/T3Notch/SelectMode.swift`: select mode's event tap and comment field. The
  field's chat name (or the chat list's shortcut) opens the island's own `ChatPicker` under it, with its
  own `PickerState`; a pick sets the target chat, as ⇥ does.
- `Sources/T3Notch/ChatPicker.swift`: the chat list and `PickerState` (search, highlight, pointer).
- `Sources/T3Notch/ChatSearch.swift`: the ⌘K search's ranker, pure and local (see "The ⌘K search").
  `ChatSearchStore.swift` feeds it the store's chats and the router's prior; `SearchEval.swift` and
  `SearchEvalRun.swift` are its eval (`scripts/search-eval/README.md`).
- `Sources/T3Notch/NewChat.swift`: a new chat in a project as a place to send to (see "New chats").
- `Sources/T3Notch/ChatCommands.swift`: T3's `/` commands that act on a chat, with T3's own commands:
  `/model` (`thread.model-selection.set`), `/clear` (the next `message.dispatch` has `freshContext`),
  `/side` and `/btw` (`thread.fork` with `sideChat`, then the question; `thread.delete` with
  `onlyIfUnused` when it fails). Each ends in a short notice (`Store.notice`) over the reply's corner.
- `Sources/T3Notch/NewChatCheck.swift`: `--new-chat-payload "<project>" [--text …] [--with-picture] [--model … [--effort …]]`
  prints what `orchestration.launchThread` would get from the running T3 and sends nothing;
  `--picker-check "<search>"` prints the list's rows on fake data. `--render-card` also draws the new-chat
  card states, notices and list rows.
- `Sources/NotchRouter/`: the router, one module for the Mac app and the phone app (library product
  `NotchRouter`; Foundation, CoreGraphics and ImageIO only, no AppKit, UIKit or SwiftUI). A caller opens a
  `RouterSession` with `RouterSetup` (the last opened chat, the candidates, the transports), calls
  `capture(RouterCapture)`, `noteChanged`, `choose(_:how:)` and `send(note:)`, and reads one `RouterState`
  (the chat the card shows, move or suggest, a band, locked). `landed(at:)` gives what to learn. The
  thresholds (`RouterRules`), the prompt and the call (`DecisionClient`), the signals, the messages and the
  log lines stay inside: no caller decides on a score. The T3 server (`RouterServer`), the model
  (`RouterModel`), the clock (`RouterClock`) and the log (`RouterLog`, `Router.log`) come in as protocols,
  so the eval and the checks run the same code with fakes. `@_spi(Eval)` gives the eval its capture with
  case signals; `@_spi(Checks)` gives the card checks the card's rule. Build it for the phone with
  `xcodebuild -scheme NotchRouter -destination 'generic/platform=iOS' build`. `JSON`, `ChatKey` (chat and
  new-chat keys) and `NewChatOptions` (new chats and models from the rules) live here too.
  The card stays while the note is typed (`RouterSession`, README "Routing"): the answer at the click is
  the anchor; the note changes it only by a cue (`RouterIntent.swift`: a new chat, a chat by its title,
  a project by its name, "this chat", read at a pause) or, from `minWords` words on, by the model's read
  after a pause, when its answer clears `RouterTuning.noteBar` (the move level 0.85 plus 0.1, up to 1 as the
  anchor was surer of another place); once at most. A
  choice by hand locks it, an answer for an older note is dropped, and ⏎ takes the route shown. The
  numbers (`RouterTuning`, `@_spi(Eval)`) come from the typing replay (scripts/route-eval/README.md,
  "Typing"). Pass the projects (`RouterSetup.projects`) and each chat's `projectKey`, so a note can name
  a project.
- `Sources/T3Notch/Routing.swift`: this Mac's side of routing: the settings, the Keychain key (`RouteKey`),
  the log (`RouteLog`), and what the router gets from the store (`Store.routerSession`, `routeCandidates`,
  `routeServers`, `routeShownChat`, `routeLanded`, `routeProjects`). `PanelController.picked` waits for
  the session's `send` before the picture flies. The card's note goes to `RouterSession.noteChanged` on
  each change (`ClipState.comment`, `ClipController.Select.noteChanged`).
- `Sources/NotchRouter/DevContext.swift`: `T3DevContext v1`, what a dev-instrumented app or page says about
  itself (repo, worktree, branch, screen), and `DevContextMatcher`. `RouteSignals.quick` makes a match to one
  chat a hard match, so the capture routes there with no model call. `--dev-context-check`
  (`Sources/T3Notch/DevContextCheck.swift`) checks the parse and the match.
- `Sources/NotchRouter/RouteSignals.swift`: the evidence routing finds before the call (`RouteSignals.find`:
  port and source file through `orchestration.searchThreads`, the T3 Code window's chat, a chat whose
  latest message links to the page, a correction and the last selection from the same place) and the
  selection's page path and element excerpt. `RouteCaseSignals.inApp` lists the signals the app sends;
  each one is there because the eval kept it. `RouteSignals.quick` is the part with no search: its
  guess (`RouteCaseSignals.localGuess`) shows on the card at once, and a sure guess skips the call.
  `--route-local-guess <cases.json> [--route-footprint-on] [--route-origin-off]` prints that guess for each
  eval case, with no call. `scripts/route-eval/misses.py` turns the misses in the `route` log
  (`landed corrected`, or a chat chosen by hand away from the anchor) into private eval cases.
- `Sources/NotchRouter/RouteMessages.swift`: each candidate chat's last three messages (`RouteChat.lastMessage`,
  `earlierMessages`) and the `host:port` addresses its messages named (`hosts`, for the `host` signal:
  one chat naming the page's address is a sure local guess; the list itself is not sent).
  T3's shell rows carry `latestVisibleMessage: null` (the thread detail owns message bodies), so routing
  reads it with `orchestration.getThreadProjection` and `fields: ["messages"]`, once per change of the
  chat's last activity, at the select start; a pick waits at most `RouteMessages.wait` for loads still
  going. T3 sends the messages of the last 10 user turns or fewer. It skips T3's notifications and
  context chips, as `generate.py` does. Never read it from the
  shell row alone: without it routing lost 24 of 146 eval cases and the `linked` signal never fired.
  `--route-messages-live <seconds>` (`Sources/T3Notch/RouteMessagesLive.swift`) reads them from the real servers, read-only, and prints counts
  and times (`--route-messages-out <file>` writes ids, texts and addresses, mode 600, to compare with
  the eval).
- `Sources/NotchRouter/RouteOrigin.swift`: content origin, the chat that wrote the selected text (an
  agent's draft shown in an app another chat built). The picker reads the selected text
  (`PickFacts.pickedText`: the page's text from the extension, else Vision text recognition of the
  selection, `ScreenText.text`, at most 0.3 s) into `RouterCapture.pickedText`; it is never sent or
  stored. `RouteMessages` indexes each candidate's tokens and word runs (`RouteOrigin.Text`) when its
  messages load, never on a key. One chat that shares 10 or more runs of 4 words with the text, and 3
  times the next chat's, is strong: a sure local guess before the app's owner, and a line with counts
  for the model. A chat id in the text is hard. Tokens alone are no guess: they matched chats on the
  same topic (scripts/route-eval/README.md, "Content origin"). `--route-origin-check scripts/route-eval`
  (`Sources/T3Notch/RouteOriginCheck.swift`) runs `origin-tokens.json` and `origin-cases.json`, the
  notes with no route, and the match time (no key, no T3; exit 1 on a fail); run it and
  `generate.py --self-test` after a change to `RouteOrigin`. A note with no word that names a place
  ("should I send this?") is not read (`RouterIntent.carriesRoute`).
- `Sources/NotchRouter/RouteFootprint.swift` and `RouteFootprintIndex.swift`: each candidate chat's
  footprint, what its agent ran, opened or built (`localhost:port` addresses, bundle ids, URL schemes,
  domains, UI strings from changed files, and names from the project, folders, branch and PR repos).
  `RouteFootprintIndex` builds it from `orchestration.getThreadProjection` (`messages`, `turnItems`:
  command inputs, tool inputs, the added lines of file diffs; T3 sends no command output) in the
  background after a chat changes (`Store.routeFootprintsSoon`, 20 s after the change, each chat at most
  every 10 min, two at a time), never at a pick or a key, and saves it with mode 600 to
  `~/Library/Application Support/T3Notch/route-footprints.json`. At a pick the session matches the
  candidates' footprints locally (`RouteFootprints.match`, well under 1 ms on real footprints): the same
  host and port the agent started or opened, or the bundle id in front, is strong; a string or a domain is
  medium; a name is weak. One strong owner is a sure local guess; several give the latest one, not sure.
  Only strong hits reach the prompt. `RouterState.reason` says why a route was chosen (`window`,
  `linked`, `corrected`, `last`, `recent`, `port`, `cue`, `note`, `model`). The log has ids, counts and
  times only.
  `--route-footprint-dump <statev2.sqlite> <out.json>` (`Sources/T3Notch/RouteFootprintDump.swift`)
  writes every chat's marks with their times for the eval (mode 600, private eval folder);
  `--route-footprint-check scripts/route-eval/footprint-cases.json` runs made-up apps and chats against
  the match and the local guess and times it (no key, no T3; exit 1 on a fail; run it after a change to
  the footprint); `--route-footprint-live <seconds>` (`RouteFootprintLive.swift`) builds footprints from
  the running servers, read-only, and prints counts and times.
- `Sources/T3Notch/RouteLearning.swift`: what routing keeps on this Mac (`RouteLearning`: learned cases,
  the send log, failures) and `RouteCorrection`, which moves a note sent to the wrong chat: `queued-run.cancel`
  while its run is queued, else `run.interrupt` and one fixed notice, then the note again to the right chat.
  It never uses `checkpoint.rollback`: restoring files in a shared checkout would undo other work.
- `Sources/T3Notch/RouteCLI.swift`: `t3notch route log|wrong|cases|suggest-rules`. It runs from the bare
  binary too. `wrong --should` asks the running app through a file in `requests/` and the distributed
  notification `<bundle id>.routeCorrect` (`RouteRequest`), so it works on the same Mac only. Test it with
  `T3NOTCH_ROUTE_EVAL_DIR` set to a scratch folder with fake sends.
- `Sources/T3Notch/RouteCorrectCheck.swift`: `--route-correct-check <wrong id> <right id> [--busy "…"]`
  runs a correction against the running T3 with no island and prints each run's state. It sends real
  messages: use throwaway chats in a scratch project and archive them after. `--busy` sends a long task
  first, so the note queues and the correction takes it back.
- `Sources/T3Notch/RouteCheck.swift`: `--route-check`, `--store-route-key` and `--has-route-key`.
  The eval runs each case through the router's `RouterSession`, with the case's picture and signals
  (`@_spi(Eval)`) and a fixed clock whose waits pass at once, so it lands as the app lands; the note goes in
  as one paste with a pause before ⏎, and the session's landing is the record's `final` stage. The app's
  hard and local answers with no call stay off, so it measures the model.
- `Sources/T3Notch/RouteReplay.swift`: the typing replay. `--route-replay-collect <cases> --route-replay-answers
  <file>` asks once for each note prefix (paid; the file holds note text, keep it private);
  `--route-replay <cases> --route-replay-answers <file> [--route-replay-grid]` types each note again with no
  calls and prints the raw, hold, Mac and stable rules side by side. Cases with no note count too (their
  card is the anchor). `--route-only split:fresh` gives the fresh held-out split; the
  `--route-replay-move/note-lead/note-reads/words` flags try other settings, and `--route-replay-grid` sweeps the
  move level with the note's lead and reads. Run it after a
  change to the rule.
- `Sources/T3Notch/RouteStableCheck.swift`: `--route-stable-check scripts/route-eval/stable-cases.json`:
  made-up notes typed into the session with a fake model (no key, no call); exits 1 on a fail. Run it after
  a change to `RouterSession` or `RouterIntent`.
  `RouteEval.swift` holds its eval options (`--route-out`, `--route-without`, `--route-with`,
  `--route-instructions`, `--route-only`, `--route-signals`). `--route-instructions` replaces the built-in instruction
  (`DecisionClient.builtIn`); the rules still go after it.
- `Sources/T3Notch/RouteIdleCheck.swift`: `--route-idle-check <chats>` (3000 is a Mac with a linked
  server) runs 20 selects on that many fake chats, with no T3, window, Keychain key or call that leaves the
  Mac, while other chats change. It prints the main thread's CPU time per select start, pick and send, and
  fails when the 90th percentile of any of them is 5 ms or more, when the routing index gives other chats
  than a pass through every chat, or when the fresh-link signal is wrong. Run it after a change to routing
  or the store. Its rules: routing reads the per-chat index (`RouteIndex`, kept in `setRow` and `setRows`),
  never sorts or searches `store.threads` or `sidebarThreads`; the candidate list stays until a chat
  changes (`Store.routeCandidates`); the signals, the searches, the local guess, the call, the routing memory
  and the files run off the main thread, on the candidate chats only. The main thread gives only the
  T3 Code window's chat (from the title index) and the servers to search.
- `Sources/T3Notch/CardCheck.swift`: the comment card's routing states (`CardRoute` in `SelectMode.swift`)
  without a key. `--render-card <dir>` draws every state to PNG files (`card-all.png` holds them all) and
  quits; it needs no screen. `--select --select-dry --select-route routed|suggested
  [--select-route-delay s]` runs select mode on fake chats with a forced answer after the click.
  `--select-route-tab` added to `--select --select-dry --select-route suggested` opens the card with no
  click, writes a note, takes the suggestion with ⇥ and ⏎ through the event queue, and exits 0 on a pass.
  It works on a locked screen. `--select-route-typing` added to the same flags types a 60-character note
  one key at a time into a real `RouterSession` with a fake model (the anchor, then reads of the note that
  answer another chat); the card must change once (the anchor), the chat list must keep its order, then ⇥
  takes the other chat and a sure answer must change nothing. `--select-shot <folder>` saves the card at
  each step. On each display frame it reads the card's parts as laid out
  (`measuredForCheck`): nothing but the typed text may move (the row has fixed slots for the name, the
  chip and the hint while routing runs), weaker answers must leave the card as it is, and ⇥ is final.
  Run it after a change to the card or to how answers reach it. `--select-new-chat [--select-shot <folder>]` added to the same flags feeds
  ⌘N to the card's key tap from the note field and from the chat list, runs the projects' keys, picks a
  project with ⏎, and checks that the card stays open with the note, the selection and a "New chat in"
  route; with `--select-shot` it saves the picker and the card as PNG files.
  Esc on the card keeps an unsent note (`ClipController.leftNote`): the next card starts with it when it
  is for the same pick (a rect within 2 pt, 10 minutes) or opens within 2 minutes. Only the next card
  takes it. A sent, kept or dropped note is not kept. ⇥ and ⌘N keep the note on the open card.
  `--select-esc-note [--select-shot <folder>]` added to the same flags checks this with six cards and
  exits 0 on a pass. A chat chosen in select mode is reported to T3 only when the mode ends
  (`Store.holdsT3Opens`): T3 comes to the front when it shows a chat, and the card would lose the keyboard.
  `--sent-notice [routed]` shows the closed notch's notice of a sent selection on fake chats. It starts
  the app: on fry use `--render-card`, which draws the notices too (`sent-routed-wrong-key` has the
  wrong-route control, `sent-routed-wrong-hover` with the pointer on it). The panel lets the pointer
  through while closed, so `WrongRouteControl` puts a small clear window with a tracking area over the
  control only while the notice shows; it takes the click and keeps the notice while hovered.
- A selection sent now (`.send` with `now`) with the island closed keeps it closed: `land` flies the
  picture to the notice's place left of the notch, and `showSent` shows `SentNoticeView` (in
  `OverlayView.swift`) only after `Store.send` returned true. A failed send goes to `keep`, which opens the
  island with the error. The hidden island's panel is off screen, so `showSent` orders it front and takes
  it away after.
- The routing instruction: `DecisionClient.instructions` is fixed (the code depends on the chat list and
  the LAST OPENED mark); the user's rules (`Routing.rules`, key `routeRules`) are added after it by
  `instructions(rules:)`. `--route-check` takes rules from the file's `rules` or `--route-rules <file>`,
  never from the Mac's settings; `scripts/route-check/firstmate.json` checks them.
- `Sources/T3Notch/SettingsTable.swift`: one table of every setting (`SettingsTable.all`): key, tab, type,
  default, a one-line meaning, and the get and set that check a value as the window does. The CLI uses it,
  and the window's shortcut checks too. A new setting gets a row here.
- `Sources/T3Notch/SettingsCLI.swift`: `t3notch` (see "Changing settings"), `SettingsSync` (the distributed
  notification that tells the running copy) and `CLIInstall` (the `~/.local/bin/t3notch` script).
- `Sources/T3Notch/Transcript.swift`: the chat history, the reply's scroll control (`ReplyScroller`) and
  `EdgeFade`, which fades a scroll area's edge while there is more beyond it. The reply, the chat list and
  the question card use it. Its state is the view's own and flips only at an edge, so a scroll redraws
  nothing else.
- `Sources/T3Notch/UserInputAnswers.swift`: the answers to a question, built as T3's own client builds them.
  The card (`OverlayView.requestCard`) shows one question at a time; its keys are `handleCardKey` in
  `NotchPanel.swift`. Unsent answers are kept per request in `answers.json` (`AnswerShelf` in
  `Drafts.swift`) and dropped when the request is answered or gone.
- `Sources/T3Notch/T3Composer.swift`: T3's message field through Accessibility, for the shared draft
  (`syncDraft` in `NotchPanel.swift`). A read gives `T3Draft`: the text without the words of T3's chips (the
  field reads a chip as "name\nsize" lines) and each attachment (`T3Attachment`) at its place. T3's
  attachments show as `Clip`s with `t3` set and no picture data. While T3's field holds one, the island never
  writes the field, and ⏎ presses T3's send button (`submit`) in place of a send from the island.
  Its "Preview" buttons inside the field are references T3 drew as chips; they come back as held
  attachments too.
- `Sources/T3Notch/ComposerSyntax.swift`: T3's composer text. The `@` `$` `/` `#` trigger at the caret, the
  text for each reference (a port of T3's `fileLink`, context link, context id and label functions, and the
  review-comment record T3 sends for a `#` pull request), T3's `/side` and `/clear` parsers, and
  `tokens(in:)`, which finds the references in a draft. Keep it equal to T3's code: the port was checked
  against T3's TypeScript on odd paths and ids, so check it again after a change.
- `Sources/T3Notch/ComposerMenu.swift`: the mention list. `ComposerMenu` is its state (trigger, items,
  highlight, `replace`, and one level of rows under a row, as `/model` has), `ComposerCandidates` finds the
  items for `store.destination` in T3's order (chats, machines, models, projects, files; skills; T3's own
  `/model` `/side` `/btw` `/clear`, then the agent's commands, and skills as `/skill:name` while T3's
  `showSkillsInSlashMenu` is on; pull requests from `pullRequests.list` and `pullRequests.detail`, ranked as
  T3's `#` list), and `ComposerMenuView` draws it with the chat list's rows, in fixed
  colours (the glass's adaptive text colour went dark in renders without the glass). `DraftField` shows each reference as a `ReferenceAttachment` chip while the draft keeps
  T3's text; `Store.contextRecords` builds T3's context records from that text at send time, also for a
  new chat's first message (`launchChat`). For a new chat (`new:<env>/<projectId>`) the list uses the
  project's machine and folder and the provider of its default model (`Store.projectSetting` on the
  settings in `server.getConfig`), as `launchChat` does; until those settings are here, the first ready
  provider.
- `Sources/T3Notch/T3ClientSettings.swift`: the settings of T3's own window
  (`~/.t3/userdata/client-settings.json`), read again when the file changes. The island follows
  `showSkillsInSlashMenu` (default on).
- `Sources/T3Notch/BuildInfo.swift`: the T3 version and commit the client was last fixed against.

## The T3 protocol in use

The source of truth is `packages/contracts/src/orchestrationV2.ts` and `rpc.ts` in
github.com/pingdotgg/t3code. Their backpressure rule is in `apps/server/src/terminal/OutputProtocol.ts`.

### Connecting

1. `POST /api/auth/websocket-ticket/rpc` with `Authorization: Bearer <token>`. It returns `{ticket}`.
2. Open `ws://127.0.0.1:<port>/ws?wsTicket=<ticket>&orchestrationProtocol=2`.

### Frames

- **Client to server**:
  - `{"_tag":"Request","id","tag","payload","headers":[]}`
  - `{"_tag":"Ack","requestId"}` after every `Chunk`. Streams stall after 8 un-acked chunks.
  - `{"_tag":"Interrupt","requestId","interruptors":[]}`
  - `{"_tag":"Ping"}`
- **Server to client**:
  - `{"_tag":"Chunk","requestId","values":[...]}`
  - `{"_tag":"Exit","requestId","exit":{"_tag":"Success","value"}|{"_tag":"Failure","cause"}}`
  - `{"_tag":"Pong"}`

### Methods

- `orchestration.subscribeShell` with `{}`.
  - It first sends a `snapshot`. That snapshot has `threads`, `projects` and `archivedThreads`.
  - After that it sends `thread.updated`, `thread.removed`, `project.updated` and `project.removed`.
- `orchestration.subscribeThread` with `{threadId, acceptBoundedSnapshot: true}`.
  - It sends a `snapshot` with a `projection`. The overlay uses `projection.messages`, `projection.runtimeRequests` and `projection.turnItems` from it.
  - After that it sends `event` items. The overlay handles three event types: `message.updated`, `runtime-request.updated` and `turn-item.updated`.
  - Leave out `acceptCompactIds` and `acceptCompactTurnItems`. If you send them, the server switches to an ID-table encoding.
- `orchestration.dispatchCommand` takes one of these commands:
  - `message.dispatch`: `{commandId, threadId, messageId, text, attachments: [], dispatchMode: {type: "queue_after_active"}, createdBy: "user", creationSource: "web"}`.
  - `runtime-request.respond`: `{commandId, threadId, requestId, decision}` for an approval. For a user-input question, send `answers` (by question id) in place of `decision`.
  - `run.interrupt`: `{commandId, threadId, runId}`.
  - `thread.visit`: `{commandId, threadId, visitedAt, opened: true}`. T3 sends it when a chat is opened;
    the overlay sends it when a chat is picked in the island. The server sets `opens.openedAt` (its own
    clock, at most once in 10 minutes for a chat) and moves the read mark to `visitedAt` when that is
    later. The overlay sends the chat's own `lastVisitedAt`, so the read mark stays.

### Linked environments

The overlay also shows chats from the environments the local T3 links to (Settings → Labs → Linked
environments in T3), the way T3's own client does (`connectLinkedEnvironment` in
`packages/client-runtime/src/linkedThread.ts`):

1. `peerLinks.names` with `{}` on the local server lists `{links: [{environmentId, label}]}`.
2. `peerLinks.pairClient` with `{environmentId}` returns `{type: "credential", label, urls, credential}`,
   or `{type: "unsupported", reason}`. It needs the `access:write` scope on the local token and a
   full-access link.
3. The first of `urls` whose `/.well-known/t3/environment` answers with that `environmentId` takes
   `POST /oauth/token` (form body: `grant_type=urn:ietf:params:oauth:grant-type:token-exchange`,
   `subject_token=<credential>`,
   `subject_token_type=urn:t3:params:oauth:token-type:environment-bootstrap`,
   `requested_token_type=urn:ietf:params:oauth:token-type:access_token`,
   `scope=orchestration:read orchestration:operate filesystem:read`). It returns `access_token` and the
   granted `scope`. The linked machine grants the asked scopes that the pairing carries, and the pairing
   carries the scopes the local token holds (`PeerClientPairing.ts`, `exchangeBootstrapCredentialForAccessToken`
   in `EnvironmentAuth.ts`), so a scope reaches a linked token only through the local one.
4. Connect to that address as to the local server, with that token.

Tokens are kept in `~/Library/Application Support/T3Notch/linked-environments.json` (0600), each with
the scopes it asked for and got. A token that asked for fewer scopes than `LinkedEnvironment.scopes`
pairs again once, while the local token holds them. The local token's scopes and session are in
`token-info.json` beside it (`Auth`); a token without a matching record counts as lacking scopes and is
replaced at connect, and a replaced session is revoked when its id is recorded. Threads
and projects are keyed `<environmentId>/<id>` (`ChatKey.make`), and each command goes to the socket of
the chat's own environment.

### Which thread is the target

The chat picked in the ⌘K list (`Store.focusedThreadId`, kept in UserDefaults). There is no default;
with none, or once it is archived or deleted, opening the island shows the list. It is also the chat
opened last in T3: a chat opened in T3 becomes the target (`Store.focusLastOpened`, from
`opens.openedAt`), and a chat picked in the island is reported to T3 as opened (`thread.visit`). Two
limits: the target stays while the island holds a draft, selections, a running select mode or a
message on its way, and T3
does not record an open of a chat that it opened less than 10 minutes before, in either direction. The list follows
T3's sidebar order (`packages/client-runtime/src/state/threadSort.ts`): pinned by `pinOrderKey`, then
active by `activeOrderKey`, then settled or snoozed ones by latest activity. Rows mirror
`apps/web/src/components/sidebar/SidebarThreadRow.tsx` (`ThreadRow.swift`).

Every project icon is `ProjectIcon` (`ProjectIcon.swift`), a port of T3's
`apps/web/src/components/ProjectFavicon.tsx`, so the island draws the same icon as T3 for each project:
the icon set in T3 (monogram, emoji or Lucide, in Tailwind 4's 400 shade on the dark island), else the
favicon T3 serves through `assets.createUrl` (`project-favicon`), else T3's monogram of the name in the
colour the name gives (`projectMonogram.ts`, `projectIdentity.ts`). The Lucide icons are the ones T3 ships:
`LucideIcons.swift` is made by `scripts/lucide-icons.mjs` from the lucide-react version in T3's
`pnpm-lock.yaml`; make it again when T3 moves to a newer one. `ProjectIcons` draws the icons off the main
thread when a row first shows them, keeps them for the app's life, keeps favicons on disk with T3's
revision, and asks T3 again after 30 minutes. Nothing runs while no row shows a project.

## Fixing a protocol break

1. Diff `packages/contracts` between `BuildInfo.builtAgainstT3Commit` and the running T3 version.
2. Fix the client against what changed.
3. Update `BuildInfo.swift`.
4. Run `make install` and confirm that the menu bar shows "Connected".

## Select mode

Select mode has two phases. In `hover` the screen is live, the overlays let clicks through, and an event tap
takes the scroll and the left button. The tap also ends the hold when a key goes up, because it sees the keys
in order with the clicks. In `annotate` (after the click) the screens are captured for the picture but stay
live under a dim, so an open island stays in view. The overlay takes the pointer and the keyboard without
making T3 Notch the active app. ⏎ sends nothing: the picture flies to its slot in the island's clip row
(`PanelController.land`), and the `Clip` carries its comment. `Store.send` turns each clip into one image
and one T3 composer `element` record (`PickContext.elementRecord`).

After the click, while the card is up, a scroll over the pick still moves it one level up or down, as on
hover, with the keys up too (`ClipController.scrollAfterPick`); with the keys held or in the mode that
stays, anywhere. Dragged words go up to the smallest level that holds them. A scroll over the card or its
chat list is theirs (`ClipState.cardArea`). The card stays where it was (`ClipState.cardAnchor`) until a
click moves the pick, so the note and its focus stay. The crop and the context come from the pick when it
is sent. `T3Notch --select-scroll <dir>` checks it on the `--select-look` window and saves the card before
and after one scroll.

One selection can hold several picks, with one shared note. Each pick is cut from its own capture and never
from another pick's. When a capture gives no picture, ⏎ sends nothing: the note and the other pictures go to
the island's draft, and its error line says how many are missing (`SelectEnd.missingText`), so ⏎ there sends
the rest. Routing reads the earliest pick (`routeAnchorID`), once, when its capture has ended; when that pick
is removed, the next one takes its place. The send waits for the picks' context for a second each, three at
most (`contextWait`). `T3Notch --select-multi <dir>` checks all this on the `--select-look` window, saves the
picture of each pick to `<dir>/pick-<n>.png`, and makes one capture fail.

Hover and a click outline what they pick, text too: one box with radius 6, and a unit that wraps
over lines (a link, a mention) one outline per line (`ScreenPicker.lines`, the wrapped parts). Only
words dragged over look like a macOS text selection (`TextSelection.swift`, `ClipState.textLines`):
during the drag and for the pick it gives. `TextSelection.fragments` gives each line one row, joins
rows next to each other halfway between them, and adds a little room at the outer edges. The rows
are filled with `NSColor.selectedTextBackgroundColor` and the frozen picture is drawn again over the
color: darken on a light page, lighten on a dark page, chosen by the picture's brightness under the
rows. The shape has no animation, so a drag grows word by word at once.
`T3Notch --select-look <dir>` opens a test window with a light and a dark page (text it draws itself, so
the text comes from OCR), hovers a paragraph, a word, a line, a link and a code span, drags and clicks
on it, saves a shot of each step, prints the look of each (text selection, outline per line or
outline box) and quits.
To test it, run `T3Notch --select --select-dry`. `--select` shows select mode 1.5 s after launch, as if the keys
were held. `--select-dry` makes ⏎ put the selection and the comment in the island and send nothing, and saves the
picture to `$TMPDIR/t3notch-select-check/last.png` (`last-2.png` and on for more picks), so a check can look at it. The island is in the picture
when the selection touches the island's frame (a click in it or a drag over it), and left out otherwise;
the select overlays and the comment card never are. A test copy
started with `open` has its own permissions; one started from a shell uses the shell's.

## The picker

`ScreenPicker` (`Picking/ScreenPicker.swift`) is the one way into picking. Callers use this and nothing else:

- `begin(freeze:accept:textFound:)` and `end()` start and stop a select session (the frozen picture, the
  screen content asked for ahead, the text selected in the app in front).
- `point(at:accept:changed:)`, `pickNow(at:accept:then:)` and `select(region:)` pick. The result is
  `current: Pick?` (frame, label, `source`) and `levels: [Pick]`, smallest first.
- `drag(from:to:)` and `endDrag()` follow a drag. A drag that starts on text selects whole words, from the
  one under the press to the one under the pointer in reading order, as a text selection does (`dragsText`;
  the overlay tints each line). It uses Accessibility text ranges where the element's ranges answer for the
  point (Cocoa text such as TextEdit), and the words read from the picture everywhere else (Safari, whose
  text markers have no reliable word ends, Chromium and Electron, whose ranges answer 0, and pictures).
  The words are the pick (`source` `text`), and the record carries their text (`PickContext.pickedText`,
  `text` in the record, as for an `ocr` pick). A drag that starts elsewhere stays a rectangle.
- `scroll(_:)`, `move(_:)`, `sibling(_:)` and `step(_:)` grow, shrink and step to a sibling.
- `snapshot()` saves the pick (`PickSnapshot`) and `restore(_:)` makes it the live one again.
  `captureForPick(around:)` gives its screens; `clip(of:)`, `context(of:)` and `facts(of:quick:)` give its
  `Clip`, its element record for the send and what routing may know of it.

What is picked is one value, `PickSelection` (`Picking/PickSelection.swift`): the levels, the one shown, and
the dragged words, box or selected text in their place. The live picker holds one (`picked`) and each saved
pick has its own copy. Put a rule about what is picked there, not in the picker or in clip mode.

The sources are private. Each one is a `ChainSource`: it takes the chain the sources before it found and
returns a better one. Their order, timeouts, the tree switches and the merge live in the module. They run one
probe at a time (`ProbeQueue`): only a hover replaces a waiting hover, and every other probe gets its answer.

- Any window can be picked: other apps', the menu bar, menu bar items, the Dock and T3 Notch's own windows
  (the status dot, the settings window). Only the overlays are never picked and never in a picture
  (`hide(_:)`, `forget(_:)`, `OwnOverlays`). Above the normal window layer the window server's hit test
  says whose element is under the point, because such windows can be larger than what they show. T3 Notch's
  own windows there are never asked about through Accessibility: the picker notes on the main thread which
  of them take the pointer (`OwnPointerWindows`), picks the front one, and passes the ones that let clicks
  through (the status dot's drawing). A window over the whole screen whose element at the point is only the
  window itself (Notification Centre while banners show) is passed too, and the window under it is picked.
- Electron apps build their page tree after `AXManualAccessibility`. Chromium browsers and apps on the
  Chromium Embedded Framework (Spotify) reject that and take `AXEnhancedUserInterface`. The picker turns
  that on at the first probe in such an app, asks again while the tree builds (up to about 1 s), and turns
  it off at `end()` if it was off before.
- Text that Accessibility knows wins as the whole element at any size. A long paragraph is one unit.
- Where the tree stops at something coarse (no element, a container of 150x100 pt or more, an image),
  `ImageSource` reads the text in the picture with Vision (`ScreenText.swift`). Text under the pointer gives
  the word, the line and the paragraph or pill around it. These are `ocr` picks, and they carry the text.
- A link is one text unit, and so is another inline unit (a code span, a mention, a label in its own
  color). With the pointer anywhere on it, it wins whole, also when it wraps: a wrapped unit is its line
  fragments (`ElementChain.parts`; `ScreenPicker.lines` gives the overlay one box per line, not one box
  that covers other text), and its text is the whole unit (the full URL). With Accessibility, the unit is the `AXLink`; Chromium gives it one frame
  over both lines, so the fragments come from the picture's words inside that frame. From the picture
  (`TextLayout.inlineUnit`): a word that starts a URL (`http://`, `https://`, `www.`, or holds `://`) runs to
  the next space and on over a wrap when it ends its row and the row below starts with more URL characters
  in the same ink color. Else a run of words in one color unlike the line's text is the unit, over wraps too.
  Lines join into a paragraph when they have an ink color in common (a line that is mostly a link still
  holds some body text). Where the ink has no space, words the fast pass split (a long URL) join again.
  Only where there is no text does it add parts of the picture: the edges near the point joined at six
  distances, and the flat area of one color. A part whose edge cuts a word is dropped. These are `vision` picks.
  The accurate pass over the whole screen runs off the main thread when select mode starts (120 to 210 ms on
  fry). Until it ends, a fast pass reads a 300 pt band of the screen's width around the pointer (11 to 15 ms),
  and the picker asks again when the full text is in. The sent record says `picked_by` (`ax`, `dom`, `ocr`,
  `vision` or `region`), and
  routing keeps it as `pickedBy` in its eval cases (`PickFacts` → `RouteSelection`). Scored on 322
  Accessibility boxes in seven apps: 51% at the first level picked, 72% within the levels, 1.3 ms a pick.
  Vision's subject, saliency and rectangle requests found 0 to 12%. SAM 2.1 tiny (Core ML, Apache-2.0)
  found 52% with its top mask and 64% within its three, at 10.8 ms a pick after a 204 ms encode, but it is
  80 MB: not worth a download for that gain. Callers never branch on `Pick.source`, and the overlay and card code make no Accessibility calls,
no extension calls and no coordinate conversions. A new way of picking is a new `ChainSource` behind
`ScreenPicker`, never a branch in a caller.

`T3Notch --pick-check x,y [x,y ...]` (from `.build/release/`) prints the pick, every level and the windows
at each point (global points, top-left origin), and quits. It takes no event. Like select mode it puts a
click-through overlay over the screens (faintly red, so a picture with red in it has the overlay).
`--pick-dot x,y` adds a small T3 Notch window there under a wider click-through one, as the status dot is, `--pick-shot <file>` saves the frozen picture, and
`--pick-settle` holds the pointer still for 0.8 s at each point. `--pick-context` prints the record a comment
on the last pick would send and the eval case routing would keep. `--pick-drag x,y x,y` drags from one point to
the other and prints the words, one box per line, and their text.

A drag in select mode selects words or a box (`Picking/DragSwitch.swift`, the one place that
decides, with every number in it). A press that moves less than 5 pt is a click. A drag that starts on
text selects words in the text flow: the text block under the press and the blocks joined to it
(`ImageSource.textFlow`: spans overlap, a gap of at most three line heights, no edge in the picture
between them, all in one window; a control or a pill is a flow of its own), and all the text of the
Accessibility container around the press that holds only text (`TextContainer`: the largest
ancestor of paragraphs, headings, list items, links, code spans and list markers in one column,
with no control, image or field; a chat message, an article body, a list). List markers are not
part of the words. A Cocoa text element whose ranges answer the point is the flow when no
container holds more than it. The words stay in the flow, and a pointer outside it counts as its
nearest edge. Prose (a flow of more than one line) becomes a box more than 72 pt above or below or
120 pt beside the flow, and text again back within 36 and 60 pt. A small flow (a control, a
one-line title) keeps tight margins: 28 and 44 pt out, 12 and 20 pt back, so a drag over the next
buttons or down over a card is a box soon. The box starts just outside the start word. The box
key forces a box: Option, or ⌘ while a ⌃⌥ hold keeps Option down. Pressed at the press, the box
starts at the press.
`T3Notch --drag-switch <dir>` checks the rule's numbers, then drags over two test windows as the event
tap gets the events: a page drawn as a picture (two paragraphs, a card with a divider, three
buttons) and a chat message with an Accessibility tree (a paragraph, a one-line paragraph, a list of
three items, a Copy button beside it). It prints PASS or FAIL per case, with the distance where the
card title and the button drags became a box, saves `switch-text.png` (60 pt past the text, still
text), `switch-box.png` and `flow-message.png`, and quits. Each test window first goes to a corner where
nothing covers it (`CheckWindows.swift` compares the screen with the window's own picture, so it sees
notification banners too); with no free corner, the check fails at once and names what covers it.
Select mode's eval (`Picking/SelectCase.swift`, `SelectViz.swift`, `SelectEval.swift`) replays the picker on
frozen screens. Cases hold real screen content, so they live in `~/.local/share/t3-notch/select-eval/`
(mode 700/600), never in the repo. Synthetic cases hold made-up text only, so they live in the repo, in
`scripts/select-eval/`: `--select-synth scripts/select-eval` draws them again (`SelectSynth.swift`), and
`--select-eval scripts/select-eval/*` runs them. `--select-case <dir> [name=x,y[:kind] ...]` saves the main
screen, the Accessibility chain at each point and every element on screen, and `--select-add <dir>
name=x,y[:kind] from=point` adds a point with the chain of another. `--select-expect <dir> name=spec ...` sets
the box each point should pick (`ax:N`, `line`, `word`, `line+N` or `x,y,w,h`, alternatives joined by `|`, an
optional `@iou`), the fragments of a wrapped unit (`parts:B+B`, each `B` a box or `word@x,y`) and its text
(`text:T`, or `text:words@x,y+x,y` for the words read there). `--select-eval [dir ...] [--logic fast]`
prints one table: the source that won, the box, its overlap with the expected box (over the fragments, when
there are some) and the result (pass, cut, small, big, miss, or text when the box passes and the text does
not). A box whose edge runs through a word's ink always fails. `--logic fast` scores the first answer, from
the fast text pass. `--select-inspect <dir> name|x,y ...` prints the text and the pick at points, and
`--select-viz <dir>` draws what each source finds.

## Moving a draft

⌘⏎ in the island's chat list (or a row's right-click) moves the whole draft to that chat
(`PanelController.moveDraft`). `ChatDraft.after` puts the destination's draft first, so nothing is lost and
each selection keeps its place in the text. A routed selection is a move too. `lastMove` keeps what went
over and what the destination held; ⌘Z or the arrow in the title wing (`ui.moveBack`) takes it back while
the destination's draft is as the move left it. Any edit, a send or another chat forgets it, and ⌘Z is
text undo again. A draft with an attachment from T3's own field does not move: the island has no picture
of it.

## The ⌘K search

`Store.pickerRows(query:prior:)` ranks the chats with `ChatSearch.rank`, on an index (`ChatSearch.Index`)
built once per change of the chat list (`shellVersion`), never on a key. Titles, project names and
machine names fold once: case, diacritics, and ø→o, æ→ae, ß→ss, so "bjornstad" finds "Bjørnstad". A
search word matches a title as a whole word, a word's start (worth more the more of the word it covers:
"app" names "App" before "Approve"), initials ("dct"), inside a word (from 3 letters), with one typo (from
4 letters; two from 8), or as letters with gaps (from 4). Words may come in any order; a project name
counts 0.75 of a title, a machine name 0.5. The context adds recency (half at 9 hours, with a long tail),
the active list's state (needs you, working, idle; a settled chat's state does not count), pinned, the chat
in view, the chats picked from the list before (`searchPicks`, keys and counts only), and the router's
prior. The blend: `text = letters / (letters + 3)`, so with one letter the context leads and from about
four letters the match does. The prior and the hand-chosen chat fade faster (`priorAt`: half at one
letter), so from three letters they only break ties and a wrong guess never hides a chat whose name is
typed. With no search the list keeps T3's sidebar order, or with a prior the context's order. Archived
chats come only for a search, after the rest. The weights are `ChatSearch.Weights`, tuned with
`--search-tune` on the tuning split; change them only with the eval.

The router's prior (`RouterPrior`): in select mode the session's scores per place (`RouterSession.prior`,
`onPrior`): the higher of the anchor's chance and the latest note read's, new chats included with their
models added into one, and the note's alone with no capture. It never changes the card's route. Then the
chat chosen by hand or last picked for the same place (`RouteSignals`). The chat list's rows are chats, so
`SearchPrior.make` leaves the new chats' scores out (`SearchPrior.chatScores`). On the island's ⌘K the local guess for the window in front (`Store.offerFrontPrior`,
read off the main thread). Nothing waits for it. A prior that comes while a search is typed waits for the
next key (`PickerState.offerPrior`), so no row moves under the user; with no search it applies at once and
the highlight stays on its chat. Rows carry `hlTitle` and `hlProject` (character ranges), and `ThreadRow`
draws those letters bold (and bright in the project name). A search slower than 5 ms writes a line to the
`keys` log with the time and the chat count only.

## New chats

A new chat in a project has a key like a chat's: `new:<env>/<projectId>` (`ChatKey.newChat`). It can be
`focusedThreadId`, a draft's owner and a move's end, so drafts, ⌘Z and a reload need nothing new. Use
`store.destination` (the focused chat, or a new chat whose project T3 has) where a message goes, and
`targetThreadId` where a real chat is needed (replies, requests, opening in T3). `isDestination`,
`title(of:)` and `canReach` take both kinds.

The chat list adds a "New chat" row (`Store.newChatRow`, drawn by `ThreadRow`) after the chats for each
project whose name the search has; with no search there are none. ⌘N (`showNewChatPicker`, as T3's
`chat.new`) turns the same list into the projects (`PickerState.projects`, rows from
`Store.newChatPickerRows`, drawn by `ThreadRow` as T3's "New thread in..." rows), alone or from the chat
list. The rows are ranked by how likely the new chat belongs to each project (`NewChatRanking.swift`), and
the top one is highlighted. `NewChatRouting` starts with each ⌘N: routing's local guess
(`RouteSignals.quick`, `localGuess`, scored as the session shows it, `NewChatRouter.guess`) on the composer's latest selection,
else on the window in front (`previousApp`, its title read off the main thread), with the chat scores added
up per project (`fold`, per machine). The rest of the mass goes by hints: the window or the draft names the
project (weight 4 each), the routing rules name it (1.5), and 0.5 spread over all. With no signal all are
equal, and the order is the chat in view's project ("Current"), then the latest chat (`Store.newChatOrder`).
Only with a draft or a selection does a call to the decision model run, in the background. Every result goes
to `PickerState.offer`: it moves the rows only before the user's first key or pointer move; after that a
result waits until the search changes. The top row has a quiet mark only when routing alone gives it
the router's sure limit. A pick is not a routing correction: the corrections store maps a selection's place to a
chat, and a ⌘N pick has no selection. ⏎ makes its new-chat key the
focused place. ⎋ goes back to the chats when it came from them, ⌫ in an empty search always (as T3).
Unlike T3, the list opens also with one project or none: with none it says why in one line
(`Store.newChatEmptyReason`: T3 not running, connecting, still loading, or no projects) and fills in as the
projects load, so ⌘N never fails without a word. In peek the island takes no keys, so ⌘N stays the app's in
front. Select mode's comment card has the same ⌘N (`ClipController.showProjects`), from its note field and
from its chat list: the same list, ranking and keys, on the card's own `PickerState`. The card runs its own
`IslandKeyTap` while it is open, so ⌘N never reaches the app in front; only ⌘N opens the projects (⌃N is
"down"). The ranking takes the selection's facts and picture (`reportCapture`) and the note as the draft. A
pick makes the new-chat key the card's chat: the route row says "New chat in <project>" with the project's
icon, the note and the selection stay, and ⏎ sends as before. Each named shortcut that reaches the island (⎋, ⌘ with a key, ⌃J/K/N/P) writes one line in the `keys`
log category (`KeyLog`): handled, passed on, or refused, and why (the window is not key, the tour, the card or
the composer's list has the keys, an input method is composing). Typed text is never logged. Read it with
`/usr/bin/log show --last 10m --predicate 'category == "keys"'`. While the island is open
(not peeking) a key tap (`IslandKeyTap`, on select mode's `EventTap`) hands the island's own shortcuts
(`KeyLog.islandOwns`) to `handleKey` before any app sees them, and keeps the ones it uses from the app
in front: a non-activating panel does not make the app active, and the active app can own a ⌘ key in its
menu (⌘N for a new window). Typing and other keys pass untouched; the tap is off while the island is closed
(`--idle-check` fails otherwise). A pinned island you left for another app takes no keys. The `island` log
says who has the keyboard at each open, 0.3 s later and at each change of the panel's key state, and a close
names the app that took over. `T3Notch --composer-live projects` prints, read-only,
what ⌘N lists on the real servers per machine from the first moment after the start, and the ranking.
With `--shot <folder>` it also draws the ⌘N rows and the ⌘K rows with the real project icons there, and
prints each project's name with the icon it shows (favicon, Lucide, monogram). Nothing is made in T3 before the send:
`Store.send` to a new-chat key calls `launchChat`, which stores the pictures with a new thread id (as T3's
composer does), builds the message with `messageParts` (the same as a send to a chat) and calls
`orchestration.launchThread` on the project's own server (so a linked environment works too, with its
`orchestration:operate` token). The model, runtime mode and workspace are the project's defaults
(`projectSetting` follows T3's `resolveProjectSettings`): the project's override, then the project row
until `projectSettingsFolded`, then the server's. The chat starts in the project's folder unless the project
starts chats in a worktree; then from the checked-out branch (`vcs.refreshStatus`). T3's other choices for
an outside start (a fallback model when the default's usage is used up, a disabled provider) are not
copied. After T3 accepts, the island waits up to 3 s for T3 to list the chat and then focuses it.

Routing offers new chats only when the user's rules name a project (`Store.routeNewChats`, `NewChatOptions.make`: the project's
name as a whole word, at most 8). They go after the chats as `new%02d` options with the line `NEW CHAT in
project: <name>`, and the built-in instruction gets `Routing.newChatsNote`, which lets the model pick one
only when the rules ask. With no rules, or rules that name no project, the request is the same as without
this feature; keep it so. A new-chat answer is a destination key like any other, so the card, ⇥ and ⌘Z need
nothing new. Rules decide work against personal: the model cannot tell them apart without them, and a
fixed "new chat when unsure" fallback sent ambiguous chat cases and every work case to one project.

Rules can name a model and effort for new chats (`NewChatOptions.ruleModels`): a model counts when its name, short
name, slug or one of T3's aliases is a whole word in the rules, and an effort when the same sentence says
`<effort> effort` or `effort <effort>`. Only models from `server.getConfig` (`Store.providers(of:)`,
cached 5 minutes, loaded when each environment connects; `loadRouteModels` matches the rules off the main
thread into `ruleModelCache`) that are ready and not legacy, at most 3. Each
named project then also gets one option per model, keyed `new:<env>/<projectId>~<n>`, with `| model:
<label>` on its line, and the base option says `| the project's default model`; the instruction gets
`Routing.modelsNote`. `RouteAnswer.foldingModels` adds the scores of one project's options into one place
and keeps the best option in `answer.model`, so nothing after the call sees a `~` key. When the selection
lands there unchanged, `RouterSession.landed` gives the model and `Store.routeLanded` puts it in `store.newChatModels`; `launchChat` checks
it against `server.getConfig` again (`Store.offered`) and else uses the project's default. With no model
in the rules, the request is the same as without this feature; keep it so.

## Changing settings

Use `t3notch` (README, "For agents"): `t3notch settings`, `settings get <key>`, `settings set <key>
<value>`, `settings reset <key>`. It is the app's own binary: `T3NOTCH_CLI` set, or a first argument of
`settings`, makes `SettingsCLI.runIfAsked` run it as the CLI before the app starts. It writes the defaults
of the bundle it runs from, so `~/.local/bin/t3notch` changes the copy that installed it (`t3notch` names
it). After a write it posts `<bundle id>.settingsChanged`; `settingChangedOutside` in `main.swift` binds
the global shortcuts again (and puts back the old value if a key is taken), shows or hides the dot, drops
the cached key and refreshes an open settings window. Other settings are read where they are used.

Check it without touching the installed copies: copy `T3 Notch Dev.app` to a scratch folder, set a new
`CFBundleIdentifier` with `plutil -replace`, sign it ad hoc and run `"<copy>/Contents/MacOS/T3Notch"
settings ...`. Delete its defaults domain when done. Never put a real key on the command line; test
`routeKey` with a dummy value on stdin and reset it.

## Checking routing

`T3Notch --route-check scripts/route-check/cases.json [--route-repeat N] [--route-detail low|high]
[--route-model id] [--route-rules file]` (from `.build/release/`) runs the cases against fake chats and prints each decision,
the top probabilities, the time and a summary with the cost. It starts no island and never connects to T3.
It reads the key from `T3NOTCH_ROUTE_KEY`, else from the Keychain. The fake pictures come from
`scripts/route-check/make-shots.py`. Never put real screens or chats in the cases.
`scripts/route-check/new-chat.json` with `--route-rules scripts/route-check/new-chat-rules.txt` checks new
chats on cases where no chat fits; the two `new-chat` cases in `cases.json` need the same rules.
`scripts/route-check/new-chat-models.json` holds the same cases with fake `"providers"` and model rules;
each case's `"expectModel"` is the model its new chat should get.

Each call's time is split into steps (`RouteTiming`): `prep` (the request body), `dns`, `conn` (TCP and TLS),
`send`, `wait` (the provider) and `recv`, and whether the connection was new or reused. The app logs the same
for each call, after `picture N ms after the pick` and `warm-up N ms` lines (`log stream --predicate
'subsystem == "dev.t3notch.app.dev" && category == "route"'`). The provider keeps a picture it has seen for
at least 40 minutes and answers it in about 270 ms, so a second run with the same pictures measures the
cache, not real use: change `--route-quality` (0.71, 0.73, ...) for each latency run. Latency flags:
`--route-cold` (a new connection for each case), `--route-warm` (the warm-up first), `--route-ab` (both in
turn, `--route-ab-start warm` to swap), `--route-gap S`, `--route-side N`, `--route-quality Q`, `--route-pad N`
(made-up chats up to N) and `--route-cases "a|b"`. The provider's time varies by hundreds of ms from minute to
minute, so compare settings in one run (as `--route-ab` does), not in runs one after the other.

The `route` log also says, per select, what routing decided and what came of it, with ids and counts
only (no title, note or screen content): `session` (candidates, how many have a message, settled,
opened and active in the last hour) or `no routing for this select: <why>`; `messages N of M`; for each
call `pick=lastOpened|<id> p lastOpenedP lastOpenedRank options card=move|suggest|stay|below-suggest`;
`card moved|suggested|nothing`; `card held pick= over pick=` when a later answer did not beat the
shown one by `RouterRules.holdMargin` (`RouterRules.hold`: the card keeps it, and the selection lands there);
`chosen by hand: cycle|list|tab`; `select ended with no send`; the `verdict` with its destination; and
`landed accepted|chosen|corrected`.

To score routing on your own past selections, run `python3 -I scripts/route-eval/generate.py`, then
`scripts/route-eval/run.sh`; it prints the difference to the previous run. The cases are private and live
in `~/.local/share/t3-notch/route-eval/`, never in the repo (see `scripts/route-eval/README.md`).
`scripts/route-eval/compare.py` compares variants by the tune and held-out half, and `signals.py` says how
often each signal is present and right.

`T3Notch --store-route-key` saves the key it reads on stdin to the app's Keychain entry and quits, so a key
can go to a Mac over ssh without showing it. Run it from the installed app's binary, so the Keychain entry
trusts that app. `--has-route-key` says if one is saved.

## Checking the question card

`T3Notch --question [kind]` (from `.build/release/`) opens the island on a fake chat that waits on a
question. It never connects to T3 and sends nothing: the answers or the decision are printed to stdout and the
card goes. Kinds: `text` (text only), `single` (options, one choice), `multi` (a multi-select that is not
required), `three` (three questions of mixed kinds, the default), `long` (a long title and many options) and
`approval`. `--question-fail` makes every send of answers fail, for the "Not sent" state. `--question-slow`
times it as T3 does: the question's item comes 2.5 s after the request (it comes on the chat's own stream, so in
T3 it can come late, for example after a switch to the chat), and the chat stops waiting 1 s after the answers
went. The card must take the keys when its item comes, and keep its answers until the chat stops waiting. Unsent answers go to
`$TMPDIR/t3notch-question-check/answers.json`, so a relaunch with the same kind shows them again; delete the
folder to start clean. Quit the copy after each check. The fake chat has two quiet chats beside it, so the chat lists have rows.

## Checking the composer

`T3Notch --composer-menu [at|skill|slash|mention|newchat|hash|commands|model|projects]` (from `.build/release/`, in the checkout: the file
rows are its files) opens the island on a fake store with the message field focused and the mention list
open on fake chats, projects, skills and commands. It never connects to T3 and sends nothing. `slash` also
prints the list mid-message and with T3's skills option off; `mention` types older `@path` mentions and
counts the chips; `newchat` sends to a new chat in the fake project and prints its `$`, `/` and `@`
rows. `hash` lists fake pull requests for `#`, a number and words; `commands` runs `/clear`, `/btw` and
an empty `/side`; `model` steps into `/model`'s list, backs out with ⎋ and takes a model; `projects`
runs the ⌘N picker's keys (⌘K, ⌘N, ⎋, ⌃N, ⌃P, ⌫, a search, ⏎) and prints the list after each, and with
`--composer-shot <folder>` saves a picture of each state there. The chat
commands print what the island would dispatch, and nothing leaves the app. Add `--composer-pick` to take the highlighted item, `--composer-keys` to post a key
sequence (↓, ⌃N, ↑, ⎋, Tab, ⌫, ⌘Z) and print the draft after each key, and `--composer-shot <png>` to
save the island once the list is at rest, with `screencapture` (glass and all; without Screen Recording
it saves the island's own drawing, which has no glass).
`--composer-payload` prints a draft with every kind of reference (a `#` pull request too), the chips the
field finds, and the command that a send would dispatch, with its context records, then a fresh-session
command and the `/side`, `/clear` and `#` parsers on hard cases; then it exits. Quit the copy after each check.

`projects.searchEntries` needs `filesystem:read` (`RpcAuthorization.ts` in T3; `/api/auth/session` lists
it under `permissions`, not `scopes`). When a machine refuses it, `ComposerCandidates` pairs again once,
then shows a quiet "Files need a new pairing" row. Other failures are tried again on the next key: a chat
whose worktree is gone (`workspace_root_not_found`) searches its project's folder. A local project falls
back to `git ls-files`. A bare `@` also lists projects and machines, so the list never stays shut.

`T3Notch --composer-live at [query] [--chat <thread id>] [--machine <name>]` runs that `@` path against
the real servers with the saved tokens (`projects` in place of `at`: what ⌘N lists, see New chats), read-only (`Store.readOnly`: no new token, no pairing, no writes),
and quits. It prints the scopes each server grants, the chat's machine and folder, the `composer` log
lines, and the rows by kind: a count and the first title. Run it from inside the installed app
(`Contents/MacOS/T3Notch`) to use the island's chat; it does not touch the running copy. The app logs the
same lines under the `composer` category.

## Recording the demo

`T3Notch --demo --demo-shots <dir>` (from `.build/release/`) runs a scripted tour on a fake desktop with fake
chats, showing each shortcut as keycaps bottom-right, saves stills to `<dir>`, and quits (~41s). It never
connects to T3. Quit the installed app first, record the screen meanwhile (`screencapture -v -V 46 demo.mov`),
then trim to the fake desktop and encode `docs/demo.mp4` and `docs/demo.gif`. The script is in `Demo.swift`.
