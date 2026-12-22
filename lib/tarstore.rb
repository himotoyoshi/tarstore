require_relative "tarstore/version"
require_relative "tarstore/errors"
require_relative "tarstore/operator/report"
require_relative "tarstore/tar/entry"
require_relative "tarstore/files"
require_relative "tarstore/store/names"
require_relative "tarstore/tar/header"
require_relative "tarstore/tar/scanner"
require_relative "tarstore/tar/index"
require_relative "tarstore/tar/entry_io"
require_relative "tarstore/tar/archive"
require_relative "tarstore/tar/verifier"
require_relative "tarstore/store/loose_tree"
require_relative "tarstore/tar/tar_writer"
require_relative "tarstore/operator/packer"
require_relative "tarstore/store/directory_view"
require_relative "tarstore/store/config"
require_relative "tarstore/store/glob"
require_relative "tarstore/store/store"
require_relative "tarstore/store/ignore"
require_relative "tarstore/store/status"
require_relative "tarstore/operator/keeper"
require_relative "tarstore/operator/sealer"
require_relative "tarstore/operator/pruner"
require_relative "tarstore/operator/repacker"
require_relative "tarstore/operator/unpacker"
require_relative "tarstore/operator/snapshotter"
require_relative "tarstore/operator/index_remover"
require_relative "tarstore/cli"

module TarStore

  #
  # Opens a tar archive for reading. With a block, the archive is closed
  # when the block returns. A tar without an index that fits it raises
  # NoIndexError, unless scan: true is given: then the whole tar is read
  # and its index kept in memory (nothing is written).
  #
  def self.open (path, index_dir: nil, scan: false)
    archive = Archive.new(path, index_dir: Config.index_dir_for(path, index_dir), scan: scan)
    unless block_given?
      return archive
    end
    begin
      return yield(archive)
    ensure
      archive.close
    end
  end

end
