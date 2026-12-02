# frozen_string_literal: true

# Who may read the Org Graph's history reads. A summary names no one, so it is
# open to tenant members who may open the Units view. Full mode names each person's
# facts and memberships, so only those who may change the structure read it.
module Operations::OrgGraph::HistoryAccess
  REFUSAL = "Org Graph history is open to members who are tenant admins, Org Graph editors or " \
            "current owners of a live unit, to the people above those owners in the reporting line, " \
            "and to anyone with an active person below them in the reporting line."
  FULL_MODE_REFUSAL = "Full mode is open to tenant admins and Org Graph editors."

  private

  # @raise [Pundit::NotAuthorizedError] when the caller is not a member who may
  #   open the Units view, or asks for full mode without the right to change the structure
  def authorize_history
    policy = Pundit.policy!(context, :org_graph)
    raise Pundit::NotAuthorizedError, REFUSAL unless policy.show? && policy.show_units?
    raise Pundit::NotAuthorizedError, FULL_MODE_REFUSAL if params[:mode] == "full" && !policy.edit_structure?
  end
end
