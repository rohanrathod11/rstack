# The run store: one place for shared state

Keep the run's shared state in one SQLite database that every window reads and writes. Separate files for the ledger, each lane's handoff, rulings, daily state and the human's list drift apart: one gets updated, another goes stale, and a restarted window cannot tell which to trust. One store with a query answers "what is open for this lane" or "what did the human decide" directly.

## Set it up

Put the store at `.rstack/run.db` in the main conductor's checkout, beside the intake state, and keep `.rstack/` out of git. Create it once per run:

```sh
mkdir -p .rstack
sqlite3 .rstack/run.db 'PRAGMA journal_mode=WAL;'
```

Several windows write at once, so give every call a busy timeout: `sqlite3 -cmd '.timeout 5000' .rstack/run.db "<sql>"`. Without the `sqlite3` program, use Python's built-in `sqlite3` module.

## Tables

One table is fixed, because every restart depends on it:

```sql
CREATE TABLE IF NOT EXISTS ledger (
  id INTEGER PRIMARY KEY,
  at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
  window TEXT NOT NULL,  -- main, or the lane name
  kind TEXT NOT NULL,    -- decision, ruling, merge, finding, ask, answer, handoff
  subject TEXT,          -- PR, head SHA, work item or lane
  body TEXT NOT NULL,    -- one line: what, why, next step
  evidence TEXT          -- path or link: verdict file, CI run, log
);
```

Append to the ledger and never edit or delete its rows. A correction is a new row that names the one it corrects.

Create any other tables the run needs, when it needs them: lanes and their state, shared-file owners, open asks for the human, reusable rulings, findings with an owner and a date. Name columns so a new window understands them from `.schema` alone.

Record a human's decision as an `answer` row with the date and their exact words.

## What stays in files

Some things stay files because a script or a person reads them there. The store records their paths in `evidence`.

- The plan document and its appendices, which the human reads.
- Verdict files, which reviewers write and intake reads.
- The ruling file that `merge-when-green.sh` checks before it merges.
- The intake state and the metrics parts log, which scripts own.

## Who writes

Windows write the store: the main conductor and any lane windows. Builders and reviewers return text or write verdict files, and the window that launched them records the result. A sandboxed agent does not need access to the store.

## Handoffs and restarts

A window's handoff is its newest `handoff` row plus the open rows for its lane. Write that row at each milestone and before a usage limit or restart. There is no separate handoff file.

On restart, read the store first:

```sh
sqlite3 .rstack/run.db '.schema'
sqlite3 .rstack/run.db "SELECT at, window, kind, subject, body FROM ledger ORDER BY id DESC LIMIT 40;"
```

When the human, a teammate or another machine needs the state, export it with a query into the project's records as a clean technical record. See [decision trail](techniques.md#decision-trail-in-the-records-and-locally).
