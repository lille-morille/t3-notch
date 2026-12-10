# Routing eval from your own chats

`scripts/route-check` checks routing with fake chats. This eval checks it with real ones: your own
messages in T3 Code that carried a screen selection into a known chat. That chat is the right answer.

## Commands

Write the privacy rules once (see *Dropped: privacy*), then make the cases (reads T3's data,
sends nothing):

```sh
python3 -I scripts/route-eval/generate.py
```

Run them once and score the run (paid calls, about $0.0002 each):

```sh
T3NOTCH_ROUTE_KEY=... scripts/route-eval/run.sh
```

Without `T3NOTCH_ROUTE_KEY`, the key comes from the Keychain, as for `--route-check`. Extra arguments
go to the runner, for example `--route-model <id>` or `--route-detail low`. Each chat's last three
messages always go, as in the app. Each run prints the difference to the
run before it, so you can see what a prompt, limit or model change did.

Variants (set `ROUTE_EVAL_LABEL=name` so each keeps its own result files):

- `--route-without element,path,folder,port,message,messages`: leave out the selected element, the page
  path, each chat's folder, the page's port (the app sent no port before 2026-12-07), each chat's last
  message, or the two messages before it.
- `--route-with hosts,served,ocr`: send what the app does not: the `host:port` addresses a chat's messages
  named, the ports its commands named, and the text on the screen (Vision on this Mac, `ocr.swift`).
- `--route-signals port,file,t3window,lastPick`: send these case signals as chat evidence.
- `--route-instructions FILE`: other instructions for the question.
- `--route-only TAG`: only the cases with that tag, such as `split:tune`, `pinned`, `twin` or `sig:linked`.
- `ROUTE_EVAL_CASES=FILE`: another case file, such as the one `collect.py` makes from what the app learned.

### What the app learned

The app keeps each landed selection, each send and each reported wrong route in the same private folder
(`learned/`, `sends/`, `failures/`; see the main README, *For agents*). Merge them into one case file and run
it (a failure replaces the learned case of the same selection; a failure with no known right chat expects
`not:<chat>`, which scores as right when the selection goes anywhere else):

```sh
python3 -I scripts/route-eval/collect.py [--only learned|failures] [--kind corrected]
ROUTE_EVAL_CASES=~/.local/share/t3-notch/route-eval/collected.json scripts/route-eval/run.sh
```

Then compare them, by the tune half and the held-out half:

```sh
python3 -I scripts/route-eval/compare.py ~/.local/share/t3-notch/route-eval/cases.json \
  ~/.local/share/t3-notch/route-eval/results/*-a.json ~/.local/share/t3-notch/route-eval/results/*-b.json \
  [--rule t3window,port] [--suggest [--limits 0.2,0.25,0.3]]
```

`--rule` puts a hard match before the model (a signal that names exactly one chat answers at once);
`--suggest` prints how often a suggestion chip would point at the right chat, per limit (`--limits`
sets them).
`python3 -I scripts/route-eval/signals.py` prints how often each signal is present and right.

## Where the files are

Everything private is outside the repository, in `~/.local/share/t3-notch/route-eval/` (mode 700,
files 600; set `T3NOTCH_ROUTE_EVAL_DIR` to move it):

- `rules.json`: what counts as your employer's work (you write it; it is private).
- `cases.json`: the cases, in the `--route-check` format, with a chat list per case.
- `shots/`: the pictures, at most 768 px on the longest side, as the app sends them.
- `summary.json`: how many messages there were, and how many were dropped or skipped, by rule.
- `results/<time>.json`, `.log`, `.meta`: each run's records (`--route-out`), its output, and the
  commit, the cases' hash and the arguments.

Never copy a case, a picture, a chat title or a comment into the repository, a commit or an issue.

## How a case is made

`generate.py` opens T3's database (`~/.t3/userdata/statev2.sqlite`) read-only and finds your
messages with a picture:

| Source | How it is told apart | What it knows |
| --- | --- | --- |
| `notch` | `selection-1.png` and an `element` record per selection | app, window, page address, comment |
| `notch-old` | `selection-1-window.png` and a `<selected-ui>` block (to 2026-11-26) | app, window, page address; the close-up is the picture |
| `notch-bare` | `selection-1.png` with no record | comment only |
| `snapshot` | a picture whose source is T3's `snap-shot` | app and window; the message is the comment |
| `paste` | any other picture | the message is the comment |
| `phone` | `selection-1.png` and an element record whose page is `iPhone · …` (T3 Capture) | screen title, detected address, the phone's text recognition |

The comment of a `notch` case is the quoted text after the first selection's chips; T3 Notch writes
it there. The rest of the message was typed later, so routing never saw it. T3's stand-in text for a
message that is only pictures ("[User attached one or more files without additional text. ...]") is
not a comment.

The chat list is rebuilt as it was just before the message: the top-level chats that existed then
and were not archived or deleted yet, with their project and branch, the time of their last
activity then (your messages and the agent's runs), and "Working" when a run was going on. The time
it was last opened is taken as the time of your last message in it then; T3 keeps no history of
opens. The list holds the last opened chat and the 29 most recent others, as the app's does.

Each message makes a `move` case: one of the five most recent other chats is marked LAST OPENED (a
seeded draw), so routing must move the selection to be right. About a third of the messages also
make a `stay` case, where the right chat is the last opened one. Option keys are shuffled per case.

Each case also records **signals**, from what was true just before the message:

- `port`: the chats whose user or agent messages of the last 2 days named the page's port (`:4366`,
  `port 4366`), and the chats whose commands did (`command`; the app cannot search commands);
- `file`: the same for the last two parts of the selected element's source file;
- `t3window`: the chat a T3 Code window showed, by its title `Project / Chat`;
- `lastPick`: the chat that got the last selection from the same page (host, port and path) or window
  in the last 7 days;
- `linked`: the chats whose latest message, at most 60 minutes old, links to the page's host and port
  (a real host: with a dot or a port);
- `host`: the chats whose messages named the page's `host:port` address (the same port, and the same
  host, a local one, or a short name such as `fry` for `fry.example.ts.net`), from the messages of the
  last 2 days and of the last 10 user turns, as T3 sends them (`--host-turns`). A `name.ts:1234` with a
  source file's extension is a file and line, not an address. The app takes one such chat as a hard match;
