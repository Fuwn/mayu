require "base64"
require "compress/deflate"
require "digest/crc32"
require "digest/sha256"
require "html"
require "log"

module Mayu
  record GlyphImage, id : String, definition : String, width : Int64, height : Int64,
    deflate_blocks : Bytes, definition_checksum : UInt32 do
    PNG_SIGNATURE = Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    # A fresh compressor flushed rather than closed emits non-final blocks that
    # end on a byte boundary, so any number can follow one another in a gzip stream.
    def self.new(id : String, definition : String, width : Int64, height : Int64) : GlyphImage
      compressed_output = IO::Memory.new
      deflate = Compress::Deflate::Writer.new(compressed_output, level: Compress::Deflate::BEST_COMPRESSION)

      deflate << definition
      deflate.flush

      new(id, definition, width, height, compressed_output.to_slice.dup, Digest::CRC32.checksum(definition))
    end

    def self.load(path : String) : GlyphImage?
      image_data = File.open(path, &.getb_to_end)
      header = if image_data.size >= 24 && image_data[0, 8] == PNG_SIGNATURE && image_data[12, 4] == "IHDR".to_slice
                 {IO::ByteFormat::BigEndian.decode(UInt32, image_data[16, 4]).to_i64,
                  IO::ByteFormat::BigEndian.decode(UInt32, image_data[20, 4]).to_i64, "png"}
               elsif image_data.size >= 10 && image_data[0, 3] == "GIF".to_slice
                 {IO::ByteFormat::LittleEndian.decode(UInt16, image_data[6, 2]).to_i64,
                  IO::ByteFormat::LittleEndian.decode(UInt16, image_data[8, 2]).to_i64, "gif"}
               end

      unless header
        Log.error { "Failed to load image #{path}: Unsupported image format" }

        return
      end

      width, height, format = header
      image_id = "mayu-#{Digest::SHA256.hexdigest(image_data)[0, 16].upcase}"
      definition = %(<image id="#{image_id}" height="#{height}" width="#{width}" xlink:href="data:image/#{format};base64,#{Base64.strict_encode(image_data)}"/>)

      new(id: image_id, definition: definition, width: width, height: height)
    rescue error : IO::Error
      Log.error { "Failed to read image #{path}: #{error.message}" }

      nil
    end
  end

  record Theme, name : String, glyphs : Hash(String, GlyphImage) do
    DIGIT_NAMES       = (0..9).map(&.to_s)
    GLYPH_NAMES       = DIGIT_NAMES + ["_start", "_end"]
    ADULT_NAME_SUFFIX = "-h"

    def self.load_glyph_images(themes_directory : String, name : String) : Hash(String, GlyphImage)
      theme_directory = "#{themes_directory}/#{name}"
      glyph_images = {} of String => GlyphImage

      directory_entries(theme_directory).sort!.each do |file_name|
        name_parts = file_name.split('.')

        next unless name_parts.size == 2 && GLYPH_NAMES.includes?(name_parts[0])

        if glyph_image = GlyphImage.load("#{theme_directory}/#{file_name}")
          glyph_images[name_parts[0]] = glyph_image
        end
      end

      glyph_images
    end

    def self.directory_entries(path : String) : Array(String)
      Dir.children(path).reject(&.starts_with?('.'))
    rescue error : File::Error
      Log.error { "Failed to read theme directory #{path}: #{error.message}" }

      [] of String
    end

    def adult? : Bool
      @name.ends_with?(ADULT_NAME_SUFFIX)
    end

    def rendering(number : Int64, padding : Int32) : Rendering
      Rendering.new(self, number, padding)
    end

    struct Rendering
      MAXIMUM_UNCOMPRESSED_BYTESIZE = 65_536
      MAXIMUM_PADDING               =     16
      STORED_BLOCK_HEADER_BYTESIZE  =      5
      GZIP_TRAILER_BYTESIZE         =      8
      GZIP_HEADER                   = Bytes[0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff]
      FINAL_EMPTY_BLOCK             = Bytes[1, 0, 0, 0xff, 0xff]
      GZIP_FRAMING_BYTESIZE         = GZIP_HEADER.size + STORED_BLOCK_HEADER_BYTESIZE * 2 +
                                      FINAL_EMPTY_BLOCK.size + GZIP_TRAILER_BYTESIZE

      getter bytesize : Int32
      @opening : String
      @closing : String
      @definitions : Array(GlyphImage)

      def initialize(theme : Theme, number : Int64, padding : Int32)
        digits = number.to_u64.to_s.rjust(padding.clamp(0, MAXIMUM_PADDING), '0')
        glyphs = Array(GlyphImage).new(digits.bytesize + 2)

        if start_glyph = theme.glyphs["_start"]?
          glyphs << start_glyph
        end

        digits.each_byte do |digit_byte|
          if digit_glyph = theme.glyphs[DIGIT_NAMES[digit_byte - '0'.ord]]?
            glyphs << digit_glyph
          end
        end

        if end_glyph = theme.glyphs["_end"]?
          glyphs << end_glyph
        end

        @definitions = glyphs.uniq(&.id)
        @opening = %(<?xml version="1.0" encoding="UTF-8"?><svg height="#{glyphs.max_of?(&.height) || 0}" style="image-rendering: pixelated;" version="1.1" width="#{glyphs.sum(&.width)}" xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink"><title>Mayu</title><defs>)
        @closing = String.build do |io|
          x = 0_i64

          io << "</defs><g>"
          glyphs.each do |glyph|
            io << %(<use xlink:href="#) << glyph.id << %(" x=") << x << %("/>)

            x += glyph.width
          end
          io << "</g></svg>"
        end
        @bytesize = @opening.bytesize + @closing.bytesize + @definitions.sum(&.definition.bytesize)
      end

      def gzip_eligible? : Bool
        @bytesize > MAXIMUM_UNCOMPRESSED_BYTESIZE
      end

      def to_s(io : IO) : Nil
        io << @opening
        @definitions.each { |glyph| io << glyph.definition }
        io << @closing
      end

      def gzip_bytesize : Int32
        GZIP_FRAMING_BYTESIZE + @opening.bytesize + @closing.bytesize + @definitions.sum(&.deflate_blocks.size)
      end

      def write_gzip(io : IO) : Nil
        checksum = Digest::CRC32.checksum(@opening)

        io.write(GZIP_HEADER)
        write_stored_block(io, @opening)
        @definitions.each do |glyph|
          io.write(glyph.deflate_blocks)

          checksum = Digest::CRC32.combine(checksum, glyph.definition_checksum, glyph.definition.bytesize)
        end
        write_stored_block(io, @closing)
        io.write(FINAL_EMPTY_BLOCK)

        checksum = Digest::CRC32.update(@closing, checksum)

        io.write_bytes(checksum, IO::ByteFormat::LittleEndian)
        io.write_bytes(@bytesize.to_u32, IO::ByteFormat::LittleEndian)
      end

      private def write_stored_block(io, text) : Nil
        io.write_byte(0_u8)
        io.write_bytes(text.bytesize.to_u16, IO::ByteFormat::LittleEndian)
        io.write_bytes(~text.bytesize.to_u16, IO::ByteFormat::LittleEndian)
        io << text
      end
    end
  end

  class ThemeCatalog
    PREFERRED_DEFAULT_NAME = "asoul"
    EMPTY_THEME            = Theme.new("", {} of String => GlyphImage)

    @default_theme : Theme?
    @themes_by_name : Hash(String, Theme)

    delegate empty?, to: @themes_by_name

    def initialize(themes : Enumerable(Theme))
      themes_by_name = themes.to_h { |theme| {theme.name, theme} }
      sorted_themes = themes_by_name.values.sort_by(&.name)

      @themes_by_name = themes_by_name
      @default_theme = themes_by_name[PREFERRED_DEFAULT_NAME]? ||
                       sorted_themes.find { |theme| !theme.adult? } ||
                       sorted_themes.first?
    end

    def self.load(glyph_images_by_theme_name : Hash(String, Hash(String, GlyphImage)),
                  enabled_names : String?) : ThemeCatalog
      enabled_theme_names = (enabled_names || "").split(',').map(&.strip).reject(&.empty?)
      loaded_themes = glyph_images_by_theme_name.compact_map do |theme_name, glyph_images|
        next unless enabled_theme_names.empty? || enabled_theme_names.includes?(theme_name)

        if glyph_images.empty?
          Log.error { "Ignoring #{theme_name}: no glyphs found" }

          next
        end

        missing_digits = Theme::DIGIT_NAMES.reject { |digit_name| glyph_images.has_key?(digit_name) }

        Log.warn { "Theme #{theme_name} is missing digit glyphs: #{missing_digits.join(", ")}" } unless missing_digits.empty?

        Theme.new(theme_name, glyph_images)
      end
      catalog = new(loaded_themes)

      Log.error { "No themes loaded: check the themes Mayu was built with and MAYU_THEMES; counters will still be recorded" } if catalog.empty?

      catalog
    end

    def default_theme : Theme
      @default_theme || EMPTY_THEME
    end

    def resolve(name : String?) : {Theme, Bool}
      if theme = name ? @themes_by_name[name]? : @default_theme
        {theme, true}
      else
        {default_theme, false}
      end
    end

    def options_html : String
      selected_name = default_theme.name

      @themes_by_name.values
        .select { |theme| theme.name == selected_name || !theme.adult? }
        .sort_by(&.name)
        .join('\n') do |theme|
          selected = theme.name == selected_name ? " selected" : ""
          label = HTML.escape(theme.name.tr("_", "-").split('-').join(' ', &.capitalize))

          %(<option value="#{HTML.escape(theme.name)}"#{selected}>#{label}</option>)
        end
    end
  end
end
