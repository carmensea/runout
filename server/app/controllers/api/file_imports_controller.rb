module Api
  class FileImportsController < ApplicationController
    require_authentication
    before_action :require_import_enabled, only: %i[create create_listenbrainz]
    before_action :find_import, only: %i[show destroy]

    rate_limit store: Runout::RateLimitStore::STORE, to: 10, within: 1.hour, only: %i[create create_listenbrainz], by: -> { Current.user.id },
               with: -> { render json: { error: "rate_limited" }, status: :too_many_requests }

    def index
      render json: { imports: Current.user.file_imports.order(created_at: :desc, id: :desc).map(&:status_json) }
    end

    def show
      render json: @import.status_json
    end

    def create
      imports = ActiveRecord::Base.logger.silence(Logger::UNKNOWN) do
        SpotifyHistory::Upload.new(Current.user, params[:files]).call
      end
      render json: { imports: imports.map(&:status_json) }, status: :accepted
    rescue SpotifyHistory::Error => error
      render json: { error: error.code }, status: error.code == "too_large" ? :content_too_large : :unprocessable_content
    rescue ListeningStorage::DisabledError
      import_disabled
    rescue SystemCallError, IOError
      render json: { error: "internal" }, status: :service_unavailable
    end

    def create_listenbrainz
      import = ActiveRecord::Base.logger.silence(Logger::UNKNOWN) do
        ListenbrainzImport::Upload.new(Current.user, params[:files]).call
      end
      render json: { imports: [ import.status_json ] }, status: :accepted
    rescue ListenbrainzImport::Error => error
      render json: { error: error.code }, status: error.code == "too_large" ? :content_too_large : :unprocessable_content
    rescue ListeningStorage::DisabledError
      import_disabled
    rescue SystemCallError, IOError
      render json: { error: "internal" }, status: :service_unavailable
    end

    def destroy
      if SpotifyHistory::Removal.call(@import, by: Current.user)
        head :no_content
      else
        render json: { error: "import_parsing" }, status: :conflict
      end
    rescue ActiveRecord::RecordNotFound
      render json: { error: "not_found" }, status: :not_found
    end

    private

    def require_import_enabled
      provider = action_name == "create_listenbrainz" ? "listenbrainz_import" : FileImport::PROVIDER
      import_disabled unless ListeningStorage.enabled?(provider)
    end

    def import_disabled
      render json: { error: "import_disabled" }, status: :conflict
    end

    def find_import
      @import = Current.user.file_imports.find_by(id: params[:id])
      render json: { error: "not_found" }, status: :not_found unless @import
    end
  end
end
