# Settling logins whose address isn't their person's

A login belongs to the people it is linked to. When an HRIS sync changes a
person's address, their login moves with it (see
[hris-integration/fields.md](../guidelines/hris-integration/fields.md)). When it can't, the
login keeps its link and role, and the tenant's HRIS page lists the person
under *Sign-ins to settle*. Its credentials are replaced too, unless another
person it is linked to still holds its address. Until it is settled, the login can't sign in or
reset its password by address, and provisioning leaves it alone. A sign-in
that proves the person, by password or Google, tells them to contact an
administrator. A reset request gets the answer any address gets, and sends
nothing.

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
| `failed` | Settling it raised an error | Nothing for that login. The task prints its id and the error's class, settles the rest, and exits non-zero. Run it again once the cause is fixed |

The task prints the count for each outcome, then one line per login with its
outcome and id, never an address: "followed 41".

An unlink or a clear keeps the login's role and grants on a membership that
no longer has a person. For each such login, its line names the grants it
holds there, by count: "cleared 42: would leave it holding, with no person:
admin 1, org_graph_editor 1". Read these on the dry run, and grant them again
to the person's new login if they still need them.

A follow or a clear also ends each of the login's memberships with no person
where a leaver holds the address it moves off, as any address change does.
Its line counts the grants those held: "Would end the memberships a leaver
holding its old address refuses, which held: admin 1". The ending doesn't
restore those grants. If the person still needs them, grant them again to the
login they now use. Where a person the tenant admits holds the old address
instead, each such membership is tied to them, so it ends when they leave.
Both counts are read before the login changes, by the rule
the ending itself applies. The counts are read just before the change; a
leaving or a role change recorded at that same moment can make the count one
off.

Each settled login's live connections close, and its *Sign-ins to settle* row
goes. A person whose login was unlinked or cleared gets a fresh one the next
time Espalia provisions them, or when they sign in with Google.

The task takes each login under its people's rows and then its own, the order
the sync takes them, so it can run while a sync does.

## A whole-company address change

When the HRIS moves everyone to a new domain, each person's login moves with
them on the next sync. Each moved login gets fresh credentials once: its
password, Google link, reset link, MCP access and sessions all end. People
see the sign-in page on their next request. To get back in, they either sign
in with Google at the new address, or ask for a password reset, which goes to
the new address only. The old address gets nothing. Nothing needs settling
unless another login already holds a new address.
