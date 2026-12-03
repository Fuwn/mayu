require "./spec_helper"

describe Mayu::CounterDatabase do
  it "migrates a legacy Moe-Counter table" do
    with_sqlite(create_table: false) do |connection, database|
      connection.exec <<-SQL
        create table tb_count (
          id integer primary key autoincrement not null unique,
          name text not null unique,
          num int not null default (0)
        ) strict;
        SQL
      connection.exec "insert into tb_count (name, num) values ('legacy', 41);"
      database.create_or_migrate_table

      counter = database.increment("legacy")
      index_count = connection.scalar("select count(*) from pragma_index_list('tb_count');")

      counter.count.should eq(42)
      counter.created_at.should be_nil
      counter.updated_at.should match(SQLITE_DATETIME_PATTERN)
      index_count.should eq(2)
    end
  end

  it "preserves SQLite identity and name constraints" do
    with_sqlite(create_table: false) do |connection, database|
      database.create_or_migrate_table
      database.create_or_migrate_table

      indexed_columns = connection.query_all(
        "select name from pragma_index_info('sqlite_autoindex_tb_count_1');", as: String)

      connection.exec "insert into tb_count (id, name) values (128, 'first');"

      expect_raises(SQLite3::Exception) do
        connection.exec "insert into tb_count (id, name) values (128, 'duplicate-id');"
      end

      expect_raises(SQLite3::Exception) do
        connection.exec "insert into tb_count (name) values ('first');"
      end

      connection.exec "delete from tb_count where name = 'first';"
      connection.exec "insert into tb_count (name) values ('second');"

      identities = connection.query_all("select id from tb_count where name = 'second';", as: Int64)

      indexed_columns.should eq(["name"])
      identities.should eq([129])
      remaining_names(connection).should eq(["second"])
    end
  end

  it "uses SQLite when the database URL is unset or empty" do
    ["", nil].each do |database_url|
      working_directory = File.tempname("mayu-spec")

      Dir.mkdir(working_directory)
      Dir.cd(working_directory) do
        database = Mayu::CounterDatabase.open(database_url)

        database.create_or_migrate_table
        database.increment("sqlite-default").count.should eq(1)
        File.exists?("./data/count.db").should be_true
      end
    ensure
      FileUtils.rm_rf(working_directory) if working_directory
    end
  end

  it "flags remote hosts reached without certificate verification" do
    {
      "postgres://mayu@db.example/mayu"                     => true,
      "postgres://mayu@db.example/mayu?sslmode=require"     => true,
      "postgres://mayu@db.example/mayu?sslmode=verify-ca"   => false,
      "postgres://mayu@db.example/mayu?sslmode=verify-full" => false,
      "postgres://mayu@localhost/mayu"                      => false,
      "postgres://mayu@[::1]/mayu"                          => false,
    }.each do |url, skips_verification|
      Mayu::CounterDatabase.skips_certificate_verification?(URI.parse(url)).should eq(skips_verification)
    end
  end
end

