module TarStore

  #
  # The loose files of a directory as pack takes them: the directories and the
  # regular files under it, in byte order of their names, and what is
  # left out with why. No symbolic link is followed.
  #
  # Pack, seal, prune, snapshot and status all list a directory here, so
  # that what one of them counts, packs late or removes is what pack
  # puts in the tar.
  #
  # A directory inside that can not be listed is not an error here: it is
  # left out as UNREADABLE, with the error, and the rest is listed.
  # Pack refuses such a listing; prune keeps what it can not see.
  #
  class LooseTree

    #
    #   name : the path from the parent of the directory ("2025/01/a.jpg"),
    #          which is the member name in the tar
    #   path : the path on the disk
    #   stat : its lstat
    #
    Item = Struct.new(:name, :path, :stat)

    # name and path as in Item; why is one of the texts below; error, for UNREADABLE
    Left = Struct.new(:name, :path, :why, :error)

    RESERVED   = "a name the store keeps for itself"
    # .tarstore-...: a working file of a tarstore run that stopped, or of one running now
    LEFT_OVER  = "left by a tarstore run that stopped, or in use by one running now"
    LINK       = "a symbolic link"
    NOT_A_FILE = "not a file"
    UNREADABLE = "a directory that can not be listed"
    LOST       = "can not be looked at"

    #
    #   dirs  : Item of every directory, the directory itself first
    #   files : Item of every regular file
    #   left  : Left of what pack leaves out
    #
    attr_reader :dirs, :files, :left

    #
    # What must be the same before and after a tar is written of a listing
    # (a LooseTree, or anything with its dirs, files and left): every name,
    # and for every file what TarStore.state_of gives.
    #
    def self.signature (listing)
      return [listing.dirs.map { |dir| dir.name },
              listing.files.map { |file| [file.name, TarStore.state_of(file.stat)] },
              listing.left.map { |left| [left.name, left.why] }]
    end

    #
    # depth and level are those of the directory in its store (see
    # Config.place_in_store): which tar files in it are plain files, and
    # which belong to the store, depends on them (Names.reserved_at?).
    # SystemCallError if the directory itself is not there.
    #
    def initialize (directory, depth, level)
      @depth = depth
      @dirs  = []
      @files = []
      @left  = []
      visit(directory, TarStore.name_text(File.basename(directory)), File.lstat(directory), level)
    end

    private

    def visit (path, name, stat, level)
      if stat.directory?
        @dirs << Item.new(name, path, stat)
        begin
          children = TarStore.children_of(path)
        rescue Errno::ENOENT
          # removed meanwhile
          return false
        rescue SystemCallError => error
          @left << Left.new(name, path, UNREADABLE, error)
          return false
        end
        children.sort_by { |child| child.b }.each { |child|
          inner = File.join(path, child)
          label = name + "/" + child
          if Names.reserved_at?(child, level + 1, @depth)
            # x.tar, .tarstore-*, tarstore.yml, ...
            why = ( Names.left_over?(child) ) ? LEFT_OVER : RESERVED
            @left << Left.new(label, inner, why)
            next
          end
          begin
            found = File.lstat(inner)
          rescue Errno::ENOENT
            # removed meanwhile
            next
          rescue SystemCallError => error
            # a bad sector under its entry: not taken as missing
            @left << Left.new(label, inner, LOST, error)
            next
          end
          visit(inner, label, found, level + 1)
        }
      elsif stat.file?
        @files << Item.new(name, path, stat)
      elsif stat.symlink?
        @left << Left.new(name, path, LINK)
      else
        @left << Left.new(name, path, NOT_A_FILE)
      end
      return true
    end

  end

end