- `served`: the chats whose commands named the page's port, and `projectName`: the chats in a project
  whose name is in the window title, address, element or screen text. Measured only (see *Metadata*);
- `appPick`, `worktree`, `pullRequest`: recorded for measuring only (the chat that got the last selection
  from the same app; a chat's branch or worktree folder on screen; a chat's pull request as the page).
  The app sends none of them (see *Learning and new signals*).

The port and file searches drop markdown link targets, as T3's own search does (`[card](http://…:5173)`
is found by "card", not by the port). Each signal also tags its case `sig:<name>`, so
`--route-only sig:linked` runs only the cases where it is present.

Messages from before about 2026-11-26 have no page element record, so `port` and `file` are rare in
old cases; new messages give them.

A fixed half of the messages is `split:tune`, the other `split:test` (by a hash of the message).

Each chat also carries its last three messages (`messages`), its addresses (`hosts`) and its served
ports (`served`), and each case the text Vision reads on its picture (`ocr`, at most 300 characters,
as the phone's `screen_ocr_excerpt`; cached in `ocr-cache.json`).

Two classes guard routing, each scored on its own line (`score.py`, `compare.py`):

- `class:obvious`: the right chat is plain to see and was active in the 3 hours before: a T3 Code
  window shows it (`obvious:t3window`), one active chat named the page's address (`obvious:host`), or
  the capture names its project (`obvious:project`). Routing must land there.
- `class:tempting`: another chat looks right but is not: it named the page's port (`tempting:port`), or
  shares rare words with the capture (`tempting:words`), and it is settled or quiet. The card must not
  show it. `--tempting-cases` (default 80) caps how many such captures make cases.

`--include-cases FILE` keeps every case of an earlier set, so a set made again still compares.

Tags: `move` or `stay`; `comment` or `no-comment`; `chats<=10`, `chats11-20` or `chats21-30`;
`same-project` or `other-project` (the right chat and the last opened one; `self` in a stay case);
`src:<source>`; `app` or `no-app`; `renamed-title` when the right chat's title was renamed (it may
have changed after the message).

### Skipped: the list cannot be rebuilt honestly

- The message started its chat: the chat did not exist to route to, and its title came from it.
- A chat that existed then was deleted later and was less than 24 hours old: T3 keeps nothing of a
  deleted chat but its title, so its place in the list is unknown.
- The right chat is not among the 30 chats the app would send.

### Dropped: privacy

Only your personal projects give cases. What counts as your employer's work is private, so it is in
`rules.json`, not here. Each value is a regular expression, case ignored:

```json
{
  "workRoot": "folders of work projects",
  "workTitle": "titles of work projects",
  "workRemote": "git remotes of work repositories",
  "workWords": "words in an app, window, page host or comment that mean work",
  "unsureRoot": "project folders that cannot be told apart",
  "testsOnWork": "folders of personal tools that are tried out on work apps"
}
```

`workRoot` or `workRemote` is required. A case is dropped when:

- its chat's project is work, by folder, title or git remote (a work repository can sit outside the
  work folder);
- its project cannot be told apart (no project, temporary folders, or `unsureRoot`);
- its project is a personal tool tried out on work apps (`testsOnWork`), whose pictures often show them;
- its app, window title, page host or comment has a `workWords` match;
- its picture's app or page is a password manager, a bank, mail or a messaging app.

Work chats stay in the lists as distractors, as the app sends their titles in normal use, but their
last messages are never written.

## Pinned cases

`pinned.json` in the private folder lists cases you reported, made even when the privacy rules would drop
them (you asked to send them):

```json
[{"message": "<message id>", "at": "<selection time, ISO>", "expect": "<thread id or title>",
  "lastOpened": "<thread id or title>", "crop": [x, y, width, height], "suffix": "-live", "note": "..."}]
```

`at`, `crop`, `suffix` and `note` are optional. `crop` cuts the picture to what routing saw (the
inside of the outline on the picture the chat got), and `suffix` names that second case.

`"expect": "new:<project title>"` means no chat fits: the right answer is a new chat in that project.
The case's `expect` is then `new:<project title>` too, tagged `new-chat` and `expect-fail`. Until the
router can offer a new chat, such a case scores as left alone or wrong; once it can, its answer for a
new chat must be the choice key `new:<project title>` to score as right. `compare.py` keeps
`expect-fail` cases out of its half tables.

## Scoring

`score.py` scores the early call alone and the app's flow: the router session's own landing (the
`final` stage, since 2026-12-10; older runs: the early call, then the call with the comment when the
early one was below 0.9):

- **right**: the selection lands in the right chat;
- **wrong**: it moved to another wrong chat;
- **left alone**: it stayed on the last opened chat, but another was right;
- **moved off**: it moved although the last opened chat was right.

Then the two classes, by half, for the early call and the app's flow: `class:obvious` landed right
and shown right (moved there or suggested), and the wrong suggestion rate: the cases where the card
shows a chat that is not the right one, of all cases and of `class:tempting`. It also prints the
outcome by tag, the top probabilities, what a 0.3 suggestion limit would do, a sweep
of the move limit, and the time per call.

## Limits

- The picture of a current `notch` case is the selection with what is around it, as it was sent to
  the chat. Routing gets the selection alone, so these cases may be a little easier than in the app.
- Titles and branches are today's. Times opened are guessed from your messages.
- Pasted pictures have no app, so only their project and comment are checked before they are sent.

## Signals and variants (2026-12-07)

144 cases (105 move, 39 stay; 2 pinned), 25 fake. Each variant changes one thing from the app as it was
(no element, path, folder or port). Right of all cases, then by half:

