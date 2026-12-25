# The Private Game

A private quiz for two players. Each player answers alone, and neither sees the
other's answers until both have locked theirs in.

- `index.html` is the whole page. No build step.
- `config.js` holds the database address and its public key.
- `supabase/schema.sql` holds the database structure and rules. PINs, turn order
  and hidden answers are enforced there, not in the page.

The questions, player names, PINs and answers live only in the database. Do not
commit them here.
