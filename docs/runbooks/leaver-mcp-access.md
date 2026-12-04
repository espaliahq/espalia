# Ending the MCP access a leaver's login kept

A tenant admits a login only while its person there has not left and has not
been forgotten. A login with no person is admitted unless its address names
someone who has left the tenant.

Each change that takes a person out of admission ends the MCP tokens, grants
and calls awaiting approval of their login, and of any login with no person
that carries their address. So does creating someone as a leaver, or moving
a leaver's address onto such a login. Taking a person back ends them again, so a token
from before they left never returns with them: they grant the client afresh.

Tokens issued before this was so may still be live. The tenant refuses them
at each call, and this task ends them.

## Run it

Dry first. It changes nothing and prints counts, tenant ids and login ids,
never an address:

```bash
bin/rails accounts:end_leaver_mcp_access
```

Then, if the counts are what you expect:

```bash
WRITE=1 bin/rails accounts:end_leaver_mcp_access
```

## What it does to each login

| Outcome | When | What changes |
|---|---|---|
| `would_end` | A dry run, for a login its tenant does not admit that holds MCP access there | Nothing |
| `ended` | The same, with `WRITE=1` | Its MCP tokens, grants and calls awaiting approval in that tenant end |
| `admitted` | The tenant admits it again by the time the task reaches it | Nothing |
| `gone` | Its membership was forgotten or removed by the time the task reaches it | Nothing |
