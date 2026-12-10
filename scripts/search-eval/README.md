# The ⌘K search eval

The eval scores `ChatSearch.rank` (the ⌘K list's order) against the old search (a substring in T3's
sidebar order). Run it from the repo root with a release build: the debug build is about 20 times slower.

```sh
swift build -c release
.build/release/T3Notch --search-eval              # the table, the classes, stability, context cases, timing
.build/release/T3Notch --search-eval --search-misses   # also each missed case (titles: terminal only)
.build/release/T3Notch --search-tune              # tunes the weights on the tuning split, prints them, then the table
.build/release/T3Notch --search-shots <dir>       # the list for 3 searches on the made-up chats, as PNG files
```

`--search-weights <file>` scores a weights file (the JSON that `--search-tune` prints) in place of the
shipped `ChatSearch.Weights`.

## The cases

- `cases.json`: made-up chats and text cases, by class: `prefix` (1 to 3 letters, or a few more), `middle`
  (a word inside the title), `project`, `project-only` (the text names only the project), `order` (two
  words out of order), `typo`, `common` (a word many titles share: recency and state decide),
  `norwegian` (æ, ø, å typed or not), `initials`, `machine` and `long`. It has the case that started this:
  "app" must find a settled "Garden App" over many active chats of a "harbor-approval-platform" project.
- `context.json`: made-up context cases for the router's prior: the right chat, the word to type, the
  prior's scores, the chat chosen by hand before, and the chat in view.
- `make-cases.py` writes both files: `python3 -I scripts/search-eval/make-cases.py`.

Private cases stay outside the repo, in `~/.local/share/t3-notch/search-eval/` (folder mode 700, files
600): `T3Notch --search-snapshot` saves the real chat list there (read-only, it prints counts only), and
`cases.json` there holds the cases on it. `--search-private <folder>` reads another folder.

The context cases also come from the route eval's private cases (`~/.local/share/t3-notch/route-eval/`,
read-only; `--search-routes`, `--search-route-results`): each case's chats, the router's top scores from
its latest results file as the prior (as the island has them: `RouterPrior.scores`, then
`SearchPrior.chatScores`), the last pick as the chosen chat, and the last opened chat as the
chat in view. Each runs with no text, then 1, 2 and 3 letters of the right chat's rarest word, without and
with the prior. The harm case points the prior (0.9) and the memory at a wrong chat that the typed letters
also match, but less well; the right chat must be row 1 within 3 letters. `distinct` counts the cases
where the right chat's 3 letters match better than every other title: those must all pass.

## The numbers

- top-1, top-3 and MRR, for tuning and held-out (a hash of the case id puts about 60 % in tuning).
- stability: how many of the top 10 rows change place per typed letter.
- context cases: top-1, top-3, MRR per length, the keys to row 1 (0, 1, 2, 3, more; mean), harm.
- time per key on the snapshot and on 3000 made-up chats (each prefix of each query, 5 runs), and the
  index build. The budget is 5 ms at p95.
