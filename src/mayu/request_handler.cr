require "http/server"
require "json"
require "./counter_database"
require "./theme_catalog"

module Mayu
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
      segments = context.request.path.split('/', remove_empty: true)
      segments = ["get", segments[0]] if moe_counter_embed_path?(segments)
      route = segments.first?
      counter_name = segments[1].lchop?('@') if segments.size == 2

      context.response.headers["X-Content-Type-Options"] = "nosniff"

      if segments.empty?
        context.response.headers["Content-Security-Policy"] = HOMEPAGE_SECURITY_POLICY

        respond(context, "text/html; charset=utf-8", @index_html)
      elsif segments.size == 1 && route == "heart-beat"
        context.response.headers["Cache-Control"] = UNCACHED_CACHE_CONTROL

        respond(context, "text/plain; charset=utf-8", "alive")
      elsif route == "get" && counter_name
        return unless counter = record_hit_or_reject(context, counter_name)

        query_parameters = context.request.query_params
        requested_theme_name = query_parameters["theme"]?
        theme = @themes.theme_or_default(requested_theme_name)
        padding = query_parameters["padding"]?.try(&.to_i?(whitespace: false)) || DEFAULT_PADDING
        rendering = theme.rendering(counter.count, padding)

        if cacheable_demo_rendering?(counter, theme, requested_theme_name)
          context.response.headers["Cache-Control"] = DEMO_CACHE_CONTROL
        end

        context.response.headers["Vary"] = "Accept-Encoding"

        if rendering.gzip_eligible? && accepts_gzip?(context.request)
          context.response.headers["Content-Encoding"] = "gzip"

          respond(context, "image/svg+xml", rendering.gzip_bytesize) { |io| rendering.write_gzip(io) }
        else
          respond(context, "image/svg+xml", rendering)
        end
      elsif route == "record" && counter_name
        return unless counter = record_hit_or_reject(context, counter_name)

        body = {
          name:       counter.name,
          num:        counter.count,
          updated_at: counter.updated_at || "",
          created_at: counter.created_at || "",
        }.to_json

        respond(context, "application/json; charset=utf-8", body)
      else
        context.response.redirect(REPOSITORY_URL, :see_other)
      end
    end

    private def record_hit_or_reject(context, name) : Counter?
      context.response.headers["Cache-Control"] = UNCACHED_CACHE_CONTROL

      unless context.request.method.in?("GET", "HEAD")
        context.response.headers["Allow"] = "GET, HEAD"

        return respond_empty(context, :method_not_allowed)
      end

      return respond_empty(context, :bad_request) unless valid_name?(name)

      name == DEMO_COUNTER.name ? DEMO_COUNTER : @database.increment(name)
    end

    private def moe_counter_embed_path?(segments) : Bool
      segments.size == 1 && segments[0].starts_with?('@') && segments[0].size > 1
    end

    private def cacheable_demo_rendering?(counter, theme, requested_theme_name) : Bool
      counter.name == DEMO_COUNTER.name && !@themes.empty? &&
        theme.name == (requested_theme_name || @themes.default_name)
    end

    private def accepts_gzip?(request) : Bool
      request.headers["Accept-Encoding"]?.try do |accepted_encodings|
        accepted_encodings.split(',').any? do |accepted_encoding|
          coding, *parameters = accepted_encoding.split(';').map(&.strip)

          coding.compare("gzip", case_insensitive: true) == 0 &&
            parameters.none?(&.matches?(/\Aq=0(\.0*)?\z/i))
        end
      end || false
    end

    private def valid_name?(name)
      !name.empty? && name.bytesize <= MAXIMUM_NAME_BYTESIZE
    end

    private def respond(context, content_type, bytesize : Int32, &)
      context.response.content_type = content_type
      context.response.content_length = bytesize

      yield context.response unless context.request.method == "HEAD"
    end

    private def respond(context, content_type, body : String | Theme::Rendering)
      respond(context, content_type, body.bytesize) { |io| io.print(body) }
    end

    private def respond_empty(context, status : HTTP::Status) : Nil
      context.response.status = status
      context.response.content_length = 0
    end
  end
end