describe Mayu::Theme do
  it "preserves glyph order, padding, and bookends" do
    rendered_image = stub_theme("known", Mayu::Theme::GLYPH_NAMES).rendering(12, 3).to_s

    rendered_image.should contain(
      %(<g><use xlink:href="#_start" x="0"/><use xlink:href="#0" x="10"/>) \
      %(<use xlink:href="#1" x="20"/><use xlink:href="#2" x="30"/><use xlink:href="#_end" x="40"/></g>))
  end

  it "defines each repeated glyph once" do
    rendered_image = stub_theme("known", Mayu::Theme::GLYPH_NAMES).rendering(1100, 0).to_s

    rendered_image.should contain(
      %(<defs><image id="_start"/><image id="1"/><image id="0"/><image id="_end"/></defs>))
    rendered_image.scan("<use ").size.should eq(6)
  end

  it "defines identical images once even under different glyph names" do
    shared_image = Mayu::GlyphImage.new(id: "shared", definition: %(<image id="shared"/>), width: 10, height: 20)
    glyph_images = {"_start" => shared_image, "_end" => shared_image, "1" => shared_image}
    rendered_image = Mayu::Theme.new("bookends", glyph_images).rendering(1, 1).to_s

    rendered_image.scan(%(<image id="shared"/>)).size.should eq(1)
    rendered_image.scan("<use ").size.should eq(3)
  end

  it "assembles gzip that decompresses to the rendering" do
    rendering = large_theme("large").rendering(1_234_567_890, 12)
    compressed_output = IO::Memory.new

    rendering.write_gzip(compressed_output)

    decompressed_image = gunzip(compressed_output.to_slice)

    rendering.gzip_eligible?.should be_true
    compressed_output.size.should eq(rendering.gzip_bytesize)
    decompressed_image.should eq(rendering.to_s)
  end

  it "declares the exact size of every rendering" do
    complete_theme = stub_theme("known", Mayu::Theme::GLYPH_NAMES)

    {0_i64, 7_i64, 1100_i64, 1_234_567_890_i64, Int64::MAX}.each do |number|
      {0, 6, Mayu::Theme::Rendering::MAXIMUM_PADDING}.each do |padding|
        rendering = complete_theme.rendering(number, padding)

        rendering.bytesize.should eq(rendering.to_s.bytesize)
      end
    end
  end

  it "clamps padding to the supported range" do
    complete_theme = stub_theme("known", Mayu::Theme::GLYPH_NAMES)

    complete_theme.rendering(7, -1).to_s.scan("<use ").size.should eq(3)
    complete_theme.rendering(7, Int32::MAX).to_s.scan("<use ").size.should eq(Mayu::Theme::Rendering::MAXIMUM_PADDING + 2)
  end

  it "loads glyphs with content-hash IDs and skips hidden entries" do
    themes_directory = File.tempname("mayu-themes")

    Dir.mkdir_p("#{themes_directory}/copied")
    Dir.mkdir_p("#{themes_directory}/.hidden")
    File.copy("themes/garukura/0.png", "#{themes_directory}/copied/0.png")
    File.copy("themes/garukura/0.png", "#{themes_directory}/copied/1.png")
    File.copy("themes/garukura/2.png", "#{themes_directory}/copied/2.png")
    File.copy("themes/garukura/2.png", "#{themes_directory}/copied/notes.png")

    glyph_images = Mayu::Theme.load_glyph_images(themes_directory, "copied")

    Mayu::Theme.directory_entries(themes_directory).should eq(["copied"])
    glyph_images.keys.sort.should eq(["0", "1", "2"])
    glyph_images["0"].id.should eq(glyph_images["1"].id)
    glyph_images["0"].id.should_not eq(glyph_images["2"].id)
  ensure
    FileUtils.rm_rf(themes_directory) if themes_directory
  end

  it "skips glyphs it cannot decode" do
    themes_directory = File.tempname("mayu-themes")

    Dir.mkdir_p("#{themes_directory}/broken")
    File.write("#{themes_directory}/broken/0.png", "not an image")
    File.copy("themes/garukura/1.png", "#{themes_directory}/broken/1.png")

    Log.capture do |logs|
      glyph_images = Mayu::Theme.load_glyph_images(themes_directory, "broken")

      glyph_images.keys.should eq(["1"])
      logs.check(:error, /Unsupported image format/)
    end
  ensure
    FileUtils.rm_rf(themes_directory) if themes_directory
  end

  it "ignores a theme directory it cannot read" do
    Log.capture do |logs|
      Mayu::Theme.directory_entries("/nonexistent-theme-directory").should be_empty
      logs.check(:error, /Failed to read theme directory/)
    end
  end
end

