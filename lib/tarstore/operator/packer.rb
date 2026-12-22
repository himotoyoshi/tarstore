
module TarStore

  #
  # Packs a directory into a tar file, and proves that the tar is right
  # before giving it its name.
  #
  #   1. list the directory
  #   2. write .tarstore-part-NAME.tar, read it back and compare (TarWriter)
  #   3. list the directory again; if anything changed meanwhile, stop
  #   4. name the part NAME.tar, read-only, and write the index (TarWriter)
  #
  # The directory is only read. Nothing in it is changed or removed. If a
  # step fails, the part is removed and PackError is raised (a run that
  # is killed leaves it, and the next run writes over it); a file named
  # NAME.tar is always a tar that passed.
  #
  class Packer

    SLURP_LIMIT = TarWriter::SLURP_LIMIT

    #
    #   path       : the tar file
    #   files      : the number of files packed
    #   links      : how many of them are hard links to another one
    #   bytes      : the total size of the contents
    #   skipped    : member names of what was left out (symbolic links, special
    #                files, names the store keeps for itself)
    #   index_path : the index file (a tar is not made without one)
    #   left       : what was left out, as LooseTree::Left (with why)
    #
    #   unread     : [Member, error] of the files left out because they could
    #                not be read (with skip_unreadable)
    #
    Result = Struct.new(:path, :files, :links, :bytes, :skipped, :index_path, :left, :unread)

    # the directory as it was listed (LooseTree), or only the files chosen
    Listing = Struct.new(:dirs, :files, :left)

    # the orders of the files in a tar: :inode (fast to read from a disk) or :name
    ORDERS = [:inode, :name].freeze

    def self.check_order (order)
      unless ORDERS.include?(order)
        raise ArgumentError, "order should be :inode or :name"
      end
      return order
    end

    # Packer.new(directory, **options).pack
    def self.pack (directory, **options)
      return new(directory, **options).pack
    end

    #
    #   into        : the tar to make (default: the directory + ".tar")
    #   order       : :inode (fast to read from a disk) or :name
    #   slurp_limit : files up to this size are read whole before their
    #                 header is written
    #   only        : member names; only these files are packed, and no
    #                 directory entries are written (for the files that
    #                 arrived after the directory was packed)
    #   place       : [depth, level] of the directory in its store (seal gives
    #                 it); nil to learn it from the nearest tarstore.yml
    #                 above. Which tar files inside are plain files depends
    #                 on it (Names.reserved_at?)
    #   index_beside : the index goes beside the tar or nowhere, never under
    #                  an index directory (snapshot: a copy that is carried
    #                  away must hold its indexes)
    #   new_part     : the part is made anew (O_EXCL), and a part already
    #                  there is an error instead of being written over
    #                  (snapshot removes what a stopped run left first)
    #   tar_mode     : the mode of the tar made (read-only)
    #   index_mode   : the mode of its index (default: 0644 less the umask)
    #   skip_unreadable : files and directories that can not be read for a lost
    #                  sector or corrupt data are left out (see TarWriter);
    #                  the tar holds what could be read (snapshot only)
    #   lost         : as TarWriter takes it
    #
    def initialize (directory, into: nil, order: :inode, index_dir: nil, slurp_limit: SLURP_LIMIT,
                    only: nil, place: nil, index_beside: false, new_part: false, tar_mode: 0444,
                    index_mode: nil, skip_unreadable: false, lost: nil)
      Packer.check_order(order)
      @directory   = TarStore.full_path(directory)
      @into        = TarStore.full_path(into || @directory + ".tar")
      @order       = order
      @depth, @level = place || Config.place_in_store(@directory)
      # a tar put in a store at another level than its depth is read by no one (a tar made
      # outside the store, as a copy of a part of it, is not read by the store at all)
      if place.nil?
        root, depth, level = Config.store_above(@into)
        unless root.nil? or depth.nil? or depth == level
          raise PackError, "#{@into} would be at level #{level} of the store #{root}, whose tars are " +
                           "at level #{depth}: give a directory at that level"
        end
      end
      @writer      = TarWriter.new(@into, owner_from: @directory,
                                   index_dir: Config.index_dir_to_write(@into, index_dir),
                                   index_beside: index_beside, new_part: new_part,
                                   tar_mode: tar_mode, index_mode: index_mode, slurp_limit: slurp_limit,
                                   skip_unreadable: skip_unreadable, lost: lost)
      @skip_unreadable = skip_unreadable
      @owners      = TarWriter::OwnerNames.new
      @only        = nil
      unless only.nil?
        @only = {}
        only.each { |name| @only[name.b] = true }
      end
      if @into.start_with?(@directory + "/")
        raise ArgumentError, "the tar can not be inside the directory it packs: #{@into}"
      end
      # D.tar must read back as the tar of D, as seal and snapshot ask
      if into.nil?
        problem = Names.tar_name_problem(File.basename(@directory))
        unless problem.nil?
          raise PackError, "#{@directory} can not be packed: #{problem}"
        end
      elsif not Config.store_above(@into).nil?
        # in a store, a tar is read as the tar of the directory of its name
        name    = File.basename(@directory)
        stem, number = Names.parse_tar_name(File.basename(@into))
        if stem == name.b and number == Names::REPACK
          raise PackError, "#{@into} is the name that tarstore repack gives its new tar while it works: " +
                           "the tar of #{name} is #{name}.tar"
        end
        unless stem == name.b
          raise PackError, "#{@into} is in a store, where it would be read as the tar of another " +
                           "directory: the tar of #{name} is #{name}.tar"
        end
      end
      # D.tar.repack beside it is the new tar of a repack that stopped: readers look in it first,
      # and a D.tar made now would keep repack from going on
      stem, number = Names.parse_tar_name(File.basename(@into))
      if number == Names::BASE
        repack_tar = File.join(File.dirname(@into), Names.repack_name(TarStore.name_text(stem)))
        unless TarStore.link_stat(repack_tar).nil?
          raise PackError, "#{repack_tar} is there: a run of tarstore repack stopped; " +
                           "run tarstore repack on the directory first"
        end
      end
    end

    # the TarWriter that writes the tar (its steps can be watched, as tests do)
    attr_reader :writer

    def pack
      # asked first: a directory that was packed and then removed is "already done" too
      @writer.check_name_free
      check_directory
      before  = list_directory
      written = @writer.write(members_of(before), before_naming: proc {
        unless LooseTree.signature(list_directory) == LooseTree.signature(before)
          raise PackError, "the directory changed while it was being packed: #{@directory}"
        end
        if @writer.skipped.size > 0 and @writer.skipped.size == before.files.size
          raise NothingReadError, "none of its files could be read: #{@directory}"
        end
      })
      entries = written.entries
      places  = entries.map { |entry| [entry.offset, entry.size] }.uniq
      return Result.new(@into, entries.size, entries.size - places.size,
                        places.map { |_, size| size }.sum, before.left.map { |left| left.name },
                        written.index_path, before.left, @writer.skipped)
    end

    private

    #
    # The directory must be a real directory. Given through a symbolic link it
    # is refused: the listing does not follow links, so the tar would come
    # out empty. The tar must not land inside the directory either, by
    # whatever links its path goes.
    #
    def check_directory
      stat = TarStore.check_directory(@directory, error: PackError, follow_links: false)
      if stat.symlink?
        raise PackError, "the directory is a symbolic link, give the real directory: #{@directory}"
      end
      begin
        real_directory = File.realpath(@directory).b
        real_into   = File.join(File.realpath(File.dirname(@into)).b, File.basename(@into).b)
      rescue SystemCallError => error
        raise PackError, "no place for the tar: #{TarStore.message_of(error)}"
      end
      # the same mistake as in initialize, only through links
      if real_into.start_with?(real_directory + "/")
        raise ArgumentError, "the tar can not be inside the directory it packs: #{@into}"
      end
      return true
    end

    # ----- listing the directory ---------------------------------------------

    def list_directory
      begin
        tree = LooseTree.new(@directory, @depth, @level)
      rescue SystemCallError => error
        raise PackError, "can not list the directory: #{TarStore.message_of(error)}"
      end
      # a directory that can not be listed would be missing from the tar unseen
      unreadable = tree.left.find { |left|
        ( left.why == LooseTree::UNREADABLE or left.why == LooseTree::LOST ) and
          not ( @skip_unreadable and TarStore.unreadable?(left.error) )
      }
      unless unreadable.nil?
        raise PackError, "can not list the directory: #{TarStore.message_of(unreadable.error)}"
      end
      if @only.nil?
        return Listing.new(tree.dirs, tree.files, tree.left)
      end
      chosen = tree.files.select { |file| @only.key?(file.name.b) }
      unless chosen.size == @only.size
        raise PackError, "some of the files to pack are not in the directory: #{@directory}"
      end
      return Listing.new([], chosen, [])
    end

    # ----- the members --------------------------------------------------

    #
    # The members in the order they are written: directory by directory, the
    # entry of a directory, then what is in it. That is the order tar itself
    # writes, and the one every tar restores the time and the mode of a
    # directory from. (GNU tar sets them as soon as a member outside the
    # directory follows; a file of that directory met later would change the
    # time again.)
    #
    # With the order :inode, the files of one directory are written by inode
    # number, which is fast to read from a disk, and the directories inside
    # it after them. With :name, files and directories go together by name.
    #
    def members_of (listing)
      members  = []
      if listing.dirs.empty?
        # chosen files only (see only:): no directory entries
        in_order(listing.files).each { |file| members << TarWriter.loose_member(file, @owners) }
        return members
      end
      inside = {}
      ( listing.dirs[1..-1] + listing.files ).each { |source|
        parent = source.name.b[0, source.name.b.rindex("/")]
        ( inside[parent] ||= [] ) << source
      }
      add_directory(members, listing.dirs[0], inside)
      return members
    end

    def in_order (sources)
      if @order == :name
        return sources.sort_by { |source| source.name.b }
      end
      files, directories = sources.partition { |source| source.stat.file? }
      return files.sort_by { |file| [file.stat.ino, file.name.b] } +
             directories.sort_by { |directory| directory.name.b }
    end

    def add_directory (members, directory, inside)
      members << TarWriter.loose_member(directory, @owners)
      in_order(inside[directory.name.b] || []).each { |source|
        if source.stat.directory?
          add_directory(members, source, inside)
        else
          members << TarWriter.loose_member(source, @owners)
        end
      }
      return members
    end

  end

  #
  # Packs a directory (Packer). A tar that goes into a store is made under
  # the lock of that store: by where the tar goes, not where the directory is.
  #
  def self.pack (directory, into: nil, order: :inode, index_dir: nil, only: nil)
    tar = TarStore.full_path(into || TarStore.full_path(directory) + ".tar")
    # a directory of indexes the store does not take stops it before the lock file is made
    place = Config.index_dir_for(tar, index_dir)
    return with_store_lock_above(tar) {
      begin
        Packer.pack(directory, into: into, order: order, index_dir: index_dir, only: only)
      rescue ExistsError
        # a tar without an index is not read: it is not done
        stat = TarStore.link_stat(tar)
        unless stat.nil? or Index.exists_for?(tar, stat, index_dir: place)
          raise PackError, "already exists, but: #{Index.no_index_text(tar, index_dir: place)}"
        end
        raise
      end
    }
  end

end
