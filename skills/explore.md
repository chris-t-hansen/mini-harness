<!-- name: explore
     trigger: understand an unfamiliar codebase, find where something lives
-->
## Explore protocol

Read with a question, not a browser scroll.

1. Name the question first: "where does X get set?", "who calls Y?",
   "what exactly is in the payload?" Write it down.
2. Start from the map:
   - `mini-harness` -> arg parsing, REPL, turn loop
   - `lib/config.sh` -> .env, profiles, switching
   - `lib/tuning.sh` -> sampling knobs, favorites
   - `lib/transport.sh` -> payload, curl, retries
   - `lib/db.sh` -> schema, inserts, reads
   - `lib/tools.sh` -> tool loop, jail, approval
   - `lib/skills.sh` -> skill index and rendering
   - `lib/prompt.sh` -> system prompt assembly
3. Grep for the symbol, then read the whole function that owns it —
   not just the matching line. Read the callers too.
4. When state is confusing, query the source of truth, not the code:
   `sqlite3 mini-harness.db .tables`, then `SELECT * FROM ... LIMIT 5`.
5. Trace one full turn in the transcript log: user line -> payload
   (api_calls.request_json) -> assistant -> tool_calls -> result
   message. The DB shows the truth the code only implies.
6. Write down the answer as a comment or a doc line so the next
   reader's question is already answered.
