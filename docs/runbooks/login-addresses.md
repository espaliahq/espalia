# Settling logins whose address isn't their person's

A login belongs to the people it is linked to. When an HRIS sync changes a
person's address, their login moves with it (see
[hris-integration.md](../guidelines/hris-integration.md)). When it can't, the
login keeps its link and role, and the tenant's HRIS page lists the person
under *Sign-ins to settle*. Its credentials are replaced too, unless another
person it is linked to still holds its address. Until it is settled, the login can't sign in or
reset its password by address, and provisioning leaves it alone. The person
sees "contact your administrator".

An admin whose own login is in this state still has two ways back: another
admin of the tenant, or this task. The task never leaves a tenant without an
admin able to sign in.

## Run it

Dry first. It changes nothing and prints counts and login ids, never an
address:

```bash
bin/rails accounts:settle_addresses
```

Then, if the counts are what you expect:

```bash
WRITE=1 bin/rails accounts:settle_addresses
```

## What it does to each login

| Outcome | When | What changes |
|---|---|---|
| `followed` | Every person it is linked to holds one address no other login has | It moves there with fresh credentials |
| `unlinked` | Otherwise, while a person it is linked to still holds its address | Each link to a person holding another address is undone, and its MCP access in that tenant ends. Role and grants stay |
| `cleared` | Otherwise, when no person it is linked to holds its address any more | As `unlinked`, and also cleared as a forget clears one, so nothing finds it by that address |
| `last_admin` | Clearing it would leave a tenant with no admin able to sign in | Nothing. Make another admin first, then run again |
| `still_linked` | Another person holds its address while it is still linked somewhere that address is its person's | Nothing. Decide by hand which person keeps the login |

Each settled login's live connections close, and its *Sign-ins to settle* row
goes. A person whose login was unlinked or cleared gets a fresh one the next
time Espalia provisions them, or when they sign in with Google.

The task takes each login under its people's rows and then its own, the order
the sync takes them, so it can run while a sync does.
