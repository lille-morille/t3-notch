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
go to the runner, for example `--route-model <id>` or `--route-detail low`. Each chat's last message
always goes, as in the app. Each run prints the difference to the
run before it, so you can see what a prompt, limit or model change did.

Variants (set `ROUTE_EVAL_LABEL=name` so each keeps its own result files):

- `--route-without element,path,folder,port,message`: leave out the selected element, the page path, each
  chat's folder, the page's port (the app sent no port before 2026-12-07), or each chat's last message.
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
- `appPick`, `worktree`, `pullRequest`: recorded for measuring only (the chat that got the last selection
  from the same app; a chat's branch or worktree folder on screen; a chat's pull request as the page).
  The app sends none of them (see *Learning and new signals*).

The port and file searches drop markdown link targets, as T3's own search does (`[card](http://…:5173)`
is found by "card", not by the port). Each signal also tags its case `sig:<name>`, so
`--route-only sig:linked` runs only the cases where it is present.

Messages from before about 2026-11-26 have no page element record, so `port` and `file` are rare in
old cases; new messages give them.

A fixed half of the messages is `split:tune`, the other `split:test` (by a hash of the message).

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

`score.py` scores the early call alone and the app's flow (the early call, then the call with the
comment when the early one was below 0.9):

- **right**: the selection lands in the right chat;
- **wrong**: it moved to another wrong chat;
- **left alone**: it stayed on the last opened chat, but another was right;
- **moved off**: it moved although the last opened chat was right.

It also prints the outcome by tag, the top probabilities, what a 0.3 suggestion limit would do, a sweep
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