describe Mayu::ThemeCatalog do
  it "falls back to the default theme" do
    themes = catalog_of("known")
    theme, matched = themes.resolve("does-not-exist")
    rendered_image = theme.rendering(7, 3).to_s

    matched.should be_false
    rendered_image.should contain(%(width="30"))
    rendered_image.should contain(%(height="20"))
  end

  it "renders nothing when no theme is loaded" do
    themes = Mayu::ThemeCatalog.new([] of Mayu::Theme)
    theme, matched = themes.resolve("does-not-exist")
    rendered_image = theme.rendering(7, 3).to_s

    matched.should be_false
    themes.resolve(nil)[1].should be_false
    rendered_image.should_not contain("<image")
  end

  it "loads only the enabled themes" do
    themes = Mayu::ThemeCatalog.load(GLYPH_IMAGES_BY_THEME_NAME, "chosen")
    theme, matched = themes.resolve("other")

    matched.should be_false
    theme.name.should eq("chosen")
  end

  it "parses a comma-separated allowlist" do
    themes = Mayu::ThemeCatalog.load(GLYPH_IMAGES_BY_THEME_NAME, " other , chosen ")
    other_theme, other_matched = themes.resolve("other")
    chosen_theme, chosen_matched = themes.resolve("chosen")

    other_matched.should be_true
    other_theme.name.should eq("other")
    chosen_matched.should be_true
    chosen_theme.name.should eq("chosen")
  end

  it "loads every theme when no allowlist is given" do
    [nil, "", " "].each do |allowlist|
      theme, matched = Mayu::ThemeCatalog.load(GLYPH_IMAGES_BY_THEME_NAME, allowlist).resolve("other")

      matched.should be_true
      theme.name.should eq("other")
    end
  end

  it "skips empty themes" do
    Mayu::ThemeCatalog.load({"empty" => {} of String => Mayu::GlyphImage}, nil).empty?.should be_true
  end

  it "prefers asoul when it is loaded" do
    catalog_of("ai-1", "asoul").default_theme.name.should eq("asoul")
  end

  it "prefers a non-adult theme over an adult one" do
    catalog_of("booru-h", "garukura").default_theme.name.should eq("garukura")
  end

  it "prefers the alphabetically first non-adult theme" do
    catalog_of("urushi", "garukura").default_theme.name.should eq("garukura")
  end

  it "leaves adult themes out of the homepage options" do
    catalog_of("asoul", "gelbooru-h").options_html.should eq(%(<option value="asoul" selected>Asoul</option>))
  end

  it "keeps an adult default in the homepage options" do
    catalog = catalog_of("booru-h", "gelbooru-h")

    catalog.default_theme.name.should eq("booru-h")
    catalog.options_html.should eq(%(<option value="booru-h" selected>Booru H</option>))
  end
end

describe Mayu::BatchedLogBackend do
  it "writes each line once while a flush waits on a full pipe" do
    reader, writer = IO.pipe
    writer.sync = false
    backend = Mayu::BatchedLogBackend.new(writer)
    writer_count = 4
    lines_per_writer = 1000
    finished_writers = Channel(Nil).new
    received_text = Channel(String).new(1)

    spawn do
      sleep 50.milliseconds
      received_text.send(reader.gets_to_end)
    end

    writer_count.times do |writer_index|
      spawn do
        lines_per_writer.times do |line_index|
          backend.write(Log::Entry.new("spec", :info, "line #{writer_index}-#{line_index}", Log::Metadata.empty, nil))
          Fiber.yield
        end

        finished_writers.send(nil)
      end
    end

    writer_count.times { finished_writers.receive }
    sleep 200.milliseconds
    writer.close

    received_lines = received_text.receive.scan(/line \d+-\d+/).map(&.[0])
    expected_lines = (0...writer_count).flat_map { |writer_index| (0...lines_per_writer).map { |line_index| "line #{writer_index}-#{line_index}" } }

    received_lines.sort.should eq(expected_lines.sort)
  end
end

describe Mayu::RequestTimeoutTCPServer do
  it "disables Nagle's algorithm on accepted sockets" do
    with_accepted_socket do |_, accepted_socket|
      accepted_socket.tcp_nodelay?.should be_true
    end
  end

  it "times out a request that trickles in past the deadline" do
    with_accepted_socket(300.milliseconds) do |client, accepted_socket|
      started_at = Time.instant

      spawn do
        10.times do
          client.print "G"
          client.flush
          sleep 100.milliseconds
        end
      rescue IO::Error
      end

      expect_raises(IO::TimeoutError) { accepted_socket.gets }
      (Time.instant - started_at).should be < 900.milliseconds
    end
  end

  it "restarts the request deadline after each response" do
    with_accepted_socket(300.milliseconds) do |client, accepted_socket|
      sleep 200.milliseconds
      client.puts "first"
      accepted_socket.gets.should eq("first")
      accepted_socket.puts "response"
      accepted_socket.flush
      sleep 200.milliseconds
      client.puts "second"
      accepted_socket.gets.should eq("second")
    end
  end
