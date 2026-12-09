require "zip"

module SpotifyHistory
  class Upload
    MAX_FILES = 20
    MAX_JSON_BYTES = 50.megabytes
    MAX_UPLOAD_BYTES = 250.megabytes
    AUDIO_FILENAME = /\AStreaming_History_Audio_.*\.json\z/
    Input = Data.define(:filename, :io, :size, :sha256)

    def initialize(user, files)
      @user = user
      @files = files
      @ignored_files = 0
      @new_raw_files = []
    end

    def call
      validate_files!
      ListeningStorage.writing_for(FileImport::PROVIDER) do
        with_inputs do |inputs|
          imports, queued = persist(inputs)
          queued.each { |import| enqueue(import) }
          imports
        end
      end
    end

    private

    def validate_files!
      unless @files.is_a?(Array) && @files.size.between?(1, MAX_FILES) &&
             @files.all? { |file| file.is_a?(ActionDispatch::Http::UploadedFile) } &&
             (zip? || @files.all? { |file| File.extname(file.original_filename.to_s).downcase == ".json" })
        raise Error, "invalid_files"
      end

      raise Error, "too_large" if @files.sum(&:size) > MAX_UPLOAD_BYTES ||
                                  (!zip? && @files.any? { |file| file.size > MAX_JSON_BYTES })
    end

    def zip?
      @files.one? && File.extname(@files.first.original_filename.to_s).downcase == ".zip"
    end

    def with_inputs
      temps = []
      inputs = if zip?
        zip_inputs(temps)
      else
        @files.map { |file| input(file.original_filename, file.tempfile) }
      end
      yield inputs
    ensure
      temps.each(&:close!)
    end

    def zip_inputs(temps)
      bytes = 0
      inputs = Zip::File.open(@files.first.tempfile.path) do |archive|
        archive.filter_map do |entry|
          name = entry.name.b
          if name.start_with?("/") || name.match?(/\A[A-Za-z]:/) || name.split("/").include?("..") || name.include?("\0")
            raise Error, "zip_invalid"
          end

          basename = File.basename(name)
          unless entry.file? && AUDIO_FILENAME.match?(basename)
            @ignored_files += 1
            next
          end

          raise Error, "too_large" if temps.size >= MAX_FILES || entry.size > MAX_JSON_BYTES

          limit = [ MAX_JSON_BYTES, MAX_UPLOAD_BYTES - bytes ].min
          temp = Tempfile.new("spotify-history", binmode: true)
          temps << temp
          copy_entry(entry, temp, limit)
          bytes += temp.size
          input(basename, temp)
        end
      end
      raise Error, "not_streaming_history" if inputs.empty?

      inputs
    rescue Zip::Error, Zlib::Error, EOFError
      raise Error, "zip_invalid"
    end

    def copy_entry(entry, temp, limit)
      size = 0
      crc = 0
      entry.get_input_stream do |stream|
        while (chunk = stream.read(64.kilobytes)) && !chunk.empty?
          size += chunk.bytesize
          raise Error, "too_large" if size > limit

          crc = Zlib.crc32(chunk, crc)
          temp.write(chunk)
        end
      end
      raise Error, "zip_invalid" unless size == entry.size && crc == entry.crc

      temp.flush
    end

    def input(filename, io)
      name = File.basename(filename.b.tr("\\", "/")).force_encoding(Encoding::UTF_8).scrub.delete("\0")
      Input.new(filename: name[0, 255], io: io, size: io.size, sha256: Digest::SHA256.file(io.path).hexdigest)
    end

    def persist(inputs)
      queued = []
      imports = @user.with_lock("FOR NO KEY UPDATE") do
        source = @user.listening_sources.find_or_create_by!(provider: FileImport::PROVIDER, external_account_id: "file:#{@user.id}") do |record|
          record.display_name = "Spotify history files"
          record.connected_at = Time.current
        end
        inputs.map do |input|
          import = @user.file_imports.lock.find_or_initialize_by(provider: FileImport::PROVIDER, sha256: input.sha256)
          next import unless import.new_record? || import.state == "failed"

          fresh = import.new_record?
          import.update!(listening_source: source, state: "received", original_filename: input.filename, byte_size: input.size,
                         counts: { ignored_files: @ignored_files }, started_at: nil, finished_at: nil, error_code: nil)
          @new_raw_files << import if fresh
          RawFiles.write(import, input.io)
          queued << import
          import
        end
      end
      [ imports.uniq(&:id), queued ]
    rescue StandardError
      @new_raw_files.each { |import| RawFiles.remove(import) }
      raise
    end

    def enqueue(import)
      enqueued = begin
        SpotifyHistoryImportJob.perform_later(import.id, import.user_id)
      rescue StandardError
        false
      end
      return if enqueued

      import.with_lock do
        import.update!(state: "failed", error_code: "internal", finished_at: Time.current) if import.state == "received"
      end
    rescue ActiveRecord::RecordNotFound
      nil
    end
  end
end
