require "json"
require "time"

require_relative "../tarstore"

module TarStore

  #
  # A Rack application that serves the files of a Store, whether they are
  # plain files or members of a tar.
  #
  #   run TarStore::Server.new("/data/cam")
  #
  #   GET /cam/2025/01/02/0900.jpg     the file
  #   GET /cam/2025/01/02/             the directory, one level, as HTML
  #                                    (as JSON with ?format=json, see listing_format)
  #
  # It needs no gem: a Rack application is only an object with #call.
  #
  class Server

    TYPES = {
      ".jpg"  => "image/jpeg",
      ".jpeg" => "image/jpeg",
      ".png"  => "image/png",
      ".gif"  => "image/gif",
      ".tif"  => "image/tiff",
      ".tiff" => "image/tiff",
      ".webp" => "image/webp",
      ".bmp"  => "image/bmp",
      ".svg"  => "image/svg+xml",
      ".csv"  => "text/csv",
      ".txt"  => "text/plain",
      ".log"  => "text/plain",
      ".html" => "text/html",
      ".json" => "application/json",
      ".xml"  => "application/xml",
      ".pdf"  => "application/pdf",
      ".nc"   => "application/x-netcdf",
      ".tar"  => "application/x-tar",
    }.freeze

    DEFAULT_TYPE = "application/octet-stream"

    #
    # The body of a large response: read from the file a chunk at a time.
    # The file is opened when the body is made, before the status is
    # sent: a file that can not be opened, or that is shorter than the part
    # asked for, is then an error with its own status, not a body cut short.
    #
    class FileBody

      CHUNK_SIZE = 65536

      def initialize (store, location, offset, length)
        # a loose file moved into a tar meanwhile (prune): the same content, from the tar
        @file, found = store.open_located(location)
        @position = found.offset + ( offset - location.offset )
        @length   = length
        begin
          if @file.size < @position + @length
            raise TruncatedError, "#{found.path} is cut short: #{@file.size} bytes, " +
                                  "and #{@length} at #{@position} were asked for"
          end
        rescue Exception
          @file.close
          raise
        end
      end

      def each
        begin
          position = @position
          left     = @length
          while left > 0
            data = TarStore.read_exactly(@file, [left, CHUNK_SIZE].min, position)
            yield data
            position += data.bytesize
            left     -= data.bytesize
          end
        ensure
          self.close
        end
        return self
      end

      # a Rack server calls it when it is done with the body, also when it never called each
      def close
        @file.close unless @file.closed?
        return nil
      end

    end

    #
    # The body of a listing as HTML, laid out like the index pages of
    # Apache: "Index of /path/", a table of name, last modified and size,
    # a row for the parent directory, directories first. One page without outside
    # files, made a row at a time (the server joins the rows, to give its length).
    #
    # The column heads sort the table, as Apache does: ?C=N (name), M
    # (time) or S (size), with ;O=A (ascending) or ;O=D. Directories stay
    # first, in the order of their name bytes (they have no time or size).
    #
    # The links are relative and have every byte outside A-Z a-z 0-9 - . _ ~
    # written as %XX, so that a name that is not valid UTF-8, or one with a
    # colon, can be followed.
    #
    class HtmlListing

      COLUMNS = { "N" => "Name", "M" => "Last modified", "S" => "Size" }.freeze

      STYLE = <<~CSS.gsub(/\n\s*/, "")
        :root{color-scheme:light dark;--fg:#1f2328;--muted:#656d76;--line:#d0d7de;
        --stripe:#f6f8fa;--hover:#eaeef2;--link:#0969da}
        @media (prefers-color-scheme:dark){:root{--fg:#e6edf3;--muted:#8d96a0;--line:#30363d;
        --stripe:#161b22;--hover:#1c2128;--link:#4493f8}}
        body{margin:2rem auto;max-width:64rem;padding:0 1rem;color:var(--fg);
        font:14px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI","Helvetica Neue",Arial,sans-serif}
        h1{font-size:1.4rem;font-weight:600;margin:0 0 1rem;word-break:break-all}
        a{color:var(--link);text-decoration:none}a:hover{text-decoration:underline}
        table{width:100%;border-collapse:collapse;border-top:1px solid var(--line);
        border-bottom:1px solid var(--line)}
        th{text-align:left;font-weight:600;border-bottom:1px solid var(--line)}
        th a{color:var(--fg)}th .order{color:var(--muted);font-weight:normal}
        th,td{padding:.3rem .75rem;white-space:nowrap}
        td.name{white-space:normal;word-break:break-all;width:100%}
        tbody tr:nth-child(even){background:var(--stripe)}tbody tr:hover{background:var(--hover)}
        td.time,td.size{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;
        font-variant-numeric:tabular-nums;color:var(--muted)}
        .size{text-align:right}
        .note{color:#bf3989;font-size:.85em;margin-left:.5em}
        address{margin-top:.75rem;color:var(--muted);font-style:normal;font-size:.85em}
      CSS

      # a name as valid UTF-8, to be shown
      def self.shown (name)
        return Server.escape_markup(Server.text_of(name))
      end

      #
      # [column, descending] asked for by the query (C=N|M|S, O=A|D, parts
      # parted by ";" or "&"); by name, ascending, if it does not say.
      #
      def self.order_of (query)
        column     = "N"
        descending = false
        query.to_s.split(/[;&]/).each { |pair|
          case pair
          when "C=N", "C=M", "C=S"
            column = pair[2]
          when "O=A"
            descending = false
          when "O=D"
            descending = true
          end
        }
        return column, descending
      end

      # a size the way Apache shows it: 512, 1.5K, 47K, 3.2M, 12G
      def self.short_size (size)
        if size < 1024
          return size.to_s
        end
        value = size.to_f
        unit  = nil
        ["K", "M", "G", "T", "P"].each { |name|
          value /= 1024
          unit   = name
          break if value < 1024
        }
        return ( value < 9.95 ) ? format("%.1f%s", value, unit) : format("%d%s", value.round, unit)
      end

      def initialize (path, listing, order = ["N", false])
        @path    = path
        @listing = listing
        @column, @descending = order
      end

      def each
        yield head
        unless @path.empty?
          yield "<tr><td class=\"name\"><a href=\"../\">Parent Directory</a></td>" \
                "<td class=\"time\"></td><td class=\"size\">-</td></tr>\n"
        end
        dirs = @listing.dirs.sort_by { |name| name.b }
        dirs.reverse! if @descending and @column == "N"
        dirs.each { |name|
          yield "<tr><td class=\"name\"><a href=\"#{Server.escape_path(name)}/\">" \
                "#{HtmlListing.shown(name)}/</a></td><td class=\"time\"></td>" \
                "<td class=\"size\">-</td></tr>\n"
        }
        sorted_files.each { |file|
          time = Time.at(file.mtime).strftime("%Y-%m-%d %H:%M")
          # outside the link, so that tools that read only the links see the plain name
          mark = ( file.unindexed ) ? "<span class=\"note\">(no index)</span>" : ""
          yield "<tr><td class=\"name\"><a href=\"#{Server.escape_path(file.name)}\">" \
                "#{HtmlListing.shown(file.name)}</a>#{mark}</td><td class=\"time\">#{time}</td>" \
                "<td class=\"size\" title=\"#{file.size} bytes\">#{HtmlListing.short_size(file.size)}</td></tr>\n"
        }
        count = "#{dirs.size} #{( dirs.size == 1 ) ? "directory" : "directories"}, " \
                "#{@listing.files.size} #{( @listing.files.size == 1 ) ? "file" : "files"}"
        yield "</tbody>\n</table>\n<address>#{count} &middot; tarstore #{VERSION}</address>\n" \
              "</body>\n</html>\n"
        return self
      end

      private

      def head
        title = HtmlListing.shown("/" + ( ( @path.empty? ) ? "" : @path + "/" ))
        cells = COLUMNS.map { |column, label|
          # the column sorted by now flips; another starts ascending
          descending = ( column == @column ) ? ( not @descending ) : false
          link  = "?C=#{column};O=#{( descending ) ? "D" : "A"}"
          arrow = ( column == @column ) ? " <span class=\"order\">#{( @descending ) ? "&darr;" : "&uarr;"}</span>" : ""
          kind  = { "N" => "name", "M" => "time", "S" => "size" }[column]
          "<th class=\"#{kind}\"><a href=\"#{link}\">#{label}</a>#{arrow}</th>"
        }
        return "<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n" \
               "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" \
               "<title>Index of #{title}</title>\n<style>#{STYLE}</style>\n</head>\n<body>\n" \
               "<h1>Index of #{title}</h1>\n<table>\n<thead><tr>#{cells.join}</tr></thead>\n<tbody>\n"
      end

      # the files in the order asked for; the name decides between equals
      def sorted_files
        files = @listing.files
        case @column
        when "M"
          files = files.sort_by { |file| [file.mtime, file.name.b] }
        when "S"
          files = files.sort_by { |file| [file.size, file.name.b] }
        else
          files = files.sort_by { |file| file.name.b }
        end
        files.reverse! if @descending
        return files
      end

    end

    attr_reader :store

    #
    #   store         : a Store, or the root directory of one
    #   types         : more content types, { ".ext" => "type/subtype" }
    #   cache_control : sent with files that come from a tar (nil for none)
    #   inline_limit  : files up to this size are read at once; larger
    #                   ones are sent a chunk at a time
    #   listing       : what a directory is answered with when the request
    #                   does not say: :html (the default) or :json; or
    #                   :none, no listing at all (see below)
    #   ignore        : names never shown (Ignore::DEFAULT); [] to show everything
    #   allow_remote  : answer requests that come from other machines
    #                   (false by default, see below)
    #
    # The other options are passed to Store.new.
    #
    # The server has no authentication. So without allow_remote: true, it
    # answers only requests that come from this machine, and every other
    # request is 403. The address is REMOTE_ADDR, as the Rack server gives
    # it: the other end of the connection, not what a header says. A
    # request without REMOTE_ADDR (a Unix socket) comes from this machine.
    # A reverse proxy on this machine needs no allow_remote: it is the proxy
    # that decides who can connect.
    #
    # With listing: :none, a file is served only to who knows its path.
    # Every directory is 404, as a path where nothing is, with or without the
    # "/", so a directory can not be told from nothing; and a tar
    # without an index is not served as a file, since its name is easy to
    # guess and it holds every file in it. This hides names, it is not access
    # control.
    #
    def initialize (store, types: {}, cache_control: "public, max-age=86400",
                    inline_limit: 1 << 20, listing: :html, ignore: Ignore::DEFAULT,
                    allow_remote: false, **options)
      unless listing == :json or listing == :html or listing == :none
        raise ArgumentError, "listing should be :json, :html or :none"
      end
      unless allow_remote == true or allow_remote == false
        raise ArgumentError, "allow_remote should be true or false"
      end
      @ignore = Ignore.new(ignore)
      if store.is_a?(Store) and not options.empty?
        raise ArgumentError, "options for the store go with its root, not with a Store: #{options.keys.join(", ")}"
      end
      @store         = ( store.is_a?(Store) ) ? store : Store.new(store, **options)
      @types         = TYPES.merge(types)
      @cache_control = cache_control
      @inline_limit  = inline_limit
      @listing       = listing
      @allow_remote  = allow_remote
    end

    def call (env)
      begin
        if @allow_remote == true or Server.local?(env["REMOTE_ADDR"])
          response = respond(env)
        else
          response = plain(403, REMOTE_REFUSED)
        end
      rescue NotFound
        response = plain(404, "not found")
      rescue Error, SystemCallError, IOError, EncodingError => error
        log(env, error)
        response = plain(500, "internal error")
      end
      if env["REQUEST_METHOD"] == "HEAD"
        return without_body(response)
      end
      return response
    end

    REMOTE_REFUSED = "forbidden: this server answers only requests from its own machine " \
                     "(allow_remote: true of TarStore::Server.new changes it)"

    # 127.x.x.x (each x from 0 to 255), ::1, and 127.x.x.x written as an IPv6 address
    LOCAL_ADDRESS = /\A(?:(?:::ffff:)?127(?:\.(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}|::1)\z/i

    #
    # True if a request with this REMOTE_ADDR comes from this machine. No
    # address (a Unix socket) is this machine; an address that is not
    # understood is not.
    #
    def self.local? (address)
      if address.nil?
        return true
      end
      # not text, or bytes that are no text: not understood
      unless address.is_a?(String) and address.valid_encoding?
        return false
      end
      if address.empty?
        return true
      end
      return LOCAL_ADDRESS.match?(address)
    end

    # undoes the %XX of a URL path; the result is a byte string
    def self.unescape (text)
      return text.b.gsub(/%([0-9A-Fa-f]{2})/) { $1.hex.chr }
    end

    #
    # A name as the path of a link: every byte outside A-Z a-z 0-9 - . _ ~
    # as %XX, so that any name, valid UTF-8 or not, goes there and back.
    #
    def self.escape_path (name)
      name = name.b
      unless NOT_PLAIN.match?(name)
        return name
      end
      return name.gsub(NOT_PLAIN) { |byte| PERCENT[byte.ord] }
    end

    NOT_PLAIN = /[^A-Za-z0-9\-._~]/n

    # "%00" .. "%FF"
    PERCENT = Array.new(256) { |byte| format("%%%02X", byte).freeze }.freeze

    MARKUP_ESCAPE = { "&" => "&amp;", "<" => "&lt;", ">" => "&gt;", "\"" => "&quot;" }.freeze

    # text in HTML, in an element or in an attribute in double quotes
    def self.escape_markup (text)
      unless MARKUP.match?(text)
        return text.dup
      end
      return text.gsub(MARKUP, MARKUP_ESCAPE)
    end

    MARKUP = /[&<>"]/

    # the methods answered; every other one is 405
    ALLOWED_METHODS = ["OPTIONS", "GET", "HEAD"].freeze

    # the ETag of a file
    def self.etag_of (mtime, size)
      return format("\"%x-%x\"", mtime, size)
    end

    # a name as valid UTF-8 ("?" for what is not), to be shown, or put in JSON
    def self.text_of (name)
      return TarStore.name_text(name.b).scrub("?")
    end

    private

    def respond (env)
      method = env["REQUEST_METHOD"]
      unless ALLOWED_METHODS.include?(method)
        status, headers, body = plain(405, "method not allowed")
        headers["allow"] = ALLOWED_METHODS.join(", ")
        return [status, headers, body]
      end
      if method == "OPTIONS"
        return [200, { "allow" => ALLOWED_METHODS.join(", "), "content-length" => "0" }, []]
      end
      head = ( method == "HEAD" )
      path = Server.unescape(env["PATH_INFO"].to_s)
      unless path.start_with?("/")
        return plain(404, "not found")
      end
      path = path[1..-1]
      if @ignore.ignored_path?(path)
        return plain(404, "not found")
      end
      if path.empty? or path.end_with?("/")
        if @listing == :none
          return plain(404, "not found")
        end
        return list(env, path.chomp("/"), head)
      end
      unless servable?(path)
        return plain(404, "not found")
      end
      location = @store.locate(path)
      if location.nil?
        # a directory is not looked for: it would answer apart from nothing
        if @listing == :none or not @store.directory?(path)
          refuse_unreadable(path, false)
          return plain(404, "not found")
        end
        return to_directory(env)
      end
      return serve(env, path, location, head)
    end

    #
    # Raises Errno::EACCES (500, with a line in the log) if a directory of
    # the store on the way to the path is one that this user may not use.
    # The store takes such a directory for none, and "not found" would be
    # the answer for what is there: a program that copies the tree would
    # leave it out without an error. With list, the path is a directory
    # that is to be listed, which needs the right to read it too. A link
    # on the way is not looked through, and a path that the store does not
    # take is not looked at.
    #
    def refuse_unreadable (path, list)
      parts = []
      unless path.empty?
        if Names.split_path(path).nil?
          return
        end
        parts = path.b.split("/", -1)
      end
      parts.pop unless list
      directory = @store.root.b
      ( [nil] + parts ).each_with_index { |part, index|
        directory = File.join(directory, part) unless part.nil?
        begin
          unless File.lstat(directory).directory?
            return
          end
        rescue SystemCallError
          # not there: nothing to tell
          return
        end
        unless File.executable?(directory) and ( index < parts.size or not list or File.readable?(directory) )
          raise Errno::EACCES, directory
        end
      }
    end

    #
    # The store answers nothing for paths with ".." or for the files it
    # keeps for itself (the tars, their indexes, the settings), except a
    # tar without an index, as a file. With listing: :none, that one is
    # not served either.
    #
    def servable? (path)
      if @listing != :none
        return true
      end
      parts = Names.split_path(path)
      return ( not parts.nil? and not @store.reserved_at?(parts[-1], parts.size) )
    end

    def serve (env, path, location, head)
      size    = location.size
      etag    = Server.etag_of(location.mtime, size)
      headers = {
        "content-type"  => type_of(path),
        "last-modified" => Time.at(location.mtime).httpdate,
        "etag"          => etag,
        "accept-ranges" => "bytes",
      }
      if location.source == :tar and @cache_control
        headers["cache-control"] = @cache_control
      end

      if not_modified?(env, etag, location.mtime)
        headers.delete("content-type")
        return [304, headers, []]
      end

      range = requested_range(env, etag, size)
      if range == :unsatisfiable
        status, error_headers, body = plain(416, "range not satisfiable")
        error_headers["content-range"] = "bytes */#{size}"
        return [status, error_headers, body]
      end

      if range.nil?
        status = 200
        start  = 0
        length = size
      else
        status = 206
        start, length = range
        headers["content-range"] = "bytes #{start}-#{start + length - 1}/#{size}"
      end
      headers["content-length"] = length.to_s

      if head
        body = []
      elsif length <= @inline_limit
        body = [@store.read_range(location, start, length)]
      else
        body = FileBody.new(@store, location, location.offset + start, length)
      end
      return [status, headers, body]
    end

    def not_modified? (env, etag, mtime)
      tags = env["HTTP_IF_NONE_MATCH"]
      unless tags.nil?
        return tags.split(",").any? { |tag|
          tag = tag.strip
          tag == "*" or tag.sub(/\AW\//, "") == etag
        }
      end
      since = env["HTTP_IF_MODIFIED_SINCE"]
      if since.nil?
        return false
      end
      begin
        return Time.httpdate(since).to_i >= mtime
      rescue ArgumentError
        return false
      end
    end

    #
    # nil for the whole file, :unsatisfiable, or [start, length].
    # Only a single range is honoured; anything else gets the whole file.
    #
    def requested_range (env, etag, size)
      header = env["HTTP_RANGE"]
      if header.nil?
        return nil
      end
      condition = env["HTTP_IF_RANGE"]
      if condition and condition != etag
        return nil
      end
      match = /\Abytes=(\d*)-(\d*)\z/.match(header.strip)
      if match.nil? or ( match[1].empty? and match[2].empty? )
        return nil
      end
      if match[1].empty?
        count = match[2].to_i
        if count == 0 or size == 0
          return :unsatisfiable
        end
        start = [size - count, 0].max
        return [start, size - start]
      end
      start = match[1].to_i
      if start >= size
        return :unsatisfiable
      end
      finish = ( match[2].empty? ) ? size - 1 : [match[2].to_i, size - 1].min
      if finish < start
        return nil
      end
      return [start, finish - start + 1]
    end

    def list (env, path, head)
      listing = visible(@store.children(path))
      if listing.nil?
        refuse_unreadable(path, true)
        return plain(404, "not found")
      end
      if listing_format(env) == :html
        headers = {
          "content-type"  => "text/html; charset=utf-8",
          "cache-control" => "no-cache",
          "vary"          => "Accept",
        }
        # made whole, as the JSON is, so that HEAD can say its length too
        html = "".b
        HtmlListing.new(path, listing, HtmlListing.order_of(env["QUERY_STRING"])).each { |part| html << part.b }
        headers["content-length"] = html.bytesize.to_s
        return [200, headers, ( head ) ? [] : [html]]
      end
      data = JSON.generate(
        "path"  => ( path.empty? ) ? "" : Server.text_of(path) + "/",
        "dirs"  => listing.dirs.map { |name| Server.text_of(name) },
        "files" => listing.files.map { |file|
          { "name" => Server.text_of(file.name), "size" => file.size, "mtime" => file.mtime }
        }
      )
      headers = {
        "content-type"   => "application/json",
        "content-length" => data.bytesize.to_s,
        "cache-control"  => "no-cache",
        "vary"           => "Accept",
      }
      return [200, headers, ( head ) ? [] : [data]]
    end

    # 301 to the same path with "/", for a directory asked for without it
    def to_directory (env)
      target = env["SCRIPT_NAME"].to_s + env["PATH_INFO"].to_s + "/"
      query  = env["QUERY_STRING"].to_s
      target += "?" + query unless query.empty?
      status, headers, body = plain(301, "moved permanently")
      headers["location"] = target
      return [status, headers, body]
    end

    #
    # :html or :json for a listing. Asked in this order: ?format= in the
    # query, application/json in Accept, text/html in Accept (browsers
    # send it), and then what the server was made with. Accept with only
    # */*, or no Accept at all, does not ask for either: curl, wget and
    # the tools that mount an index page get HTML unless the server was
    # made with listing: :json.
    #
    def listing_format (env)
      env["QUERY_STRING"].to_s.split("&").each { |pair|
        case pair
        when "format=json"
          return :json
        when "format=html"
          return :html
        end
      }
      accepted = []
      env["HTTP_ACCEPT"].to_s.downcase.split(",").each { |item|
        type, *parameters = item.split(";").map { |part| part.strip }
        # q=0 says "not this one"
        next if parameters.any? { |parameter| parameter.match?(/\Aq=0(\.0*)?\z/) }
        accepted << type.to_s
      }
      if accepted.include?("application/json")
        return :json
      end
      if accepted.include?("text/html")
        return :html
      end
      return @listing
    end

    # a listing without the ignored names (nil stays nil)
    def visible (listing)
      return @ignore.filter(listing)
    end

    def type_of (path)
      return @types[File.extname(path.b).downcase] || DEFAULT_TYPE
    end

    # the answer to HEAD: the same status and headers, and no body
    def without_body (response)
      status, headers, body = response
      if body.respond_to?(:close)
        body.close
      end
      return [status, headers, []]
    end

    def plain (status, message)
      body = message + "\n"
      return [status,
              { "content-type" => "text/plain", "content-length" => body.bytesize.to_s },
              [body]]
    end

    def log (env, error)
      errors = env["rack.errors"]
      unless errors.nil?
        errors.puts "tarstore: #{error.class}: #{TarStore.message_of(error)}"
      end
      return nil
    end

  end

end