end

describe Mayu::RequestLogHandler do
  it "truncates long paths in the request log" do
    handler = Mayu::RequestLogHandler.new
    context = HTTP::Server::Context.new(HTTP::Request.new("GET", "/#{"a" * 300}"), HTTP::Server::Response.new(IO::Memory.new))

    handler.next = ->(_context : HTTP::Server::Context) { }

    Log.capture do |logs|
      handler.call(context)
      logs.check(:info, "200 GET /#{"a" * 255}…")
    end
  end

  it "logs a failed request as 500" do
    handler = Mayu::RequestLogHandler.new
    error_handler = HTTP::ErrorHandler.new
    context = HTTP::Server::Context.new(HTTP::Request.new("GET", "/boom"), HTTP::Server::Response.new(IO::Memory.new))

    handler.next = error_handler
    error_handler.next = ->(_context : HTTP::Server::Context) { raise "boom" }

    Log.capture do |logs|
      handler.call(context)
      logs.check(:info, "500 GET /boom")
    end
  end
end

describe Mayu::RequestHandler do
  it "counts hits and preserves encoded names" do
    with_sqlite do |connection, database|
      image_response = handle_request(database, "GET", "/get/@has%20space")
      record_response = handle_request(database, "GET", "/record/@has%20space")

      image_response.status_code.should eq(200)
      image_response.headers["Cache-Control"].should eq("max-age=0, no-cache, no-store, must-revalidate")
      record_response.headers["Cache-Control"].should eq("max-age=0, no-cache, no-store, must-revalidate")
      JSON.parse(record_response.body)["num"].should eq(2)
      remaining_names(connection).should eq(["has%20space"])
    end
  end

  it "serves empty timestamps for a counter that predates them" do
    with_sqlite do |connection, database|
      connection.exec "insert into tb_count (name, num) values ('legacy', 41);"

      recorded_body = JSON.parse(handle_request(database, "GET", "/record/@legacy").body)

      recorded_body.as_h.keys.sort.should eq(["created_at", "name", "num", "updated_at"])
      recorded_body["created_at"].as_s.should eq("")
      recorded_body["updated_at"].as_s.should match(SQLITE_DATETIME_PATTERN)
    end
  end

  it "serves the requested padding" do
    with_sqlite do |_, database|
      response = handle_request(database, "GET", "/get/@padded?padding=3")

      response.body.should contain(%(width="30"))
    end
  end

  it "defaults to six digits without a padding parameter" do
    with_sqlite do |_, database|
      response = handle_request(database, "GET", "/get/@padded")

      response.body.should contain(%(width="60"))
    end
  end

  it "clamps padding past the maximum" do
    with_sqlite do |_, database|
      response = handle_request(database, "GET", "/get/@padded?padding=999")

      response.body.should contain(%(width="160"))
    end
  end

  it "falls back to the default when padding cannot be parsed" do
    with_sqlite do |_, database|
      response = handle_request(database, "GET", "/get/@padded?padding=abc")

      response.body.should contain(%(width="60"))
    end
  end

  it "negotiates gzip from the Accept-Encoding header" do
    with_sqlite do |_, database|
      {
        "br, gzip"     => "gzip",
        "gzip;q=0, br" => nil,
        "gzip;q=0;x=1" => nil,
        "gzip;x=1;q=0" => nil,
        "GZIP;Q=0"     => nil,
        "gzip;q=0.0"   => nil,
        "gzip;q=0.5"   => "gzip",
      }.each do |accept_encoding, expected_content_encoding|
        headers = HTTP::Headers{"Accept-Encoding" => accept_encoding}
        response = handle_request(database, "GET", "/get/@large?theme=large&padding=12", headers)

        response.headers["Content-Encoding"]?.should eq(expected_content_encoding)
        response.body.should end_with("</svg>") unless expected_content_encoding
      end
    end
  end

  it "serves large images as gzip the client can decompress" do
    with_sqlite do |_, database|
      accepting = HTTP::Headers{"Accept-Encoding" => "gzip"}
      large_response = handle_request(database, "GET", "/get/@large?theme=large&padding=12", accepting)
      small_response = handle_request(database, "GET", "/get/@small", accepting)

      large_response.headers["Vary"].should eq("Accept-Encoding")
      gunzip(large_response.body).should contain("</svg>")
      small_response.headers["Content-Encoding"]?.should be_nil
    end
  end

  it "enforces the counter name length boundary" do
    with_sqlite do |connection, database|
      maximum_name = "a" * Mayu::RequestHandler::MAXIMUM_NAME_BYTESIZE

      {"" => 400, maximum_name => 200, maximum_name + "a" => 400}.each do |name, status_code|
        handle_request(database, "GET", "/record/@#{name}").status_code.should eq(status_code)
      end

      remaining_names(connection).should eq([maximum_name])
    end
  end

  it "counts HEAD and rejects other methods" do
    with_sqlite do |connection, database|
      rejected_responses = ["POST", "PUT", "DELETE"].map do |method|
        handle_request(database, method, "/record/@methods")
      end
      head_response = handle_request(database, "HEAD", "/record/@counted")

      rejected_responses.map(&.status_code).should eq([405, 405, 405])
      rejected_responses.map(&.headers["Cache-Control"]?).uniq.should eq(["max-age=0, no-cache, no-store, must-revalidate"])
      rejected_responses.map(&.headers["Allow"]?).uniq.should eq(["GET, HEAD"])
      rejected_responses.map(&.body).uniq.should eq([""])
      head_response.status_code.should eq(200)
      remaining_names(connection).should eq(["counted"])
    end
  end

  it "declares the same size for HEAD as for GET" do
    with_sqlite do |_, database|
      accepting = HTTP::Headers{"Accept-Encoding" => "gzip"}

      {"/get/@demo", "/get/@demo?theme=large&padding=12"}.each do |resource|
        get_response = handle_request(database, "GET", resource, accepting)
        head_response = handle_request(database, "HEAD", resource, accepting)

        head_response.headers["Content-Encoding"]?.should eq(get_response.headers["Content-Encoding"]?)
        head_response.headers["Content-Length"].should eq(get_response.body.bytesize.to_s)
      end
    end
  end

  it "ignores empty path segments" do
    with_sqlite do |connection, database|
      handle_request(database, "GET", "//record//@segments").status_code.should eq(200)
      remaining_names(connection).should eq(["segments"])
    end
  end

  it "counts Moe-Counter's canonical embed path" do
    with_sqlite do |connection, database|
      image_response = handle_request(database, "GET", "/@canonical")
      padded_response = handle_request(database, "GET", "/@canonical?padding=2")

      image_response.status_code.should eq(200)
      image_response.headers["Content-Type"].should eq("image/svg+xml")
      padded_response.body.should contain(%(width="20"))
      remaining_names(connection).should eq(["canonical"])
    end
  end

  it "marks the heartbeat uncached" do
    with_sqlite do |_, database|
      response = handle_request(database, "GET", "/heart-beat")

      response.status_code.should eq(200)
      response.headers["Cache-Control"].should eq("max-age=0, no-cache, no-store, must-revalidate")
    end
  end

  it "redirects unknown routes to the repository with an empty body" do
    with_sqlite do |connection, database|
      redirect_response = handle_request(database, "GET", "/unknown/@name")
      bare_at_sign_response = handle_request(database, "GET", "/@")

      redirect_response.status_code.should eq(303)
      bare_at_sign_response.status_code.should eq(303)
      redirect_response.headers["Location"].should eq("https://github.com/Fuwn/mayu")
      redirect_response.body.should be_empty
      remaining_names(connection).should be_empty
    end
  end

  it "forbids framing the homepage" do
    with_sqlite do |_, database|
      homepage_response = handle_request(database, "GET", "/")

      homepage_response.headers["Content-Security-Policy"].should eq("frame-ancestors 'none'")
      homepage_response.headers["X-Content-Type-Options"].should eq("nosniff")
    end
  end

  it "records hits when no theme is loaded" do
    with_sqlite do |connection, database|
      response = handle_request(database, "GET", "/get/@unthemed", themes: Mayu::ThemeCatalog.new([] of Mayu::Theme))
      demo_response = handle_request(database, "GET", "/get/@demo", themes: Mayu::ThemeCatalog.new([] of Mayu::Theme))

      response.status_code.should eq(200)
      response.headers["Content-Type"].should eq("image/svg+xml")
      demo_response.headers["Cache-Control"].should eq("max-age=0, no-cache, no-store, must-revalidate")
      remaining_names(connection).should eq(["unthemed"])
    end
  end

  it "caches the constant demo image" do
    with_sqlite do |_, database|
      response = handle_request(database, "GET", "/get/@demo")

      response.headers["Cache-Control"].should eq("max-age=31536000")
    end
  end

  it "leaves demo fallback renderings for unknown themes uncached" do
    with_sqlite do |_, database|
      known_theme_response = handle_request(database, "GET", "/get/@demo?theme=large")
      unknown_theme_response = handle_request(database, "GET", "/get/@demo?theme=missing")

      known_theme_response.headers["Cache-Control"].should eq("max-age=31536000")
      unknown_theme_response.headers["Cache-Control"].should eq("max-age=0, no-cache, no-store, must-revalidate")
    end
  end

  it "never creates a database row for demo" do
    with_sqlite do |connection, database|
      record_response = handle_request(database, "GET", "/record/@demo")

      record_response.headers["Cache-Control"].should eq("max-age=0, no-cache, no-store, must-revalidate")
      JSON.parse(record_response.body)["num"].should eq(1_234_567_890)
      remaining_names(connection).should be_empty
    end
  end
