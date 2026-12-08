module Api
  # GET /api/tracks/:key: one song for the signed-in user (Memories::Songs): its name and artist,
  # their own listening for it, the cover, and their memories about it. The user needs a visible
  # play or an existing memory about the song, whatever their role: the catalogue is shared between
  # accounts, so a song page is reached only through the user's own plays or memories. Remembering a
  # song never played here is a separate, planned feature that does not go through catalogue ids.
  class TracksController < ApplicationController
    require_authentication
    require_feature :memories

    def show
      track = Memories::Songs.resolve(params[:key]) or return head(:not_found)
      memories = Memories::Songs.memories_for(Current.user, track)
      return head(:not_found) unless memories.exists? || Memories::Songs.played?(Current.user, track)

      operator = Current.session.operator?
      detail = Memories::Songs.detail(Current.user, track).merge(memories: memories.map { |m| Memories::Serializer.memory(m, root: track, redact: operator) })
      render json: operator ? detail.merge(readOnly: true) : detail
    end
  end
end