| Variant | right (all) | tune | held-out | stay right | pinned (full / as routed) |
| --- | --- | --- | --- | --- | --- |
| app as it was | 74 | 40/80 | 34/64 | 36/39 | 0.75 / left alone 0.49 |
| + port | 74 | 40/80 | 34/64 | 36/39 | 0.64 / left alone 0.34 |
| + port, element and path | 73 | 40/80 | 33/64 | 36/39 | 0.87 / 0.90 |
| + folder | 76 | 41/80 | 35/64 | 36/39 | left alone 0.56 / 0.49 |
| no LAST OPENED preference | 73 | 41/80 | 32/64 | 36/39 | 0.63 / left alone 0.41 |
| + evidence | 80 | 45/80 | 35/64 | 36/39 | 0.96 / 0.88 |
| + last messages | 100 | 54/80 | 46/64 | 37/39 | 0.69 / left alone 0.44 |
| element, path, port, evidence (the app now) | 79 | 44/80 | 35/64 | 36/39 | 0.95 / 0.97 |
| the app now + last messages | 102 | 57/80 | 45/64 | 37/39 | 0.98 / 0.95 |

The T3 Code window signal named the right chat in 13 of 13 cases, so it is a hard match in the app. A
port or file named the right chat in 2 of 2 cases, but in one message left out for privacy a port pointed
at two other chats; so they are evidence, not a rule. The last selection from a page was right in 17 of
20 cases (wrong in stay cases), so it is evidence too.

## First run (2026-12-07, `google/gemini-decision-1`, limit 0.6)

449 messages with a picture; 105 gave 144 cases (104 move, 40 stay). 250 calls, about $0.00025 each.

| | n | right | wrong | left alone | moved off |
| --- | --- | --- | --- | --- | --- |
| App flow, all | 144 | 73 | 12 | 56 | 3 |
| App flow, move | 104 | 36 | 12 | 56 | 0 |
| App flow, stay | 40 | 37 | 0 | 0 | 3 |
| Early call only, move | 104 | 31 | 9 | 64 | 0 |

Most misses are left alone: the router stays on the last opened chat. The early call took a median
559 ms (p90 896 ms), the call with the comment a median 297 ms.

## Learning and new signals (2026-12-07)

146 cases (one pinned misroute added), 25 fake. Each signal was measured against the app flow before it;
a signal that did not raise the score is not in the app (`RouteCaseSignals.inApp`).

| Signal | cases present | right chat named | effect in the eval | in the app |
| --- | --- | --- | --- | --- |
| `corrected` | 0 (new) | - | cannot be measured on old messages; it is the user's own move | yes |
| `linked` | 6 | 5 | the pinned misroute went from wrong to right; no other case changed | yes |
| `appPick` | 27 (3 without a `lastPick`) | 22 | 25 of 27 right with and without it | no |
| `worktree`, `pullRequest` | 0 | - | never present | no |

The app flow went from 102 to 103 right of 146 (5 wrong, 36 left alone, 2 moved off). The fake set stayed at
23 right, 0 wrong, 2 left alone.

The misroute: a selection on a dev server went to the chat that got the last selection from the same page,
hours before. The right chat's latest message, two minutes old, asked to open that page, but its link was a
markdown link, which T3's search does not see by port. With `linked`, and a fresh link outweighing the last
selection, the replay picks the right chat (0.71, then 0.68 with the comment), twice in a row.

## Speed: a guess at once, and no call when the evidence is sure (2026-12-07)

The card shows a first guess from the evidence that needs no search, the moment the selection is made.
After the searches, a guess is sure when a fresh link or the last selection names one chat and no other
signal names another (a correction or a lone port is not sure). A sure guess skips the call. Measure it on
a finished run, with no new calls:

```sh
.build/release/T3Notch --route-local-guess ~/.local/share/t3-notch/route-eval/cases.json > guess.json
python3 -I scripts/route-eval/speed.py ~/.local/share/t3-notch/route-eval/cases.json \
  ~/.local/share/t3-notch/route-eval/results/<run>.json guess.json
```

On the 146 cases (the run of *Learning and new signals*):

