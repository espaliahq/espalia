Read the following guidelines before working in this directory:

@../../../docs/guidelines/event-sourcing.md

A destroyed account keeps its grant in the stream until the next deploy's `events:reconcile` records the removal. That is accepted: the account can't sign in, and its flag went with its row. Reconcile also records any flag written outside the operations as `already_held` with no grantor; [#539](https://github.com/espaliahq/espalia/issues/539) part 2 adds a lint rule against such writes.

The aggregate also loads role and link events (`AccountRoleSet`, `AccountRoleRemoved`, `AccountLinkedToPerson`, `AccountUnlinkedFromPerson`, `AccountTiedToPerson`). They live in `TenantAccountGrants` only: this release links nothing back into the old `AccountGrants` stream, which only the release before it still writes. `AccountTiedToPerson` is written when a login moves off an address a person the tenant admits holds (`PersonlessMemberships#tie_moved!`); the release that loads it shipped first, so a rollback still projects it. While the person it names is admitted, `link_account` refuses any link but an admin's to someone else (`TiedElsewhere`). See [authorization.md → Where the tenant role lives](../../../docs/guidelines/authorization.md#where-the-tenant-role-lives).
