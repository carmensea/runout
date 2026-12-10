require "fileutils"
require "tempfile"

module FileImports
  module RawFiles
    module_function

    def path(import)
      extension = import.provider == "listenbrainz" ? "zip" : "json"
      File.join(Rails.configuration.x.file_imports_root, import.user_id, "#{import.id}.#{extension}")
    end

    def write(import, input)
      target = path(import)
      dir = File.dirname(target)
      FileUtils.mkdir_p(dir, mode: 0o700)
      Tempfile.create("upload", dir, binmode: true) do |temp|
        input.rewind
        IO.copy_stream(input, temp)
        temp.close
        File.rename(temp.path, target)
      end
    end

    def remove_orphans
      root = Rails.configuration.x.file_imports_root.to_s
      Dir.glob("*/*.{json,zip}", base: root).each do |relative|
        user_id, filename = relative.split("/")
        next unless user_id.match?(/\A[0-9a-f-]{36}\z/) && filename.match?(/\A\d+\.(?:json|zip)\z/)

        target = File.join(root, relative)
        id = File.basename(filename, File.extname(filename))
        File.unlink(target) if File.mtime(target) <= 7.days.ago && !FileImport.exists?(user_id: user_id, id: id)
      rescue Errno::ENOENT
        next
      end
    end

    def remove(import)
      File.unlink(path(import))
    rescue Errno::ENOENT
      nil
    end
  end
end
