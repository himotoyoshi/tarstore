require "strscan"
require "time"

require_relative "../tarstore"

module TarStore

  #
  # Read-only WebDAV (RFC 4918, class 1, no locks) for Server: OPTIONS and
  # PROPFIND. Nothing here writes; every method that would is
  # answered 405 by Server.
  #
  class Server

    ALLOWED_METHODS = ["OPTIONS", "GET", "HEAD", "PROPFIND"].freeze

    # what is answered with listing: :none, which turns WebDAV off
    READING_METHODS = ["OPTIONS", "GET", "HEAD"].freeze

    # the largest PROPFIND body read
    PROPFIND_LIMIT = 65536

    # the most properties one PROPFIND may ask for, and the longest name of one
    PROPERTY_LIMIT      = 64
    PROPERTY_NAME_LIMIT = 128

    XML_NAME      = /[A-Za-z_][\w.\-]*/n
    XML_QNAME     = /#{XML_NAME}(?::#{XML_NAME})?/n
    XML_ATTRIBUTE = /(#{XML_QNAME})\s*=\s*(?:"([^"<]*)"|'([^'<]*)')/n
    XML_TAG       = %r{<(/?)(#{XML_QNAME})((?:\s+#{XML_QNAME}\s*=\s*(?:"[^"<]*"|'[^'<]*'))*)\s*(/?)>}n
    # what carries no element: comments, CDATA, processing instructions, a DOCTYPE
    XML_SKIPPED   = /<!--.*?-->|<!\[CDATA\[.*?\]\]>|<\?.*?\?>|<!DOCTYPE[^<>\[]*(?:\[[^\]]*\])?\s*>/mn
    XML_ENTITIES  = { "&amp;" => "&", "&lt;" => "<", "&gt;" => ">", "&quot;" => "\"", "&apos;" => "'" }.freeze

    # characters XML 1.0 can not carry (CR would come back as LF)
    NOT_IN_XML = /[\u0000-\u0008\u000B-\u001F\uFFFE\uFFFF]/

    #
    # One resource of a PROPFIND answer.
    #
    #   path      : its path in the store (bytes, no leading or trailing "/")
    #   directory : true for a directory
    #   size, mtime, type : of a file
    #
    Resource = Struct.new(:path, :directory, :size, :mtime, :type)

    #
    # The body of a 207 Multi-Status, in parts of about CHUNK bytes, so
    # that a directory of many thousand files is not built up as one
    # string, and is not written to the client one small part at a time.
    #
    class MultiStatus

      CHUNK = 65536

      # the most times of last change kept, as HTTP dates, in one answer
      DATES_KEPT = 4096

      #
      #   prefix    : what the server is mounted at (SCRIPT_NAME)
      #   resources : an Enumerable of Resource
      #   request   : [:allprop] / [:propname] / [:prop, [[namespace, name], ...]]
      #
      def initialize (prefix, resources, request)
        # bytes, like the hrefs and names that follow it
        @prefix    = prefix.b
        @resources = resources
        @request   = request
        @dates     = {}
        @types     = {}
        # a namespace other than DAV: is declared once, at the top, as N0, N1, ...
        @prefixes  = {}
        if request[0] == :prop
          request[1].each { |namespace, _name|
            unless namespace == "DAV:" or namespace.empty? or @prefixes.key?(namespace)
              @prefixes[namespace] = "N#{@prefixes.size}"
            end
          }
        end
      end

      def each
        declarations = @prefixes.map { |namespace, prefix|
          " xmlns:#{prefix}=\"#{Server.escape_markup(namespace)}\""
        }.join
        # every part is bytes: an href may hold any byte, a name is UTF-8
        buffer = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<D:multistatus xmlns:D=\"DAV:\"#{declarations}>\n".b
        @resources.each { |resource|
          response(buffer, resource)
          if buffer.bytesize >= CHUNK
            yield buffer
            buffer = String.new(capacity: CHUNK + 4096, encoding: Encoding::BINARY)
          end
        }
        yield buffer << "</D:multistatus>\n"
        return self
      end

      private

      # adds the <D:response> of a resource to text (bytes)
      def response (text, resource)
        href = @prefix + "/" + Server.escape_path(resource.path, slash: true)
        href << "/" if resource.directory and not resource.path.empty?
        values = values_of(resource)
        text << "<D:response><D:href>" << Server.escape_markup(href) << "</D:href>"
        case @request[0]
        when :propname
          propstat(text, values.keys.map { |name| "<D:#{name}/>" }, "200 OK")
        when :prop
          found   = []
          missing = []
          @request[1].each { |namespace, name|
            if namespace == "DAV:" and values.key?(name)
              found << values[name]
            else
              missing << empty_element(namespace, name)
            end
          }
          # a response holds at least one propstat, even for an empty <D:prop/>
          propstat(text, found, "200 OK") unless found.empty? and not missing.empty?
          propstat(text, missing, "404 Not Found") unless missing.empty?
        else
          propstat(text, values.values, "200 OK")
        end
        return text << "</D:response>\n"
      end

      def propstat (text, elements, status)
        text << "<D:propstat><D:prop>"
        # only a displayname may be other than ASCII; it is copied as bytes
        elements.each { |element| text << ( ( element.ascii_only? ) ? element : element.b ) }
        return text << "</D:prop><D:status>HTTP/1.1 " << status << "</D:status></D:propstat>"
      end

      # the element of a time of last change, kept for the times seen (files packed together often share one)
      def last_modified (mtime)
        element = @dates[mtime]
        if element.nil?
          @dates.clear if @dates.size >= DATES_KEPT
          element = @dates[mtime] = "<D:getlastmodified>#{Time.at(mtime).httpdate}</D:getlastmodified>".freeze
        end
        return element
      end

      # the element of a content type, kept for the types seen
      def content_type (type)
        return @types[type] ||= "<D:getcontenttype>#{Server.escape_markup(type)}</D:getcontenttype>".freeze
      end

      def empty_element (namespace, name)
        case namespace
        when "DAV:"
          return "<D:#{name}/>"
        when ""
          return "<#{name}/>"
        else
          return "<#{@prefixes[namespace]}:#{name}/>"
        end
      end

      # { name => the element with its value } of what the resource has
      def values_of (resource)
        values = {}
        if resource.directory
          values["resourcetype"] = "<D:resourcetype><D:collection/></D:resourcetype>"
        else
          values["resourcetype"]     = "<D:resourcetype/>"
          values["getcontentlength"] = "<D:getcontentlength>#{resource.size}</D:getcontentlength>"
          values["getlastmodified"]  = last_modified(resource.mtime)
          # an ETag is "hex-hex": only its two quotes need escaping
          values["getetag"]          = "<D:getetag>&quot;#{Server.etag_of(resource.mtime, resource.size)[1...-1]}&quot;</D:getetag>"
          values["getcontenttype"]   = content_type(resource.type)
        end
        name = TarStore.name_text(File.basename(resource.path.b))
        # a name that is not valid UTF-8, or that XML can not carry, has no
        # displayname; the href carries it
        if not resource.path.empty? and name.valid_encoding? and not NOT_IN_XML.match?(name)
          values["displayname"] = "<D:displayname>#{Server.escape_markup(name)}</D:displayname>"
        end
        return values
      end

    end

    # the ETag of a file: GET and PROPFIND give the same (PROPFIND escapes
    # only its two quotes: there is no other character to escape)
    def self.etag_of (mtime, size)
      return format("\"%x-%x\"", mtime, size)
    end

    #
    # What a PROPFIND body asks for: [:allprop], [:propname] or
    # [:prop, [[namespace, name], ...]]; nil if it can not be read. Only
    # the elements and their namespaces are read, tag by tag, with the
    # declarations in scope. An empty body asks for allprop.
    #
    def self.parse_propfind (text)
      text = text.to_s.b.sub(/\A\xEF\xBB\xBF/n, "").gsub(XML_SKIPPED, "")
      if text.strip.empty?
        return [:allprop]
      end
      scanner  = StringScanner.new(text)
      stack    = []           # [qualified name, { prefix => namespace }] of the open elements
      kind     = nil
      props    = []
      in_prop  = false
      finished = false
      until scanner.eos?
        scanner.skip(/[^<]*/n)
        if scanner.eos?
          break
        end
        unless scanner.scan(XML_TAG)
          return nil
        end
        closing, qualified, attributes, empty = scanner[1], scanner[2], scanner[3], scanner[4]
        unless closing.empty?
          if not empty.empty? or not attributes.empty? or stack.empty? or stack.last[0] != qualified
            return nil
          end
          stack.pop
          in_prop  = false if stack.size <= 1
          finished = true if stack.empty?
          next
        end
        if finished
          return nil
        end
        spaces = ( stack.empty? ) ? { "xml" => "http://www.w3.org/XML/1998/namespace" } : stack.last[1]
        declared = {}
        attributes.scan(XML_ATTRIBUTE) { |name, double, single|
          value = ( double || single ).gsub(/&(?:amp|lt|gt|quot|apos);/n, XML_ENTITIES)
          if name == "xmlns"
            declared[""] = value
          elsif name.start_with?("xmlns:")
            # a prefix can not be bound to no namespace (Namespaces in XML 1.0)
            if value.empty?
              return nil
            end
            declared[name[6..-1]] = value
          end
        }
        spaces = spaces.merge(declared) unless declared.empty?
        prefix, name = ( qualified.include?(":") ) ? qualified.split(":", 2) : ["", qualified]
        unless prefix.empty? or spaces.key?(prefix)
          return nil
        end
        namespace = spaces[prefix].to_s
        case stack.size
        when 0
          unless namespace == "DAV:" and name == "propfind"
            return nil
          end
        when 1
          in_prop = false
          if namespace == "DAV:"
            case name
            when "allprop"
              kind ||= :allprop
            when "propname"
              kind ||= :propname
            when "prop"
              kind  ||= :prop
              in_prop = empty.empty?
            end
          end
        when 2
          if in_prop
            if name.bytesize > PROPERTY_NAME_LIMIT
              return nil
            end
            props << [namespace, name] unless props.include?([namespace, name])
            if props.size > PROPERTY_LIMIT
              return nil
            end
          end
        end
        stack.push([qualified, spaces]) if empty.empty?
      end
      unless finished and kind
        return nil
      end
      return ( kind == :prop ) ? [:prop, props] : [kind]
    end

    private

    # without DAV and MS-Author-Via when WebDAV is off, so that a client
    # does not take this for a share to mount
    def options
      if @listing == :none
        return [200, { "allow" => allowed_methods.join(", "), "content-length" => "0" }, []]
      end
      headers = { "dav" => "1", "allow" => allowed_methods.join(", "), "ms-author-via" => "DAV", "content-length" => "0" }
      return [200, headers, []]
    end

    def propfind (env, path)
      depth = env["HTTP_DEPTH"].to_s.strip
      unless depth == "0" or depth == "1"
        body = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n" \
               "<D:error xmlns:D=\"DAV:\"><D:propfind-finite-depth/></D:error>\n"
        return [403, { "content-type" => "application/xml; charset=\"utf-8\"",
                       "content-length" => body.bytesize.to_s }, [body]]
      end
      if env["CONTENT_LENGTH"].to_i > PROPFIND_LIMIT
        return plain(413, "request body too large")
      end
      input = env["rack.input"]
      text  = ( input.nil? ) ? "" : input.read(PROPFIND_LIMIT + 1).to_s
      if text.bytesize > PROPFIND_LIMIT
        return plain(413, "request body too large")
      end
      request = Server.parse_propfind(text)
      if request.nil?
        return plain(400, "bad request")
      end
      # a path that ends in "/" names a directory; a file there is 404, as for GET
      directory_only = path.end_with?("/")
      path = path.chomp("/")
      resources = resources_at(path, depth == "1", directory_only)
      if resources.nil?
        return plain(404, "not found")
      end
      headers = { "content-type" => "application/xml; charset=\"utf-8\"", "cache-control" => "no-cache" }
      return [207, headers, MultiStatus.new(env["SCRIPT_NAME"].to_s, resources, request)]
    end

    # the resource at a path, and with below the level under it; nil if nothing
    # is there. With directory_only, a file at the path is not looked for.
    def resources_at (path, below, directory_only)
      unless path.empty? or directory_only
        location = @store.locate(path)
        unless location.nil?
          return [Resource.new(path, false, location.size, location.mtime, type_of(path))]
        end
      end
      # Depth 0 only needs to know that the directory is there
      unless below
        return ( @store.directory?(path) ) ? [Resource.new(path, true)] : nil
      end
      listing = visible(@store.children(path))
      if listing.nil?
        return nil
      end
      resources = [Resource.new(path, true)]
      # Store#children lists the names in byte order
      listing.dirs.each { |name|
        resources << Resource.new(Names.join_path(path, name), true)
      }
      listing.files.each { |file|
        resources << Resource.new(Names.join_path(path, file.name), false, file.size, file.mtime, type_of(file.name))
      }
      return resources
    end

  end

end
