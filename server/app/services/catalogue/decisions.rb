module Catalogue
  # A person's corrections to matching. Each changes only catalogue links and review state, never
  # a name variant's strings or any scrobble, and each is recorded so it can be traced and changed
  # again later.
  #
  # Allowed while CATALOGUE_DECISIONS_ENABLED is on (or Last.fm history storage, as before): inside
  # `writing_for("catalogue")` nothing but catalogue records can be created (ListeningStorage).
  module Decisions
    module_function

    def enabled? = HistoryImport.enabled? || ListeningStorage.enabled?(ListeningStorage::CATALOGUE)

    def writing(&)
      return yield if HistoryImport.enabled?

      ListeningStorage.writing_for(ListeningStorage::CATALOGUE, &)
    end

    # Links one level of a variant to `record`. Re-matching never overrides it. Open reviews for
    # that level are resolved with this choice. Changing the artist re-matches the album and track
    # (unless those were also decided by hand), since they are scoped to the artist.
    def assign!(variant, level, record, by:, clock: Time.current)
      level = level.to_s
      model = Matcher::MODELS.fetch(level)
      raise ArgumentError, "expected #{model.name}, got #{record.class.name}" unless record.is_a?(model)

      writing do
        NameVariant.transaction do
          v = NameVariant.lock.find(variant.id)
          v.update!(Matcher::LINK_COLUMNS.fetch(level) => record.id, "#{level}_match": "manual", matched_at: clock)
          resolve_reviews(v.catalogue_reviews.open.where(level: level), chosen: record, by: by, at: clock)
        end
        Matcher.new(clock: -> { clock }).match!(variant)
      end
    end

    # The person says the candidates are not the same: the review closes and won't reopen for them.
    def dismiss!(review, by:, clock: Time.current)
      writing { review.update!(state: "dismissed", decided_by: by, decided_at: clock) }
    end

    # Records that `from` and `into` are one entity: `from` points at `into` from now on, and every
    # variant linked to `from` is re-matched onto `into`. Nothing is deleted, so the decision can be
    # traced (and undone by clearing merged_into and re-matching).
    #
    # Merges chain: entities merged into `from` earlier keep pointing at it, and so stand for the
    # target too (Mergeable). Merges of one kind take turns, so two at once can't make a cycle.
    def merge!(from, into, by:, clock: Time.current)
      raise ArgumentError, "can only merge entities of the same kind" unless from.instance_of?(into.class)

      writing { merge_now!(from, into, by: by, clock: clock) }
    end

    def merge_now!(from, into, by:, clock:)
      level = Matcher::MODELS.key(from.class)
      variants = NameVariant.where(Matcher::LINK_COLUMNS.fetch(level) => from.id)
      target = nil
      from.transaction do
        from.class.connection.execute(from.class.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(hashtext(?))", "catalogue:merge:#{level}" ]))
        from.reload
        target = into.class.find(into.id).resolved
        raise ArgumentError, "can't merge an entity into itself" if target == from || target.resolved == from

        from.update!(merged_into: target, inference: nil) # a person's merge, even where an inference made one before
        reviews = CatalogueReview.open.where(level: level, name_variant_id: variants.select(:id)).where("? = ANY(candidate_ids)", target.id)
        resolve_reviews(reviews, chosen: target, by: by, at: clock)
      end
      matcher = Matcher.new(clock: -> { clock })
      variants.find_each { |v| matcher.match!(v) }
    end

    # Adds a curated alias. Variants not linked by MBID or by hand are re-matched by the next
    # Matcher#match_pending! run.
    def add_alias!(artist, name, source: "manual")
      writing do
        alias_record = artist.aliases.create!(name: name, source: source)
        NameVariant.where(artist_match: [ nil, "alias", "name", "ambiguous", "unmatched" ]).update_all(match_version: nil)
        alias_record
      end
    end

    def resolve_reviews(reviews, chosen:, by:, at:)
      reviews.find_each { |review| review.update!(state: "resolved", chosen_id: chosen.id, decided_by: by, decided_at: at) }
    end
  end
end
