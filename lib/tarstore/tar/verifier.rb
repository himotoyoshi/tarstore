module TarStore

  #
  # Checks one tar file:
  #
  #   1. it can be walked from the beginning to the end
  #   2. the index, if there is one, agrees with what the walk found
  #   3. the content of every member agrees with the sha256 in the index
  #   4. the count and the total size agree with NAME.tar.list, if present
  #
  # With fill (Index.fill_hash), the sha256 values that the index lacks are computed and
  # written (the index is created if there is none).
  #
  class Verifier

    LIST_SUFFIX = ".list"
    SHOWN       = 10

    # what to do when the index lists members the tar does not hold (also said by tarstore index)
    LOST_MEMBERS_ADVICE = "if the tar is damaged, put back a good copy of it; if only the index is " +
                          "wrong, move it away and run tarstore index (its hashes are then lost)"

    class Result

      attr_reader :path, :problems, :notes
      # unchecked: members whose content had no sha256 to be compared with
      # (no index, or "-" in it) and got none saved either
      attr_accessor :files, :bytes, :filled, :unchecked

      #
      # What was read from the tar itself: { name bytes => Entry } with the
      # offset, size and sha256 of the member a reader gets under the name
      # (the last one, if a name is there twice), and the device and inode
      # of the tar. prune trusts these, not an index it opens afterwards.
      #
      attr_accessor :checked, :device, :inode

      # the walk through the tar (Scanner::Result): its directory entries and
      # headers, so that a caller need not walk the tar again
      attr_accessor :scan

      def initialize (path)
        @path     = path
        @problems = []
        @notes    = []
        @files    = 0
        @bytes    = 0
        @filled   = 0
        @unchecked = 0
        @checked  = {}
        @device   = nil
        @inode    = nil
        @scan     = nil
      end

      def ok?
        return @problems.empty?
      end

    end

    def self.verify (path, fill: false, index_dir: nil)
      return new(path, fill: fill, index_dir: index_dir).verify
    end

    def initialize (path, fill: false, index_dir: nil)
      @path      = path
      @fill      = fill
      @index_dir = ( fill ) ? Config.index_dir_to_write(path, index_dir) : Config.index_dir_for(path, index_dir)
      @result    = Result.new(path)
      @retimed   = false
      @mismatched = 0
      @newer_index = false
      @unreadable_head = false
      # the index lists members the tar does not hold: tarstore index does not make it again
      @lost_members = false
      # fill was asked for and the index could not be written
      @not_saved   = false
      # where in notes the advice about the time of the tar is (replaced once the index is written)
      @retimed_at = nil
    end

    def verify
      File.open(@path, "rb") { |file|
        begin
          verify_file(file)
        rescue Error => error
          # the result is of this tar: its path is not said again
          @result.problems << error.message.delete_prefix("#{@path}: ")
        end
      }
      return @result
    end

    private

    def verify_file (file)
      stat    = file.stat
      scan    = Scanner.scan(file)
      entries = scan.entries
      @result.files = entries.size
      @result.bytes = scan.bytes
      # a tar cut between two members, or with a header wiped out, reads
      # without error: only the end tells, so here it is a problem, not a note
      scan.warnings.each { |warning|
        if Scanner::END_PROBLEMS.include?(warning)
          @result.problems << warning
        else
          @result.notes << warning
        end
      }

      index_path, indexed = read_index(file, stat)
      unless indexed.nil?
        compare_with_index(entries, indexed)
      end
      missing = check_contents(file, entries, indexed || {})
      check_list(scan)
      entries.each { |entry| @result.checked[entry.name.b] = entry }
      @result.device = stat.dev
      @result.inode  = stat.ino
      @result.scan   = scan

      # what fill was asked for and could not do is a failure: the tar is not left checked
      if @fill and @result.ok? and ( missing > 0 or index_path.nil? or @retimed )
        if not TarStore.same_file?(@path, stat, follow_links: true)
          @result.problems << "hash not recorded: another file has the name of the tar now"
          @not_saved = true
        elsif write_index(index_path, entries, stat).nil?
          @result.problems << "hash not recorded: #{Index.no_place_text}"
          @not_saved = true
        else
          @result.filled = missing
          # the advice to make the index again is done with
          if @retimed
            @result.notes[@retimed_at] = "index given the time of the tar: #{index_path}"
          end
        end
      end
      @result.unchecked = missing - @result.filled
      if @result.unchecked > 0
        # the shape of the tar was checked, but its contents had nothing to be compared with
        # an index that is there but can not be used is a problem above; here only what it means
        what = if indexed.nil?
                 ( index_path.nil? ) ? "no index" : "the index can not be used"
               else
                 ( @result.unchecked == 1 ) ? "1 member has no hash in the index" :
                                              "#{@result.unchecked} members have no hash in the index"
               end
        # --fill-hash writes only when nothing is wrong; an index that is wrong is made again instead
        # while a content differs from its sha256, nothing is advised that would take it as right
        advice = if @result.ok? and index_path.nil?
                   # an index made beside the tar would hide one in a directory of indexes not given
                   "if its index is in a directory of indexes, give it with --index-dir; " +
                   "else tarstore index --fill-hash records what the tar holds now as right"
                 elsif @result.ok?
                   "tarstore index --fill-hash records what the tar holds now as right"
                 elsif @mismatched > 0
                   "see the members that do not match first"
                 elsif @newer_index
                   "check it with the tarstore that made the index"
                 elsif @not_saved
                   "tarstore index --fill-hash again, once the index can be written"
                 elsif @lost_members
                   LOST_MEMBERS_ADVICE
                 elsif @unreadable_head
                   "tarstore index does not write over an index it can not read; " +
                   "move it away first if it is to be made again without its hashes"
                 else
                   "tarstore index makes the index again from the tar"
                 end
        @result.notes << "#{what}: contents not checked (#{advice})"
      end
      return true
    end

    #
    # [the path of the index file or nil, {name bytes => Entry} or nil].
    # The index is the one the store opens (Index.open_for), so what is
    # checked and filled is what reads use; if none fits the tar, the
    # first made for a tar of its size, else the first one there. An
    # index that is unreadable or made for a tar of another size is a
    # problem, and is not compared.
    #
    # An index that records another time for the tar (the tar was copied
    # without its time) is compared member by member, which says more
    # than the time would. It is a note, not a problem; with fill the
    # index is written again with the time of the tar, and the note says so.
    #
    def read_index (file, stat)
      fitting = Index.open_for(@path, stat, index_dir: @index_dir, file: file)
      if fitting.nil?
        found = Index.candidates(@path, index_dir: @index_dir).select { |candidate| File.file?(candidate) }
        path  = found.find { |candidate| Index.records?(candidate, stat, time: false) } || found.first
      else
        path = fitting.path
        fitting.close
      end
      if path.nil?
        return nil, nil
      end
      begin
        index = Index.open(path)
      rescue NewerIndexError => error
        # not to be made again: only the tarstore that made it can check the tar with it
        @newer_index = true
        @result.problems << TarStore.message_of(error)
        return path, nil
      rescue FormatError => error
        # tarstore index does not write over it: the sha256 in its lines would be lost
        @unreadable_head = true
        @result.problems << "index can not be read: #{TarStore.message_of(error)}"
        return path, nil
      end
      begin
        unless index.tar_size == stat.size
          @result.problems << "index does not belong to this tar (size differs): #{path}"
          return path, nil
        end
        unless index.tar_mtime == stat.mtime.to_i
          @retimed    = true
          @retimed_at = @result.notes.size
          @result.notes << "index records another time for the tar (copied without its time?); " +
                           "tarstore index gives the index the new time: #{path}"
        end
        # lookups bisect the index, so its order is part of being right
        table    = {}
        lines    = 0
        previous = nil
        unsorted = false
        invalid  = 0
        # a line that can not be read is left out: the members of the others are still checked
        index.each(bad: proc { lines += 1; invalid += 1 }) { |entry|
          key      = entry.name.b
          lines   += 1
          unsorted = true if previous and ( previous <=> key ) >= 0
          previous = key
          table[key] = entry
        }
        if invalid > 0
          @result.problems << "index has #{invalid} #{( invalid == 1 ) ? "line" : "lines"} " +
                              "that can not be read: #{path}"
        end
        if unsorted
          @result.problems << "index is not sorted by name, or has a name twice: #{path}"
        end
        unless index.count == lines
          @result.problems << "index says #{index.count} entries but has #{lines}: #{path}"
        end
        unless index.last_line_complete?
          @result.problems << "index ends without a newline (the file was cut?): #{path}"
        end
        # listings read the table of directories alone, so it must agree with the member lines
        directories = index.directory_lines
        unless unsorted or ( directories == Index.directory_table_of(index.each_line_size) and
                             directories.size == index.directory_count )
          @result.problems << "index has a table of directories that does not agree with its members: #{path}"
        end
        return path, table
      rescue FormatError => error
        # a bad line, as a bad head: the tar and its contents are still checked
        @result.problems << "index can not be read: #{TarStore.message_of(error)}"
        return path, nil
      ensure
        index.close
      end
    end

    def compare_with_index (entries, indexed)
      scanned = {}
      entries.each { |entry| scanned[entry.name.b] = entry }
      report("not in the index", scanned.keys - indexed.keys)
      @lost_members = report("in the index but not in the tar", indexed.keys - scanned.keys)
      differing = scanned.keys.select { |key|
        other = indexed[key]
        other and [other.offset, other.size, other.mtime] != scanned[key].to_a[1, 3]
      }
      report("position, size or time differs from the index", differing)
      return true
    end

    def report (what, keys)
      if keys.empty?
        return false
      end
      shown = keys.sort.first(SHOWN).map { |key| TarStore.name_text(key) }
      rest  = keys.size - shown.size
      text  = "#{TarStore.count_of(keys.size, "member")} #{what}: #{shown.join(", ")}"
      text += " and #{rest} more" if rest > 0
      @result.problems << text
      return true
    end

    #
    # Reads every member in the order it lies in the tar. Sets the sha256
    # of each entry, and returns how many of them the index did not have.
    #
    def check_contents (file, entries, indexed)
      missing    = 0
      mismatched = []
      Index.fill_digests(file, entries).each { |entry|
        known = indexed[entry.name.b]
        if known.nil? or known.sha256.nil?
          missing += 1
        elsif known.sha256 != entry.sha256
          mismatched << entry.name.b
        end
      }
      report("whose content does not match the hash in the index", mismatched)
      @mismatched = mismatched.size
      return missing
    end

    #
    # NAME.tar.list is the output of "tar tvf". Only the number of files
    # and their total size are compared: the names in it can not be cut
    # out reliably, and their form depends on the tar and on the locale.
    #
    def check_list (scan)
      path = @path + LIST_SUFFIX
      unless File.file?(path)
        return false
      end
      files    = 0
      links    = 0
      bytes    = 0
      unparsed = 0
      File.foreach(path, mode: "rb") { |line|
        case line[0]
        when "-"
          files += 1
          if line =~ /\A-\S*\s+[^\s\/]+\/\S+\s+(\d+)\s/n
            bytes += $1.to_i
          else
            unparsed += 1
          end
        when "h"
          links += 1
        end
      }
      unless files == scan.files and links == scan.links
        @result.problems << "#{File.basename(path)} lists #{TarStore.count_of(files, "file")} and #{links} hard links, " +
                            "the tar has #{scan.files} and #{scan.links}"
      end
      if unparsed > 0
        @result.notes << "sizes in #{File.basename(path)} can not be read; only the count was compared"
      elsif bytes != scan.bytes
        @result.problems << "#{File.basename(path)} totals #{TarStore.count_of(bytes, "byte")}, the tar has #{scan.bytes}"
      end
      return true
    end

    # the path of the index written, or nil if there was no place for it
    def write_index (index_path, entries, stat)
      if index_path.nil?
        return Index.write_somewhere(@path, entries, stat.size, stat.mtime.to_i, index_dir: @index_dir)
      end
      begin
        return Index.write(index_path, entries, stat.size, stat.mtime.to_i, owner_from: @path)
      rescue SystemCallError => error
        return Index.not_written_at(index_path, error)
      end
    end

  end

  # Verifies a tar (Verifier). It writes nothing.
  def self.verify (path, index_dir: nil)
    return Verifier.verify(path, index_dir: index_dir)
  end

  class Index

    #
    # Verifies a tar as TarStore.verify does, then records in its index the
    # hash of each member that has none, from what the tar holds now (an
    # index is made if there is none). Nothing is written if anything is
    # wrong. Under the lock of the store the tar is in. A Verifier::Result,
    # whose filled is the number of hashes recorded.
    #
    def self.fill_hash (path, index_dir: nil)
      # made first: a directory of indexes the store does not take stops it before the lock file is made
      verifier = Verifier.new(path, fill: true, index_dir: index_dir)
      return TarStore.with_store_lock_above(path) { verifier.verify }
    end

  end

end
