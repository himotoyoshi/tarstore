#!/usr/bin/env ruby
#
# Writes the list of the files of a store into a new DuckDB database, or
# into a Parquet file when OUT ends with .parquet: the path, the size and
# the time of each file, as the store shows them (the files in the tars,
# read from their indexes, and the files that are not in a tar). No sha256,
# and no contents are read. The same list as files-to-sqlite.rb.
#
#   ruby files-to-duckdb.rb [--depth N] [--index-dir DIR] [--force] ROOT OUT
#
# The table (in a database, its name is files):
#
#   path   VARCHAR   the path in the store, as tarstore list prints it
#   size   BIGINT    in bytes
#   mtime  BIGINT    in seconds since the epoch
#   packed TINYINT   1 for a file in a tar, 0 for a file that is not
#   raw    BLOB      the bytes of the path, only when it is not UTF-8 (else NULL)
#
# DuckDB and Parquet keep only UTF-8 text. In path, a byte that is not
# UTF-8 is written as \xFF (a backslash, x and two hex digits), and raw
# holds the real bytes. So raw IS NOT NULL tells which paths were written
# in this way.
#
# The rows are sorted by path, so the files under a directory are found
# fast without an index:
#
#   SELECT * FROM files WHERE path >= '2021/10/' AND path < '2021/100';
#   SELECT * FROM 'files.parquet' WHERE path >= '2021/10/' AND path < '2021/100';
#
# ('0' is the byte after '/'.) The root of the store and the time the list
# was made are in the table info (key, value) of a database, and in the
# key-value metadata of a Parquet file (parquet_kv_metadata). The list is
# the state at the time the script ran; it is not kept up to date.
#
# The script needs the command duckdb. It first writes the list as a CSV
# file beside OUT (about 60 bytes for each file), which is removed at the
# end. DuckDB reads it at once: this is much faster than one INSERT for
# each file. OUT is written under a temporary name and gets its name only
# when it is complete. An existing OUT is replaced only with --force. A
# directory that can not be read is reported on standard error, and the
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
  warn "usage: ruby files-to-duckdb.rb [--depth N] [--index-dir DIR] [--force] ROOT OUT"
  exit 2
end
root, out = args
parquet = out.downcase.end_with?(".parquet")
if File.exist?(out) and not force
  warn "files-to-duckdb: #{out} is already there (--force replaces it)"
  exit 1
end

# a field of the CSV file: in quotes, with a quote written twice
def field (text)
  return '"' + text.gsub('"', '""') + '"'
end

# [the path as UTF-8 text, the hex of its bytes or "" when it is UTF-8]
def text_of (bytes)
  text = bytes.dup.force_encoding(Encoding::UTF_8)
  if text.valid_encoding?
    return text, ""
  end
  shown = text.scrub { |bad| bad.unpack("C*").map { |byte| format("\\x%02X", byte) }.join }
  return shown, bytes.unpack("H*")[0]
end

# a SQL string literal
def quoted (text)
  return "'" + text.gsub("'", "''") + "'"
end

store     = TarStore::Store.new(root, depth: depth, index_dir: index_dir)
directory = File.dirname(out)
base      = ".#{File.basename(out)}.#{$$}"
csv       = File.join(directory, base + ".csv")
temporary = File.join(directory, base + ".tmp")
count  = 0
failed = 0
begin
  File.open(csv, "wb") { |file|
    # the directories still to list, the last one first
    pending = [""]
    until pending.empty?
      path = pending.pop
      begin
        listing = store.children(path)
      rescue SystemCallError, TarStore::Error => error
        warn "files-to-duckdb: #{( path.empty? ) ? "." : path}: #{error.message}"
        failed += 1
        next
      end
      next if listing.nil?
      above = ( path.empty? ) ? "".b : path.b + "/"
      listing.files.each { |info|
        text, raw = text_of(above + info.name.b)
        # nsec is told only for a file that is not in a tar
        packed = ( info.nsec.nil? ) ? 1 : 0
        file.write(field(text) + ",#{info.size},#{info.mtime},#{packed},#{raw}\n")
        count += 1
      }
      listing.dirs.reverse_each { |name| pending << ( above + name.b ) }
    end
  }
  made  = Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ")
  where = File.expand_path(root)
  rows  = "SELECT path, size, mtime, packed, unhex(raw) AS raw " \
          "FROM read_csv(#{quoted(csv)}, header = false, auto_detect = false, delim = ',', " \
          "quote = '\"', escape = '\"', columns = {'path': 'VARCHAR', 'size': 'BIGINT', " \
          "'mtime': 'BIGINT', 'packed': 'TINYINT', 'raw': 'VARCHAR'}) ORDER BY path"
  if parquet
    command = ["duckdb", "-c", "COPY (#{rows}) TO #{quoted(temporary)} " \
               "(FORMAT parquet, KV_METADATA {root: #{quoted(where)}, made: #{quoted(made)}});"]
  else
    command = ["duckdb", temporary, "-c",
               "CREATE TABLE files AS #{rows}; " \
               "CREATE TABLE info (key VARCHAR PRIMARY KEY, value VARCHAR); " \
               "INSERT INTO info VALUES ('root', #{quoted(where)}), ('made', #{quoted(made)});"]
  end
  unless system(*command, out: File::NULL)
    raise "duckdb failed (exit status #{$?.exitstatus})"
  end
  File.rename(temporary, out)
rescue Exception => error
  File.delete(temporary) if File.exist?(temporary)
  File.delete(temporary + ".wal") if File.exist?(temporary + ".wal")
  raise if error.is_a?(SignalException)
  warn "files-to-duckdb: #{error.message}"
  exit 1
ensure
  File.delete(csv) if File.exist?(csv)
  store.close
end
puts "#{count} files written to #{out}"
exit( ( failed == 0 ) ? 0 : 1 )
