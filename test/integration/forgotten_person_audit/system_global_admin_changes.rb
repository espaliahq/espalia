# frozen_string_literal: true

ForgottenPersonAudit.exempt "system_global_admin_changes",
                            "Global admins only, and it names accounts, not people in a tenant: each row holds an account id, " \
                            "and forgetting a person keeps the global account"
