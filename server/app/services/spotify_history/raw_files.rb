module SpotifyHistory
  module RawFiles
    module_function
    def path(import) = FileImports::RawFiles.path(import)
    def write(import, input) = FileImports::RawFiles.write(import, input)
    def remove_orphans = FileImports::RawFiles.remove_orphans
    def remove(import) = FileImports::RawFiles.remove(import)
  end
end
