class CreateScrobblerTokens < ActiveRecord::Migration[8.1]
  def up
    swap_constraints(include_scrobbler: true)

    create_table :scrobbler_tokens do |t|
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.references :listening_source, null: false, index: { unique: true }, foreign_key: { on_delete: :cascade }
      t.text :name, null: false
      t.text :token_digest, null: false
      t.datetime :last_used_at
      t.datetime :revoked_at
      t.timestamps

      t.index :token_digest, unique: true
      t.check_constraint "char_length(name) BETWEEN 1 AND 60", name: "scrobbler_tokens_name_length"
    end
  end

  def down
    swap_constraints(include_scrobbler: false)
    drop_table :scrobbler_tokens
  end

  private

  def swap_constraints(include_scrobbler:)
    providers = %w[spotify listenbrainz navidrome lastfm spotify_history]
    sources = %w[lastfm spotify listenbrainz navidrome spotify_history]
    swap_constraint(:listening_sources, :provider, providers, include_scrobbler:)
    swap_constraint(:listening_observations, :provider, providers, include_scrobbler:)
    swap_constraint(:scrobbles, :source, sources, include_scrobbler:)
  end

  def swap_constraint(table, column, values, include_scrobbler:)
    name = "#{table}_#{column}"
    values = values + [ "scrobbler" ] if include_scrobbler
    remove_check_constraint table, name: name
    add_check_constraint table, "#{column}::text IN (#{values.map { |value| connection.quote(value) }.join(', ')})", name: name
  end
end
