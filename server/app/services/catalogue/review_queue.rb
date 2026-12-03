module Catalogue
  # Open catalogue questions (CatalogueReview) for one person's plays, as the Review tab shows them
  # (docs/navidrome-plan.md §1.10): the names as reported, how many plays they carry, what they are
  # linked to now, and each candidate with its MusicBrainz ID and plays. Read-only.
  module ReviewQueue
    LIMIT = 50
    KINDS = %w[possible_match ambiguous].freeze

    module_function

    def scope(user)
      variants = Scrobble.where(user_id: user.id).select(:name_variant_id)
      CatalogueReview.open.where(kind: KINDS, name_variant_id: variants)
    end

    def for(user, offset: 0)
      reviews = scope(user).includes(:name_variant).order(:id).offset(offset).limit(LIMIT).to_a
      { enabled: Decisions.enabled?, total: scope(user).count, items: reviews.map { |r| item(r, user) } }
    end

    def item(review, user)
      variant = review.name_variant
      current = variant.public_send(review.level)&.resolved
      { id: review.id, version: version(review), level: review.level, kind: review.kind,
        reported: { artist: variant.artist_name, track: variant.track_name, album: variant.album_name.presence,
                    artistMbid: variant.artist_mbid, trackMbid: variant.track_mbid, albumMbid: variant.album_mbid },
        plays: Scrobble.where(user_id: user.id, name_variant_id: variant.id).count,
        current: current && entity(current, review.level, user),
        candidates: review.candidates.map(&:resolved).uniq.sort_by(&:id).map { |c| entity(c, review.level, user) } }
    end

    def version(review) = review.updated_at.utc.iso8601(6)

    def entity(record, level, user)
      variants = NameVariant.where(Matcher::LINK_COLUMNS.fetch(level) => record.id)
      { id: record.id, name: level == "artist" ? record.name : record.title, mbid: record.mbid,
        artist: level == "artist" ? nil : record.artist&.resolved&.name,
        plays: Scrobble.where(user_id: user.id, name_variant_id: variants.select(:id)).count }
    end
  end

  # A person's answer to a catalogue question, from the Review tab. Each goes through
  # Catalogue::Decisions (so only catalogue links move, never a play) and is audited in
  # review_decisions with source "web".
  #
  # - approve (possible_match): the name-only entity *is* the candidate: merged into it, so every
  #   variant linked to it (all plays with those names) follows.
  # - resolve: only this variant's plays belong to the chosen candidate (assign).
  # - reject: none of the candidates; the review closes and won't reopen for them.
  module ReviewActions
    class Invalid < StandardError; end
    class Changed < StandardError; end

    module_function

    def decide!(review, decision, by:, version:, candidate_id: nil)
      raise Changed unless review.state == "open" && ReviewQueue.version(review) == version.to_s

      variant = review.name_variant
      candidate = nil
      if %w[approve resolve].include?(decision)
        candidate = review.candidates.find_by(id: candidate_id)&.resolved or raise Invalid, "not one of the candidates"
      end
      action = case decision
      when "approve"
        raise Invalid, "only a possible match can be approved" unless review.kind == "possible_match"

        current = variant.public_send(review.level)&.resolved
        raise Invalid, "only a name-only entity can join an identified one" unless current && current.mbid.nil? && current != candidate

        Decisions.merge!(current, candidate, by: by)
        { action: "merged", from_id: current.id, to_id: candidate.id }
      when "resolve"
        Decisions.assign!(variant, review.level, candidate, by: by)
        { action: "assigned", to_id: candidate.id }
      when "reject"
        Decisions.dismiss!(review, by: by)
        { action: "dismissed" }
      else raise Invalid, "unknown decision"
      end
      Decisions.writing do
        ReviewDecision.create!(user_id: by.id, subject_type: "CatalogueReview", subject_id: review.id, action: "catalogue_#{action[:action]}",
                               source: "web", decided_by: by, details: action.merge(level: review.level, kind: review.kind, name_variant_id: variant.id))
      end
      action[:action]
    end
  end
end
