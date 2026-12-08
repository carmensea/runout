module Api
  # Catalogue questions in the Review tab (docs/navidrome-plan.md §1.10): is this artist, album or
  # track the same as an identified one? Decisions move catalogue links only, never plays, and need
  # CATALOGUE_DECISIONS_ENABLED. Each names the version shown; if the question changed meanwhile,
  # nothing is decided and the current state comes back (409).
  class CatalogueReviewsController < ApplicationController
    require_authentication

    def index
      render json: Catalogue::ReviewQueue.for(Current.user, offset: params[:offset].to_i.clamp(0, 1_000_000))
    end

    def decide
      return render(json: { error: "admin_required" }, status: :forbidden) unless Current.user.admin?

      return render(json: { error: "catalogue_decisions_disabled" }, status: :conflict) unless Catalogue::Decisions.enabled?

      review = Catalogue::ReviewQueue.scope(Current.user).find_by(id: params[:id]) or return render(json: { error: "changed", item: nil }, status: :conflict)
      if params[:decision] == "approve" && ActiveModel::Type::Boolean.new.cast(params[:confirm]) != true
        return render json: { error: "confirmation_required" }, status: :unprocessable_content
      end

      result = Catalogue::ReviewActions.decide!(review, params[:decision], by: Current.user, version: params[:version].to_s,
                                                                           candidate_id: params[:candidate_id].presence&.to_i)
      render json: { result: result, queue: Catalogue::ReviewQueue.for(Current.user) }
    rescue Catalogue::ReviewActions::Changed
      render json: { error: "changed", item: review.reload.state == "open" ? Catalogue::ReviewQueue.item(review, Current.user) : nil }, status: :conflict
    rescue Catalogue::ReviewActions::Invalid, ArgumentError => e
      render json: { error: "invalid", message: e.message }, status: :unprocessable_content
    end
  end
end
