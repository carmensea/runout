module Analytics
  class ArtistList
    def initialize(user:, period:, query:, limit:, offset:)
      @user, @period, @query, @limit, @offset = user, period, query, limit, offset
    end

    def call
      roster = ArtistRoster.new(@user, period: @period)
      matching = roster.entries.select { |entry| entry.fetch("name").downcase.include?(@query) }
      artists = matching.drop(@offset).first(@limit).map do |entry|
        entry.except("variant_ids").merge("share" => entry.fetch("plays").fdiv(roster.total_plays))
      end
      next_offset = @offset + artists.length
      { period: @period.serialized, total_artists: roster.entries.length, total_plays: roster.total_plays,
        artists: artists, next_cursor: next_offset < matching.length ? self.class.cursor(next_offset) : nil }
    end

    def self.cursor(offset) = verifier.generate(offset)

    def self.offset(cursor)
      return 0 if cursor.nil? || cursor == ""
      raise ArgumentError unless cursor.is_a?(String)

      verifier.verify(cursor)
    end

    def self.verifier = Rails.application.message_verifier("artist-list-cursor")
  end
end