| | before | now |
| --- | --- | --- |
| cases with no call | 13 (9%, the T3 Code window) | 24 (16%) |
| right, wrong, left alone, moved off | 103, 5, 36, 2 | 104, 5, 35, 2 |
| sure guesses that were right | 13/13 | 24/24 (the model's sure answers: 0.94) |
| a guess on the card at once | 0 | 26 cases, 25 of them right |
| first chat on the card, in those 26 | median 304 ms (the early call) | at once, no network |

A first rule let a fresh link outweigh a last selection that named another chat; it moved one case to a
wrong chat. Signals that disagree now go to the model. The fake set has no signals, so nothing changed
there. The times have no search time and no time on a real screen.


## The app sent no last messages (2026-12-09)

T3's shell rows carry `latestVisibleMessage: null`: the thread detail owns the message bodies. The app
read each chat's last message from that field, so from at least 2026-12-07 it sent none, while the eval
cases had them. The model then saw titles, projects and branches only, kept the LAST OPENED chat in
almost every pick, and the `linked` signal never fired. The send log of one Mac showed 0 of 30
candidates with a message in each of 26 sends, and about 2,600 input tokens per call, as in the eval
run with `--route-without message`.

The app now reads each candidate's latest message with `orchestration.getThreadProjection` and only its
messages (`RouteMessages`), at the select start, once per change of the chat. On a real server it read 30
of 30 in 160 to 410 ms, and 29 of 30 equal what `generate.py` reads from T3's database; the one other was
a T3 notification, which both now skip. The cases were made again with that rule: 177 cases (135 move,
42 stay), the 146 earlier ones and 31 new ones.

App flow, `--route-signals port,file,t3window,lastPick,corrected` and `--route-without folder,message`
(before: what the app sent) against `--route-without folder` and `linked` added (after):

| | right | wrong | left alone | moved off | tune | held-out | input tokens |
| --- | --- | --- | --- | --- | --- | --- | --- |
| before | 89 | 13 | 71 | 4 | 49/98 | 40/79 | 2,606 |
| after | 110 | 8 | 56 | 3 | 61/98 | 49/79 | 3,413 |

On the 146 earlier cases the same two gave 79 and 103 right; the commit the eval was last scored at
(`3f9b845`) gave 102 with messages, so nothing else in routing changed. Ten cases got worse with the
messages, and stayed worse in three more runs each (0 of 30 right, against 15 of 30 before). Most of
them pick a chat whose last message shares a word with the comment, twice a settled chat from 6 to 30
hours before.

Two follow-ups, each against the run with messages (110 right, 8 wrong):

| Variant | right | wrong | tune | held-out |
| --- | --- | --- | --- | --- |
| no message for settled chats (`--route-without folder,settledMessage`) | 116 | 9 | 67/98 | 49/79 |
| an instruction that says what the last message and settled mean | 114 | 11 | 65/98 | 49/79 |

Neither raised the held-out half, and both made more cases wrong, so the app has neither. One Mac's
send log had 1 of 25 selections go to a settled chat, which the first would make harder.

## Metadata (2026-12-09)

Which facts help routing, from T3 Capture on the phone and the Mac. Case set made 2026-12-09: 232 cases
(137 move, 95 stay; 10 from the phone), 22 `class:obvious` and 80 `class:tempting`; Vision read text
on 218 pictures. App flow, `--route-signals port,file,t3window,lastPick,corrected,linked` and
`--route-without folder`, each variant one change from the app as it was (base). Right of 127 tune and
104 held-out cases; wrong: the card shows a wrong chat (moved or suggested), of all and of tempting:

| Variant | tune | held-out | wrong (tune / held-out) | tempting wrong | obvious right | input tokens |
| --- | --- | --- | --- | --- | --- | --- |
| base | 87 | 73 | 20 / 20 | 6/41 / 8/39 | 7/11 / 11/11 | 3,442 |
| + last 3 messages | 95 | 77 | 20 / 18 | 5/41 / 8/39 | 8/11 / 11/11 | 4,586 |
| + addresses and served ports | 90 | 77 | 18 / 17 | 5/41 / 6/39 | 9/11 / 11/11 | 3,893 |
| + screen text (Vision) | 89 | 74 | 23 / 19 | 7/41 / 8/39 | 7/11 / 11/11 | 3,506 |
| + messages, addresses, served | 96 | 78 | 19 / 16 | 5/41 / 7/39 | 9/11 / 11/11 | 5,047 |
| + messages, addresses | 96 | 77 | 24 / 19 | 7/41 / 7/39 | 9/11 / 11/11 | 4,822 |
| + all four | 99 | 77 | 19 / 13 | 5/41 / 6/39 | 9/11 / 11/11 | 5,099 |

Runs again of base and of messages, addresses and served gave the same numbers within one case.

What the app can read: T3 sends a chat's messages of the last 10 user turns or fewer
(`getThreadProjection` prunes the rest), and commands only with all turn items (median 2 MB a chat,
184 MB for 30 chats), which `orchestration.searchThreads` does not search. So `served` cannot come at
no cost, and the addresses come from fewer messages than above. Made again with that rule (and with
file-and-line matches left out): 242 cases, the 232 and 10 new ones, 129 tune and 112 held-out:

| Variant | tune | held-out | wrong (tune / held-out) | tempting wrong |
| --- | --- | --- | --- | --- |
| last 3 messages | 92 | 83 | 21 / 18 | 6/42 / 7/43 |
| + addresses, 10 user turns | 91 | 87 | 23 / 18 | 7/42 / 7/43 |
| + addresses, 3 user turns | 93 | 83 | 23 / 18 | 7/42 / 8/43 |

Kept:

- **The last three messages** of each chat (`RouteMessages`, the same read as the last one): held-out
  73 to 77, fewer wrong cards (20 to 18), no class worse. 23 of 25 real chats gave the same three as
  the eval; T3 sent only two in the others. It fixes 2 of the 10 cases that got worse with the last
  message (below), the move case of the phone capture that started this (a sign-in page on a dev server), and 2 of the 10 phone cases.
- **One chat naming the page's address** as a hard match (`host` in `localGuess`), after the T3 Code
  window: right whenever it fired (6 of 6, 2 of 2 with T3's turns). With the window first, the hard
  matches were right in 26 of 26 and 22 of 22 cases; no held-out answer changed (the model mostly
  found those chats too), and 1 or 2 tune cases more were right. It answers with no call.

Dropped:

- Addresses per chat as a prompt line: up to 4 more held-out cases right with 10 turns, none with 3,
  and more wrong cards on tune in both; T3 often sends fewer turns.
- Served ports: they gave most of the gain of the addresses, but need the commands, which T3 does not
  send at no cost.
- Screen text from Vision: held-out 73 to 74, more wrong cards on tune (20 to 23); the model already
  has the picture. With the other three it lowered held-out wrong cards (16 to 13) but not the right
  count (78 to 77).
- A project name in the capture as a hard match: right in 7 of 19 where it fired; right answers fell
  from 111 to 103 and wrong cards rose from 29 to 38 on the earlier run.

Recency and the active state go in every variant (opened, last activity, `Working` or settled). The
10 cases that got worse with the last message were wrong in base too: they are hard cases, not a
recency problem. Messages fixed 2 of them; addresses and screen text none.


## Typing (2026-12-10)

The phone re-routed on every pause in the draft, so the chat it showed changed while Henrik typed,
often from the right one to a wrong one. The Mac's `route` log on leela showed no such change: 85
sessions, 83 with no change of the card after the pick, 2 with one change at the pick. The rule now
lives in the router module (`RouterSession`), for both apps.

The typing replay types each case's comment again, word by word, and counts what the card shows:

```sh
# Once: the answer without the comment and for each prefix (paid, about 15 calls a case). The file
# holds comment text: keep it in the private eval folder.
T3NOTCH_ROUTE_KEY=... .build/release/T3Notch --route-replay-collect "$dir/cases.json" \
  --route-replay-answers "$dir/typing-answers.json" --route-without folder \
  --route-signals port,file,t3window,lastPick,corrected,linked
# Then as often as you like, with no calls: the rules side by side.
.build/release/T3Notch --route-replay "$dir/cases.json" --route-replay-answers "$dir/typing-answers.json" \
  --route-only split:test [--route-replay-grid] [same flags]
```

`word` typing rests after each word (each of the first 12 words, then every 4th: the most reads),
`pause` only after a comma or a sentence's end and at the end. `R→W`: the card went from the right
chat to a wrong one; `changes`: all its changes after the anchor, the landing at ⏎ included. Rules:
`raw` shows each answer (the phone), `hold` keeps the card unless an answer beats it by 0.15, `mac`
reads the comment only at ⏎ (the Mac before), `stable` is the session's rule.

138 of the 205 cases with a comment have all their answers (the key's monthly limit stopped the rest).
Tuned on `split:tune` (66 cases), reported on `split:test` (72 cases):

| test, 72 cases | final right | R→W (cases) | changes per case |
|---|---|---|---|
| word typing, raw (phone) | 54 | 26 (13) | 2.54 |
| word typing, hold 0.15 | 54 | 26 (13) | 1.96 |
| word typing, stable | 59 | 0 | 0.17 |
| pause typing, raw (phone) | 54 | 7 (7) | 0.51 |
| pause typing, hold 0.15 | 55 | 6 (6) | 0.49 |
| pause typing, mac (⏎ only) | 54 | 2 (2) | 0.17 |
| pause typing, stable | 57 | 0 | 0.14 |

The anchor alone was right in 50. On tune the stable rule gave 51 (word) and 50 (pause) of 66, with
2 and 1 changes from right to wrong, against 51 and 18 or 5 for raw.

What the grid showed on tune:

- The weak-anchor rule (anchor below 0.6, comment's answer at least 0.6) brings most of the gain;
  with it on, the margin (0.25 to 0.5) and the streak (1 or 2) change nothing.
- On the first words it is noise: the three changes to a wrong chat came at words 1, 3 and 5. From
  four words on (`minWords`) they fell to two, with no right answer lost.
- With no weak-anchor rule the margin alone gave 48 of 66, below the Mac's 50.

On test the stable rule's three changes to a wrong chat were all the new-chat cue in long comments
that told the agent to start a thread ("start a new thread on fable that…"). The cue now needs words
about this selection: at the start of the comment, "in a new thread", or "… for this". The test numbers
above are after that change, so they are not a clean held-out result for the cue. The rule was not
tuned on them otherwise. Cues are read at a pause, on the whole text, and a cue stays while the comment
only grows past it, so it does not come and go.

`scripts/route-eval/stable-cases.json` holds made-up cases for `T3Notch --route-stable-check <file>`:
the session with a fake model, no key and no call.

### All cases and a fresh held-out split (2026-12-10)

The new-chat cue was fixed after a look at the test flips, so `split:test` is no longer a clean
held-out result. A fresh split came from the cases that were not yet collected:

- `split:fresh` (67 cases): every case with a comment whose typing answers were missing after the
  first collect (the key's limit stopped it). The split was made before any of their answers came
  in, and no rule was tuned on it. 42 of them were in `split:tune` before and 25 in `split:test`;
  a `was:tune` or `was:test` tag keeps that. `generate.py` does not make this tag: it is set in the
  private case file, with the names in `fresh-split.json` beside it.
- `split:tune` (87) and `split:test` (88) are the rest, each with its cases with no comment.
- The replay now has the 37 cases with no comment too: their card is the anchor, and ⏎ lands there.

The typing replay of the rule as committed (margin 0.35 on 2 reads, weak anchor below 0.6, 4
words). `+⏎` is ⏎ with no pause after the last word:

| | final right | R→W (cases) | changes per case |
|---|---|---|---|
| fresh, word, raw (phone) | 48 of 67 | 41 (17) | 2.94 |
| fresh, word, mac (⏎ only) | 46 | 0 | 0.12 |
| fresh, word, stable | 49 | 1 (1) | 0.21 |
| fresh, pause, raw | 48 | 10 (8) | 0.93 |
| fresh, pause, stable | 49 | 0 | 0.16 |
| fresh, pause +⏎, stable | 45 | 0 | 0.09 |
| tune, word, raw / mac / stable | 65 / 64 / 65 of 87 | 18 (12) / 1 / 2 (2) | 1.33 / 0.09 / 0.09 |
| tune, pause, raw / mac / stable | 65 / 64 / 64 | 5 (5) / 1 / 1 (1) | 0.31 / 0.09 / 0.06 |
| test, word, raw / mac / stable | 66 / 66 / 71 of 88 | 26 (13) / 2 / 0 | 2.08 / 0.14 / 0.14 |
| test, pause, raw / mac / stable | 66 / 66 / 69 | 7 (7) / 2 / 0 | 0.42 / 0.14 / 0.11 |
| all, word, raw / mac / stable | 179 / 176 / 185 of 242 | 85 (42) / 3 / 3 (3) | 2.05 / 0.12 / 0.14 |
| all, pause, raw / mac / stable | 179 / 176 / 182 | 22 (20) / 3 / 1 (1) | 0.52 / 0.12 / 0.11 |

The anchor alone was right in 163 of 242 (fresh 40, tune 61, test 62). The 37 cases with no
comment: 26 right under every rule, no change.

All three flips of the stable rule are `class:tempting` cases. That class (85 cases) lands right
in 72 with word typing and 74 with pause typing, against 75 for `mac` and 77 for `raw`: a chat
that looks right replaces the right one.

The full eval (`--route-check`: the comment typed at once, one pause, then ⏎) against the run
before the rule (the router module move), same cases and model:

| final right | before | after |
|---|---|---|
| all | 176 of 242 | 174 |
| fresh | 46 of 67 | 45 |
| tune | 64 of 87 | 63 |
| test | 66 of 88 | 66 |
| `class:tempting` | 75 of 85 | 72 |
| wrong chat shown, tempting: tune / test / fresh | 5/30, 4/34, 4/21 | 6/30, 4/34, 4/21 |

The early answer is the same in both (163). The 3 more misses are stay cases that one read of the
comment moved, through the weak-anchor rule. The before run reads the comment once at ⏎, held.

Tuned again on `split:tune` only, with two more settings: how strong the comment's answer must
be to replace a weak anchor (`--route-replay-weak-note`, 0.6 to 0.9) and on how many reads in a
row (`--route-replay-weak-streak`, 1 or 2). Summed over the four kinds of typing on tune, the
committed rule has 5 flips and 256 right. No flips costs the gain: 248, the anchor's level. Best
on tune with fewer flips: margin 0.5 on one read, with no weak-anchor rule (3 flips, 256). On
fresh it did worse (pause: 47 right and 1 flip, against 49 and 0), and on all cases it was not
better (word 184, pause 180). The rule stays as committed; the two settings stay at the values
that keep it (0.6, 1).

## Footprint: the chat that works on the app (2026-12-10)

A chat whose agent started the dev server of the page in front, or built or launched the app in
front, likely owns the selection, even when another chat linked to the page last. The app keeps a
footprint per chat (`RouteFootprint`, AGENTS.md) and matches it at the pick. The eval rebuilds it
for each case from T3's database, with only the marks from before the case:

```sh
# Once, after T3 has the chats (reads the database, sends nothing; mode 600, private folder):
.build/release/T3Notch --route-footprint-dump ~/.t3/userdata/statev2.sqlite "$T3NOTCH_ROUTE_EVAL_DIR/footprints.json"
python3 -I scripts/route-eval/generate.py --footprints "$T3NOTCH_ROUTE_EVAL_DIR/footprints.json"
# With the footprint as evidence:
scripts/route-eval/run.sh --route-signals port,file,t3window,lastPick,corrected,linked,footprint
# The local guess with and without it (no call):
.build/release/T3Notch --route-local-guess "$T3NOTCH_ROUTE_EVAL_DIR/cases.json" [--route-footprint-on]
# Made-up apps and chats (in the repository, no key):
.build/release/T3Notch --route-footprint-check scripts/route-eval/footprint-cases.json
```

`generate.py --footprints` gives each chat its footprint key and adds up to 60 `class:app-owner`
cases: the right chat started the page's server (`owner:address`) or launched the app in front
(`owner:app`) in the 2 weeks before the case. `owner:rival` marks a case where another listed chat
also did. Each case has its time (`at`), so no mark from after it counts.

What the footprint reads, and what it costs:

- No call: the project's title and folder, the chat's worktree, branch and PR repositories. These
  give names only, a weak hit.
- One `orchestration.getThreadProjection` per changed chat (`messages`, `turnItems`): command inputs,
  tool inputs and the added lines of changed files. A long chat's items are several MB, so the app
  reads them in the background, never at a pick. T3 sends no command output (`outputOmitted`).

Levels, from what the eval showed:

- **Strong**: the same host and port as a server the agent started or a page it opened, or the
  bundle id in front. One strong chat is a sure local guess; with several, the latest one is the
  guess, not sure.
- **Medium** (not sent to the model): a UI string from a changed file on the screen, or a domain.
  With medium lines in the prompt, one case went from left alone to a wrong chat and none got
  better (16 cases with evidence: 14 right and 1 wrong with medium lines, 15 and 0 with strong
  lines only, 14 and 0 without the footprint). A plain domain also named public sites that many
  chats used.
- **Weak**: a project or folder name. Not used for a guess; the chat list already has it.
- Command output is left out: in an earlier dump, marks from output over-counted (chats got
  addresses they did not start or open), and T3 does not send output to the app anyway.

The local guess on the 258 cases (sure right of sure / guessed right of guessed):

| | without | with footprint |
|---|---|---|
| all | 44/45, 47/50 | 45/46, 50/53 |
| tune (87) | 9/10, 11/14 | 9/10, 13/16 |
| test (88) | 16/16, 17/17 | 16/16, 17/17 |
| fresh (83) | 19/19, 19/19 | 20/20, 20/20 |
| `class:app-owner` (17) | 8/9, 10/11 | 9/10, 13/14 |
| `class:tempting` (92) | 17/18, 18/20 | 17/18, 19/21 |

No new wrong sure guess. Two of the three new guesses come from the latest of several owners
(`recent`), one from a bundle id (sure).

The model eval with the footprint as evidence (strong lines only), against the same run without it
(same 258 cases and model; landed right / model's top pick right / wrong chat shown):

| | without | with footprint |
|---|---|---|
| tune (87) | 63 / 65 / 17 | 63 / 65 / 17 |
| test (88) | 66 / 73 / 11 | 67 / 73 / 11 |
| fresh (83) | 60 / 63 / 10 | 60 / 63 / 10 |
| all | 189 / 201 / 38 | 190 / 201 / 38 |
| `class:app-owner` (17) | 14 / 16 / 1 | 14 / 16 / 1 |

The model already found most owners from the messages and the picture: the gain is in the local
guess, which shows at once and skips the call when it is sure.

## Moves: the move level and the note's bar (2026-12-10)

The phone showed "Maybe <chat>" (a suggestion) for a capture whose context was clear. The ask:
move at once when the context alone is sure, and let the note change the route only on more than
the anchor needed. A wrong move costs more than a missed one, so the move level is the lowest one
where a move from the capture alone is right in about 95% of the tune cases.

The model's moves, by the probability it gave its pick (sure local guesses apart: they give 1 and
skip the call), from the footprint run above (right / moves):

| at least | tune | fresh | test |
|---|---|---|---|
| 0.60 (before) | 24/33 (73%) | 16/23 | 22/28 |
| 0.70 | 18/25 | 11/16 | 18/24 |
| 0.80 | 18/22 | 10/14 | 15/17 |
| **0.85** | **17/18 (94%)** | 9/12 | 13/14 |
| 0.90 | 14/15 | 9/11 | 11/12 |
| 0.95 | 8/8 | 3/4 | 7/7 |

The model's lead over the second chat gave no cleaner curve. The move level is now 0.85
(`RouterRules.threshold`); suggestions run from 0.3 up to it. Strong evidence still moves at once
with no call: a sure local guess (one strong footprint owner, the T3 Code window, one fresh link or
last pick that nothing contradicts) was right in 45 of 46 cases. A move by hand from this place (a
correction) with no signal for another chat is now sure too; the eval has no corrections, so this is
not measured. A local guess that is not sure (several
owners, the last pick against an owner) was right in 5 of 7, so it stays a suggestion until the model
gives 0.85.

The anchor (the local guess, then the model) before and after, on all 258 cases. `need`: cases
whose right chat is not the last opened one. Coverage: right moves of `need`:

| | moves right, 0.6 | coverage, 0.6 | moves right, 0.85 | coverage, 0.85 |
|---|---|---|---|---|
| tune (need 50) | 30/40 (75%) | 30 | 23/25 (92%) | 23 |
| fresh (need 49) | 27/34 (79%) | 27 | 20/23 (87%) | 20 |
| test (need 51) | 30/36 (83%) | 30 | 21/22 (95%) | 21 |
| no URL, phone-like (need 120) | 63/85 (74%) | 63 | 43/48 (90%) | 43 |
| `src:phone` (need 9) | 4/6 | 4 | 2/3 | 2 |

Most wrong moves at 0.6 were `class:tempting` stays (12 of 92 moved off at 0.6, 3 at 0.85).
Right suggestions: at 0.6 the anchor suggested the right chat in 15 of 33 suggestions; at 0.85 in 38
of 73. In leela's `route` log (22 landings, 2026-12-09 and 10) 1 of 5 suggestions was the right
chat, and 3 of 4 moves were right (the wrong one was the linked-chat rule that the footprint now
overrules). So the low answers behind "Maybe" are mostly not right: a lower level would not fix it.

**The note's bar.** The rule before did not meet the ask: a weak anchor (below 0.6) gave way to a
note answer of 0.6, the same bar as the anchor's move, and the margin rule (0.35 over the anchor's
chat on two reads) did not grow with the anchor's confidence. Now one scale (`RouterTuning.noteBar`):
the note's answer must give its place at least `M + lead` when the anchor had no other place or
picked that same place, and more as the anchor was surer of another place, in a straight line to 1
at a sure anchor (0.9, which stays). With M 0.85 and lead 0.1: 0.95 against no anchor, 0.978 against
an anchor of 0.5, 0.997 against 0.85. A cue (a named chat or project, a new chat) still decides at
once.

The typing replay (`--route-replay-grid`, same answers as "Typing") on tune, at 0.85: lead 0.1 on
one read had no change from right to wrong in either typing and the most right moves among those
(word typing: lead 0 on one read 56 right with 1 R→W; 0.05 on one read 55 with 1; 0.1 on one read
56 with 0; no note change at all 54). The rule before and after (final right, moves right / moves,
R→W):

| | before (0.6, margin rule) | after (0.85, bar 0.95 to 1) |
|---|---|---|
| tune, word | 65 of 87, 35/47 (74%), 2 | 56, 20/22 (91%), 0 |
| tune, pause | 64, 33/44 (75%), 1 | 55, 19/21 (90%), 0 |
| fresh, word | 49 of 67, 27/37 (73%), 1 | 39, 14/17 (82%), 0 |
| fresh, pause | 49, 26/34 (76%), 0 | 39, 14/17 (82%), 0 |
| test, word | 71 of 88, 37/44 (84%), 0 | 59, 22/23 (96%), 0 |
| test, pause | 69, 35/43 (81%), 0 | 59, 22/23 (96%), 0 |

Fewer selections land right with no action (tune 65 to 56), and wrong moves fall from 12 to 2 on
tune and from 10 to 3 on fresh. The right chats lost are now suggestions, one ⇥ away. The replay's
anchors have no local guess (the eval's are off), so strong evidence moves more in the app.

**Phone-like captures** (no URL: the phone, pasted pictures) move right in 43 of 120 at 0.85, 63
at 0.6. Of the 77 they miss, the right chat used an address no other listed chat used in the 2 weeks
before in 50 (an upper bound: the page's address is not known), a URL scheme in 28, and a bundle id
in few (the right chat had one in 25 of 203). Text recognition is no substitute for the URL: 18 of
203 pictures show a `host:port`, and the chat that ran it was right in 11. So the field that would
raise the phone's moves most is the page's address (`RouterCapture.host`, from a share sheet or the
browser), matched against the footprint.

`scripts/route-eval/stable-cases.json` checks the rule with made-up cases: strong context moves at
once with no call, two owners only suggest, a moderate note does not change a confident or a weak
anchor, a very high one changes a weak anchor, a note that confirms the suggested chat moves there,
and a cue wins over a sure anchor and over strong context.

## Content origin: the chat that wrote the selected text (2026-12-10)

**The miss.** An agent wrote a draft in its chat, and the user selected that draft in a web app
whose page another chat had built. Routing sent the note to the builder: the footprint and `host`
signals named 2 to 4 chats that had built or served the page, and the local guess suggested one of
them. The chat that wrote the draft was in the candidate list (the user chose it from the card's
list), and its messages of the last 2 days held all 7 distinctive tokens of the draft (issue
numbers and an identifier). The builder's held none. Routing sent no text of the selection, so the
model saw the draft only in the picture, and its early answer was flat (about 0.28). The short notes
("should I send this?") did not change the answer, and should not.

Neither the page's accessibility tree nor its URL named the chat that wrote the text, and the web
app's record of the draft keeps no creator. So the only evidence is the text itself.

**The signal** (`RouteOrigin`, AGENTS.md). The app reads the selected text: the page's text from the
browser extension when it has it, else Vision text recognition of the selection's picture (accurate
mode, 50 to 105 ms on the miss, run beside the address read, at most 0.3 s; skipped above 4 MP).
The text stays on the Mac: never sent, never stored. It is matched against each candidate chat's
messages that T3 sends (the last 10 user turns), of the last 2 days, indexed in the background
when the messages load (`RouteMessages`), never on a key. The match takes under 1 ms on 30 chats
(`--route-origin-check`). Two measures:
- word runs: runs of 4 words in a row that the text and the chat's messages share. A chat that
  wrote the text shares many; a chat on the same topic shares single words;
- distinctive tokens: `#123`, UUIDs, long numbers, words with `.`, `_`, `/` or `::`, hyphenated
  words with a digit, camelCase words, and plain words of 9 letters or more, each weighed by
  `1 / chats that hold it`.

A chat id in the text is hard evidence. One chat with at least 10 shared runs and 3 times the next
chat's is strong: a sure local guess, before the app's owner and the last pick from the page (not
sure when a correction from this place names another chat), and one line for the model ("it likely
wrote the selected text: its recent messages share N runs of 4 words with it"). The model gets
counts only.

**Tokens alone were not enough.** The first version made the token match strong (3 tokens, a score
of 2, 1.5 times the next chat). On the 258 cases (`generate.py` now writes each chat's held tokens
and its shared run count, `origin` and `originRuns`, and the selection's counts), it made 18 sure
guesses, and 10 of them were wrong: brand names, long plain words and the user's own mail address
that a chat on the same topic also used. Coverage (held tokens of all tokens) did not separate them
either. Shared runs did: of those 18, the chats that wrote the text shared 66 and 73 runs, the wrong
ones 0 to 3. On the tune half, the chat with the most runs was right every time it had 17 or more,
and right or wrong at 6 or fewer, so the bar is 10 runs and 3 times the next chat. On all 258 cases
every chat over that bar is the right one (26 cases; the one wrong chat with many runs, 36, ties with
another). The local guess (all 258 cases, with the footprint):

| | sure guesses right | guesses right |
|---|---|---|
| before | 45/46 | 50/53 |
| tokens strong | 53/64 | 58/71 |
| **runs strong** | **57/58** | **62/65** |

The 12 new sure guesses are right (0 on tune, 8 on test, 4 on fresh), and none was wrong before.

**The model** (`google/gemini-decision-1`, the app's flow at the move level 0.85, local guesses off
as in every eval run) on the 74 cases where any origin line fires, strong or medium (a medium line:
the chat that holds the most tokens, at least N). Right of the cases, wrong moves (`w`), and the
`class:tempting` cases that moved to a wrong chat. Two runs each of before and with the medium line
at 2 gave the same numbers.

| | tune (18) | test (26) | fresh (30) | tempting wrong (9 / 12 / 11) |
|---|---|---|---|---|
| before | 13, w2 | 23, w0 | 22, w2 | 1 / 0 / 2 |
| **strong line only** | **13, w2** | **23, w0** | **24, w2** | **1 / 0 / 2** |
| and medium at 2 tokens | 13, w4 | 23, w0 | 26, w1 | 1 / 0 / 0 |
| and medium at 3 | 13, w3 | 23, w0 | 25, w1 | 1 / 0 / 1 |
| and medium at 4 | 13, w3 | 23, w0 | 22, w2 | 1 / 0 / 2 |

The medium line helped on fresh but gained nothing on tune and added wrong moves there, so it is
off (`RouteOrigin.mediumCount` nil; `--route-origin-medium N` turns it on in the eval). The cases
with no strong line get the same prompt as before, so the other 184 do not change. In the app most
strong cases end at the sure local guess, with no call.

**The miss again**, replayed locally only (no call; its content stays in the private folder): the
right chat shares 69 and 75 runs with the draft at the two sends, the next candidate 2, the builder
0. Both sends now give the right chat as a sure local guess, over the builder's footprint
(`--route-origin-check` on a private folder of the same shape as `origin-cases.json`).

```sh
# Made-up cases, in the repository (no key, no T3; exit 1 on a fail):
.build/release/T3Notch --route-origin-check scripts/route-eval
python3 -I scripts/route-eval/generate.py --self-test    # the eval reads the same tokens and runs
# The local guess with and without content origin (no call):
.build/release/T3Notch --route-local-guess "$T3NOTCH_ROUTE_EVAL_DIR/cases.json" --route-footprint-on [--route-origin-off]
# The model with the strong line (the app's evidence):
scripts/route-eval/run.sh --route-signals port,file,t3window,lastPick,corrected,linked,footprint,origin
```

## Notes with no route (2026-12-10)

A short note that points at the selection ("this", "should I send this?", "kan jeg sende dette
nå?") names no place, so it must not move the anchor. The session reads a note at a pause only when
it has a word that can name a place (`RouterIntent.carriesRoute`: a word that is not a pointer, a
function word or a generic verb, in English or Norwegian); else the log says "note not read".
`stable-cases.json` checks that both notes keep a weak anchor, and `origin-cases.json` lists notes
with and without a route.

## Misses: from the route log to eval cases (2026-12-10)

`misses.py` turns the sends that routing got wrong into cases. A miss, as the app's `route` log
shows it (ids only):
- `corrected`: routing showed a chat and the user chose another by hand before the send
  (`landed corrected`);
- `away`: routing showed no answer yet and the user chose a chat other than the anchor by hand
  (`landed chosen ... lastOpened=false`).

```sh
# On the Mac that sent (leela's shell is fish: wrap it in bash -lc there):
log show --style compact --info --predicate 'category == "route"' --last 7d > route.log
# On the Mac with T3's database (reads it, sends nothing; private folder, mode 700 and 600):
python3 -I scripts/route-eval/misses.py --log route.log --tz Europe/Zurich
python3 -I scripts/route-eval/generate.py --out ~/.local/share/t3-notch/route-misses/eval \
    --pins ~/.local/share/t3-notch/route-misses/misses.json --only-pins [--footprints FOOTPRINTS.json]
.build/release/T3Notch --route-local-guess ~/.local/share/t3-notch/route-misses/eval/cases.json --route-footprint-on
```

Each miss is joined to its T3 message (the user's message with a picture in the chat it landed in,
within a minute) and kept in `misses.json` as a pinned case: the message, the right chat, the anchor
and `miss` = {kind, chosen (the chat routing showed), user_error, why}. `user_error` is the review:
`yes` (the user chose wrong), `maybe`, or `no` (routing was wrong), with one line of why. A new miss
starts as `maybe`, "not reviewed"; edit the file to review it, and later runs keep the review. A
case gets the tags `miss`, `miss:<kind>` and `user-error:<value>`, and `miss` with the keys of the
shown and the right chat. `yes` cases get no split, so they tune nothing; `score.py` leaves `yes` and
`maybe` cases out of the headline and reports them on their own. A miss case has content origin for
every chat (tokens and run counts, no message text), as the app has.

The cases hold real screen content, often from work chats: they stay in the private folder, and go
to the model only when that content may go to the provider. Run them on the local guess.

Since 2026-12-10 the `landed` line also has `routed=` (routing's chat at the send), and a short id of
a T3 id with a kind keeps 8 characters after the kind (`mcp:1a2b3c4d`): an older `mcp:ba4a` fits
several chats, and `misses.py` takes the one with the latest message before the send.

The first run, on leela's log of 2026-12-08 to 10: 10 misses (9 corrected, 1 away). In 2 the right
chat was a new chat, which makes no case (the message started its chat). 8 cases: the 2 sends of the
draft miss above are reviewed `no` ("the chat that wrote the draft was right; routing followed the
app's builder"); 6 are `maybe`, not reviewed. On the local guess, content origin makes the 2 `no`
cases sure and right and changes none of the other 6 (in the `away` case the shown chat shares 9
runs, under the bar).
