require "http/server"
require "json"
require "log"
require "socket"
require "./database"
require "./themes"

module Mayu
  VERSION         = {{ `shards version "#{__DIR__}/../.."`.chomp.stringify }}
  EMBEDDED_THEMES = {{ run("./embedded_themes_generator", __DIR__ + "/../../themes") }}

  def self.render_homepage(template : String, version : String, themes : ThemeCatalog, maximum_name_bytesize : Int32) : String
    template
      .gsub("{{ MAXIMUM_NAME_BYTESIZE }}", maximum_name_bytesize.to_s)
      .gsub("{{ VERSION }}", version)
      .gsub("{{ THEME_OPTIONS }}", themes.options_html)
  end

  def self.run : Nil
    Log.setup_from_env(backend: BatchedLogBackend.new)

    themes = ThemeCatalog.load(EMBEDDED_THEMES, ENV["MAYU_THEMES"]?)
    index_html = render_homepage(File.read("index.html"), VERSION, themes, RequestHandler::MAXIMUM_NAME_BYTESIZE)
    database = CounterDatabase.open(ENV["MAYU_DATABASE_URL"]?)
    port = ENV["PORT"]?.try(&.to_i?) || 3000
    server = HTTP::Server.new([RequestLogHandler.new, HTTP::ErrorHandler.new, RequestHandler.new(database, themes, index_html)])

    database.create_or_migrate_table

    # As the container's PID 1, Mayu would otherwise ignore SIGTERM, and
    # `docker stop` would wait for its timeout before killing the process.
    {Signal::TERM, Signal::INT}.each(&.trap { server.close unless server.closed? })
    server.bind(RequestTimeoutTCPServer.new("::", port))
    Log.info { "Listening on port #{port}" }
    server.listen
  end

  class BatchedLogBackend < Log::Backend
    @flush_scheduled = false
    @buffer_lock = Mutex.new

    def initialize(@io : IO::FileDescriptor = STDOUT)
      super(:direct)

      @io.flush_on_newline = false
    end

    def write(entry : Log::Entry) : Nil
      should_flush = @buffer_lock.synchronize do
        Log::ShortFormat.format(entry, @io)
        @io.puts

        if @flush_scheduled
          false
        else
          @flush_scheduled = true
        end
      end

      return unless should_flush

      spawn do
        @buffer_lock.synchronize do
          @flush_scheduled = false

          @io.flush
        end
      end
    end
  end

  class RequestTimeoutTCPServer < TCPServer
    WRITE_TIMEOUT   = 15.seconds
    REQUEST_TIMEOUT = 15.seconds

    def initialize(host : String, port : Int32, @request_timeout : Time::Span = REQUEST_TIMEOUT)
      super(host, port)
    end

    def accept? : TCPSocket?
      return if closed?
      return unless accepted_socket = @fd_lock.read { system_accept }

      handle, blocking = accepted_socket
      client = RequestTimeoutTCPSocket.new(@request_timeout, handle: handle, family: family, type: type, protocol: protocol, blocking: blocking)

      client.sync = sync?
      client.write_timeout = WRITE_TIMEOUT
      client.tcp_nodelay = true

      client
    end
  end

  # Crystal's `read_timeout` restarts with every read, so a client that trickles
  # headers a byte at a time could hold the socket indefinitely.
  class RequestTimeoutTCPSocket < TCPSocket
    @request_deadline : Time::Instant

    def initialize(@request_timeout : Time::Span, **options)
      super(**options)

      @request_deadline = Time.instant + @request_timeout
    end

    private def unbuffered_read(slice : Bytes) : Int32
      remaining_time = @request_deadline - Time.instant

      raise IO::TimeoutError.new("Request timed out") unless remaining_time.positive?

      self.read_timeout = remaining_time

      super
    end

    private def unbuffered_write(slice : Bytes) : Nil
      super

      @request_deadline = Time.instant + @request_timeout
    end
  end

  class RequestLogHandler
    include HTTP::Handler

    MAXIMUM_LOGGED_PATH_SIZE = 256

    def call(context : HTTP::Server::Context) : Nil
      call_next(context)
    ensure
      Log.info do
        path = context.request.path
        logged_path = path.size > MAXIMUM_LOGGED_PATH_SIZE ? "#{path[0, MAXIMUM_LOGGED_PATH_SIZE]}…" : path

        "#{context.response.status_code} #{context.request.method} #{logged_path}"
      end
    end
  end

  class RequestHandler
    include HTTP::Handler

    DEFAULT_PADDING          =  6
    MAXIMUM_NAME_BYTESIZE    = 64
    UNCACHED_CACHE_CONTROL   = "max-age=0, no-cache, no-store, must-revalidate"
    DEMO_CACHE_CONTROL       = "max-age=31536000"
    DEMO_COUNTER             = Counter.new("demo", 1_234_567_890)
    REPOSITORY_URL           = "https://github.com/Fuwn/mayu"
    HOMEPAGE_SECURITY_POLICY = "frame-ancestors 'none'"

    def initialize(@database : CounterDatabase, @themes : ThemeCatalog, @index_html : String)
    end

    def call(context : HTTP::Server::Context) : Nil
      headers = context.response.headers
      segments = context.request.path.split('/', remove_empty: true)

      headers["X-Content-Type-Options"] = "nosniff"

      case {segments.size, segments[0]?}
      when {0, _}
        headers["Content-Security-Policy"] = HOMEPAGE_SECURITY_POLICY

        return respond(context, "text/html; charset=utf-8", @index_html)
      when {1, "heart-beat"}
        headers["Cache-Control"] = UNCACHED_CACHE_CONTROL

        return respond(context, "text/plain; charset=utf-8", "alive")
      when {1, _}
        if (counter_name = segments[0].lchop?('@')) && !counter_name.empty?
          return serve_counter_image(context, counter_name)
        end
      when {2, "get"}
        return serve_counter_image(context, counter_name) if counter_name = segments[1].lchop?('@')
      when {2, "record"}
        return serve_counter_record(context, counter_name) if counter_name = segments[1].lchop?('@')
      end

      context.response.redirect(REPOSITORY_URL, :see_other)
    end

    private def serve_counter_image(context, counter_name) : Nil
      return unless counter = record_hit_or_reject(context, counter_name)

      request = context.request
      headers = context.response.headers
      query_parameters = request.query_params
      theme, matched_theme = @themes.resolve(query_parameters["theme"]?)
      padding = query_parameters["padding"]?.try(&.to_i?(whitespace: false)) || DEFAULT_PADDING
      rendering = theme.rendering(counter.count, padding)

      headers["Cache-Control"] = DEMO_CACHE_CONTROL if counter.name == DEMO_COUNTER.name && matched_theme
      headers["Vary"] = "Accept-Encoding"

      if rendering.gzip_eligible? && accepts_gzip?(request)
        headers["Content-Encoding"] = "gzip"

        respond(context, "image/svg+xml", rendering.gzip_bytesize) { |io| rendering.write_gzip(io) }
      else
        respond(context, "image/svg+xml", rendering)
      end
    end

    private def serve_counter_record(context, counter_name) : Nil
      return unless counter = record_hit_or_reject(context, counter_name)

      body = {name: counter.name, num: counter.count, updated_at: counter.updated_at || "", created_at: counter.created_at || ""}.to_json

      respond(context, "application/json; charset=utf-8", body)
    end

    private def record_hit_or_reject(context, name) : Counter?
      response = context.response

      response.headers["Cache-Control"] = UNCACHED_CACHE_CONTROL

      unless context.request.method.in?("GET", "HEAD")
        response.headers["Allow"] = "GET, HEAD"
        response.status = :method_not_allowed
        response.content_length = 0

        return
      end

      if name.empty? || name.bytesize > MAXIMUM_NAME_BYTESIZE
        response.status = :bad_request
        response.content_length = 0

        return
      end

      name == DEMO_COUNTER.name ? DEMO_COUNTER : @database.increment(name)
    end

    private def accepts_gzip?(request) : Bool
      request.headers["Accept-Encoding"]?.try(&.split(',').any? do |accepted_encoding|
        coding, *parameters = accepted_encoding.split(';').map(&.strip)

        coding.compare("gzip", case_insensitive: true) == 0 && parameters.none?(&.matches?(/\Aq=0(\.0*)?\z/i))
      end) || false
    end

    private def respond(context, content_type, bytesize : Int32, &)
      context.response.content_type = content_type
      context.response.content_length = bytesize

      yield context.response unless context.request.method == "HEAD"
    end

    private def respond(context, content_type, body : String | Theme::Rendering)
      respond(context, content_type, body.bytesize) { |io| io.print(body) }
    end
  end
end