end

describe "Mayu.render_homepage" do
  it "fills every placeholder" do
    homepage = Mayu.render_homepage(
      template: "{{ VERSION }}|{{ MAXIMUM_NAME_BYTESIZE }}|{{ THEME_OPTIONS }}",
      version: "1.2.3", themes: catalog_of("asoul"), maximum_name_bytesize: 1234)

    homepage.should eq("1.2.3|1234|<option value=\"asoul\" selected>Asoul</option>")
  end

  it "leaves no placeholders in the shipped homepage" do
    homepage = Mayu.render_homepage(
      template: File.read("index.html"), version: "1.2.3", themes: catalog_of("asoul", "other-theme"),
      maximum_name_bytesize: 1234)

    homepage.should_not contain("{{")
    homepage.should contain("(v1.2.3)")
    homepage.should contain("1234")
    homepage.should contain(%(<option value="asoul" selected>Asoul</option>))
    homepage.should contain(%(<option value="other-theme">Other Theme</option>))
  end
end

describe "Mayu::EMBEDDED_THEMES" do
  it "loads every theme with all of its digits" do
    Log.capture do |logs|
      Mayu::ThemeCatalog.load(Mayu::EMBEDDED_THEMES, nil).empty?.should be_false
      logs.empty
    end
  end

  it "embeds every glyph exactly as it loads from the themes directory" do
    Mayu::EMBEDDED_THEMES.each do |theme_name, embedded_glyph_images|
      matches_fresh_load = embedded_glyph_images == Mayu::Theme.load_glyph_images("themes", theme_name)

      matches_fresh_load.should be_true, "The embedded #{theme_name} theme differs from themes/#{theme_name}"
    end
  end

  it "renders the default theme and serves large themes as gzip" do
    themes = Mayu::ThemeCatalog.load(Mayu::EMBEDDED_THEMES, nil)

    with_sqlite do |_, database|
      accepting = HTTP::Headers{"Accept-Encoding" => "gzip"}
      default_response = handle_request(database, "GET", "/get/@embedded", themes: themes)
      large_response = handle_request(database, "GET", "/get/@embedded?theme=lain&padding=12", accepting, themes)

      default_response.headers["Content-Type"].should eq("image/svg+xml")
      default_response.body.should contain("<image")
      large_response.headers["Content-Encoding"].should eq("gzip")
      gunzip(large_response.body).should contain("<image")
    end
  end
end
