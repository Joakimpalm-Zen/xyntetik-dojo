# Sample plan

A made-up plan for a small shop: its website, its phone app and its help pages. It is written in
the Markdown shape that `bocka import` reads, so a fresh clone has a plan to import, check and open.
None of it is real work.

A plan lists its projects under the heading Projects, below: the letters its IDs start with, and a
title for each. The plan also holds one of every shape the importer registers instead of guessing at,
so `import-report.md` has an entry of each kind.

Legend: `[ ]` open, `[~]` partly done, `[x]` done. 👤 waits for the owner, ⛔ is blocked, ⏸️ is held.
A size in parentheses is S, M, L or XL.

## Projects

- R: Website relaunch
- S: Phone app
- H: Help pages

## NOW

- **State of the relaunch.** The hosting choice (R1.1) is with the owner. The posts move next (R2).
- **Phone app.** The sign-in screen waits for the answer in R1.1, see S1.2.

## R1 - Pick the hosting

The site is static pages and a blog. Pick where it runs before the posts move.

- [ ] 👤 **R1.1 Choose between a static host and a managed app platform** (S).
  A static host is the cheapest and has no server to patch. A managed platform leaves room for a
  sign-in later.
- [x] **R1.2 Measure the traffic of the old site** (S). Done 2026-03-02: about 4,000 visits a day,
  most of them to the café page.
- [~] **R1.3 Price both options.** [x] R1.3.1 Ask the static host for a quote (S). [ ] R1.3.2 Ask
  the managed platform for a quote (S). [ ] R1.3.3 = R1.1.

## R2 - Move the blog posts over

- [ ] **R2.1 Export the posts from the old system** (M).
  - [ ] a dry run on ten posts first
  The export waits ⏸️ until the old system's maintenance window.

A blank line came before this one, but no heading and no item did, so it stays with R2.1.

- [ ] **R2.2 Convert the posts to Markdown** (S-M).
- [ ] **R2.2 Check every picture still loads** (S).
- [ ] R2.3b Fix the posts with broken tables, found after R2.2 was written (S).
- [ ] **R1.4 Ask the host how backups work** (S). Filed here by mistake, it belongs to the hosting.
- [ ] **R2.4 Read every converted post once, from the oldest to the newest, and write down each one where a heading, a quote or a caption came out wrong in the conversion** (L).

## R3 - Redirect the old URLs

- ⛔ R3.1 **List the old addresses** (M). Blocked until the export in R2.1 has run.
- R3.2 Keep the old feed address: answered, it stays.
- [ ] R3.3 Decide how long the redirects stay (web S-M, app S).
- [ ] **R3.4-R3.6 The three batches of redirects** (owner).
  They go live one a week.
  - [ ] **R3.4 Pages** (S).
  - [ ] **R3.5 Posts** (S).
  - [ ] **R3.6 Pictures** (S).

## R5 - Write the launch post

R4, the newsletter, was closed in the winter and is in the archive.

- [ ] **R5.1 Draft the post** (S). It names what moved (R2.1/.2) and what is new.
- [ ] **R5.2 Record a short video** (M). Encode it in H264, and say on the help pages (H1.1) where it is.

## S1 - Phone app: first version

- [ ] **S1.1 Show the opening hours** (M).
  - [x] S1.1.1 Read the hours from the site.
  - [ ] S1.1.2 Show a closed day in grey.
- [ ] ⏸️ **S1.2 Sign-in screen** (2026-04-01, waits for R1.1; M-L).
- [ ] S1.3 Order ahead: see S1.4-.6 for the steps.
- [ ] **S1.4 Pick the items** (M).
- [ ] **S1.5 Pay** (L).
- [ ] **S1.6 Collect** (S).

## H1 - Help pages

- [ ] **H1.1 Write the page about ordering ahead** (S). It follows S1.3 and S1.1.1/.2.
- [x] **H1.2 Move the old questions and answers** (S).

## W1 - A heading from an older numbering

The plan lists no project W, so this section is kept as a note and its item is not in the outline.

- [ ] **W1.1 Print new window stickers** (S).

## Parked backlog

Ideas with no date.

- [ ] **H3.1 Translate the help pages** (L). There is no H3 heading yet.

## Archive

- [archive/closed-2026-02.md](archive/closed-2026-02.md)
- [archive/plan-2026-01-15.md](archive/plan-2026-01-15.md)
