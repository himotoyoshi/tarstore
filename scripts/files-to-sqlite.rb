#!/usr/bin/env ruby
#
# Writes the list of the files of a store into a new SQLite database: the
# path, the size and the time of each file, as the store shows them (the
# files in the tars, read from their indexes, and the files that are not in
# a tar). No sha256, and no contents are read.
#
#   ruby files-to-sqlite.rb [--depth N] [--index-dir DIR] [--force] ROOT DB
#
# The database has one table:
#
#   CREATE TABLE files (
#     path   TEXT    NOT NULL,   -- the path in the store, as tarstore list prints it
#     size   INTEGER NOT NULL,   -- in bytes
#     mtime  INTEGER NOT NULL,   -- in seconds since the epoch
#     packed INTEGER NOT NULL    -- 1 for a file in a tar, 0 for a file that is not
#   );
#   CREATE UNIQUE INDEX files_path ON files (path);
#
# and a table info (key, value) with the root of the store and the time the
# list was made. A path that is not UTF-8 is stored as its bytes, in a TEXT
# value. The files under a directory are found with the index on path:
#
#   SELECT * FROM files WHERE path >= '2021/10/' AND path < '2021/100';
#
# ('0' is the byte after '/'.) The list is the state at the time the
# script ran; it is not kept up to date.
#
# The script needs the command sqlite3 (any version from 3.7). It writes
# the database under a temporary name beside DB, and gives it the name DB
# only when it is complete. An existing DB is replaced only with --force.
# A directory that can not be read is reported on standard error, and the
# exit status is then 1.
#
require "tarstore"

depth     = nil
index_dir = nil
force     = false
args      = []
until ARGV.empty?
  arg = ARGV.shift
  case arg
  when "--depth"     then depth = Integer(ARGV.shift.to_s, 10) rescue ( depth = :bad )
  when "--index-dir" then index_dir = ARGV.shift
  when "--force"     then force = true
  else args << arg
  end
end
if args.size != 2 or depth == :bad or ( index_dir and index_dir.empty? )
  warn "usage: ruby files-to-sqlite.rb [--depth N] [--index-dir DIR] [--force] ROOT DB"
  exit 2
end
root, database = args
if File.exist?(database) and not force
  warn "files-to-sqlite: #{database} is already there (--force replaces it)"
  exit 1
end

# a SQL literal of a path: its text, or its bytes when it is not UTF-8
def literal (bytes)
  text = bytes.dup.force_encoding(Encoding::UTF_8)
  if text.valid_encoding?
    return "'" + text.gsub("'", "''") + "'"
  end
  return "CAST(X'" + bytes.unpack("H*")[0] + "' AS TEXT)"
end

store = TarStore::Store.new(root, depth: depth, index_dir: index_dir)
temporary = File.join(File.dirname(database), ".#{File.basename(database)}.#{$$}.tmp")
count  = 0
failed = 0
begin
  # (its output is only what the pragmas answer)
  IO.popen(["sqlite3", "-bail", temporary], "w", out: File::NULL) { |sql|
    sql.puts "PRAGMA journal_mode = OFF;"
    sql.puts "PRAGMA synchronous = OFF;"
    sql.puts "CREATE TABLE files (path TEXT NOT NULL, size INTEGER NOT NULL, " \
             "mtime INTEGER NOT NULL, packed INTEGER NOT NULL);"
    sql.puts "CREATE TABLE info (key TEXT PRIMARY KEY, value TEXT);"
    sql.puts "BEGIN;"
    # the directories still to list, the last one first
    pending = [""]
    until pending.empty?
      directory = pending.pop
      begin
        listing = store.children(directory)
      rescue SystemCallError, TarStore::Error => error
        warn "files-to-sqlite: #{( directory.empty? ) ? "." : directory}: #{error.message}"
        failed += 1
        next
      end
      next if listing.nil?
      above = ( directory.empty? ) ? "".b : directory.b + "/"
      listing.files.each { |file|
        # nsec is told only for a file that is not in a tar
        packed = ( file.nsec.nil? ) ? 1 : 0
        sql.puts "INSERT INTO files VALUES (#{literal(above + file.name.b)}, #{file.size}, " \
                 "#{file.mtime}, #{packed});"
        count += 1
      }
      listing.dirs.reverse_each { |name| pending << ( above + name.b ) }
    end
    sql.puts "INSERT INTO info VALUES ('root', #{literal(File.expand_path(root).b)});"
    sql.puts "INSERT INTO info VALUES ('made', '#{Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ")}');"
    sql.puts "COMMIT;"
    sql.puts "CREATE UNIQUE INDEX files_path ON files (path);"
  }
  unless $?.success?
    raise "sqlite3 failed (exit status #{$?.exitstatus})"
  end
  File.rename(temporary, database)
rescue Exception => error
  File.delete(temporary) if File.exist?(temporary)
  raise if error.is_a?(SignalException)
  warn "files-to-sqlite: #{error.message}"
  exit 1
ensure
  store.close
end
puts "#{count} files written to #{database}"
exit( ( failed == 0 ) ? 0 : 1 )
