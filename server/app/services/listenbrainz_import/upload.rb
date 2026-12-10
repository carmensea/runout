require "zip"

module ListenbrainzImport
  class Upload
    PROVIDER = "listenbrainz".freeze
    STORAGE_PROVIDER = "listenbrainz_import".freeze
    MAX_UPLOAD_BYTES = 250.megabytes
    MAX_ENTRY_BYTES = 50.megabytes
    MAX_TOTAL_BYTES = 1.gigabyte
    MAX_LISTEN_FILES = 600
    LISTEN_FILE = %r{\Alistens/(\d{4})/([1-9]|1[0-2])\.jsonl\z}

    def initialize(user, files)
      @user = user
      @files = files
    end

    def call
      validate_file!
      username, ignored = inspect_archive
      ListeningStorage.writing_for(STORAGE_PROVIDER) { persist(username, ignored) }
    rescue Zip::Error, Zlib::Error, EOFError
      raise Error, "zip_invalid"
    end

    private

    def validate_file!
      valid = @files.is_a?(Array) && @files.one? && @files.first.is_a?(ActionDispatch::Http::UploadedFile) &&
              File.extname(@files.first.original_filename.to_s).downcase == ".zip"
      raise Error, "invalid_files" unless valid
      raise Error, "too_large" if file.size > MAX_UPLOAD_BYTES
    end

    def file = @files.first

    def inspect_archive
      total = 0
      listens = 0
      ignored = 0
      user = nil
      Zip::File.open(file.tempfile.path) do |archive|
        archive.each do |entry|
          validate_name!(entry.name.b)
          unless entry.file?
            ignored += 1
            next
          end

          raise Error, "too_large" if entry.size > MAX_ENTRY_BYTES || total + entry.size > MAX_TOTAL_BYTES
          total += entry.size
          bytes = validated_bytes(entry, capture: entry.name == "user.json")
          if entry.name == "user.json"
            raise Error, "zip_invalid" if user
            user = parse_user(bytes)
          elsif LISTEN_FILE.match?(entry.name)
            listens += 1
            raise Error, "too_large" if listens > MAX_LISTEN_FILES
          else
            ignored += 1
          end
        end
      end
      raise Error, "not_listenbrainz_export" unless user && listens.positive?

      [ user, ignored ]
    end

    def validate_name!(name)
      invalid = name.start_with?("/") || name.match?(/\A[A-Za-z]:/) || name.tr("\\", "/").split("/").include?("..") || name.include?("\0")
      raise Error, "zip_invalid" if invalid
    end

    def validated_bytes(entry, capture: false)
      size = 0
      crc = 0
      bytes = +"".b if capture
      entry.get_input_stream do |stream|
        while (chunk = stream.read(64.kilobytes)) && !chunk.empty?
          size += chunk.bytesize
          raise Error, "too_large" if size > MAX_ENTRY_BYTES
          crc = Zlib.crc32(chunk, crc)
          bytes << chunk if capture
        end
      end
      raise Error, "zip_invalid" unless size == entry.size && crc == entry.crc
      bytes
    end

    def parse_user(bytes)
      data = JSON.parse(bytes.force_encoding(Encoding::UTF_8))
      username = data["username"] if data.is_a?(Hash)
      raise Error, "not_listenbrainz_export" unless username.is_a?(String) && username.present? && !username.include?("\0")

      username
    rescue JSON::ParserError, Encoding::CompatibilityError
      raise Error, "not_listenbrainz_export"
    end

    def persist(username, ignored)
      queued = false
      new_import = nil
      import = @user.with_lock("FOR NO KEY UPDATE") do
        source = @user.listening_sources.listenbrainz_accounts.find_by(external_account_id: username) || file_source
        record = @user.file_imports.lock.find_or_initialize_by(provider: PROVIDER, sha256: Digest::SHA256.file(file.tempfile.path).hexdigest)
        next record unless record.new_record? || record.state == "failed"

        new_import = record if record.new_record?
        queued = true
        record.update!(listening_source: source, state: "received", original_filename: safe_name, byte_size: file.size,
                       counts: { ignored_files: ignored }, started_at: nil, finished_at: nil, error_code: nil)
        FileImports::RawFiles.write(record, file.tempfile)
        record
      end
      enqueue(import) if queued
      import
    rescue StandardError
      FileImports::RawFiles.remove(new_import) if new_import
      raise
    end

    def file_source
      @user.listening_sources.find_or_create_by!(provider: PROVIDER, external_account_id: "file:#{@user.id}") do |source|
        source.display_name = "ListenBrainz export files"
        source.connected_at = Time.current
      end
    end

    def safe_name
      File.basename(file.original_filename.to_s.b.tr("\\", "/")).force_encoding(Encoding::UTF_8).scrub.delete("\0")[0, 255]
    end

    def enqueue(import)
      enqueued = ListenbrainzImportJob.perform_later(import.id, import.user_id)
      return if enqueued

      import.update!(state: "failed", error_code: "internal", finished_at: Time.current) if import.state == "received"
    rescue StandardError
      import.update!(state: "failed", error_code: "internal", finished_at: Time.current) if import.persisted? && import.state == "received"
    end
  end
end
