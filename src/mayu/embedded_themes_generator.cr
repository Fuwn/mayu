require "./themes"

Log.setup(:info, Log::IOBackend.new(STDERR))
puts "{"
Mayu::Theme.directory_entries(ARGV[0]).sort!.each do |theme_name|
  puts "  #{theme_name.inspect} => {"
  Mayu::Theme.load_glyph_images(ARGV[0], theme_name).each do |glyph_name, glyph_image|
    puts "    #{glyph_name.inspect} => Mayu::GlyphImage.new(#{glyph_image.id.inspect}, " \
         "#{glyph_image.definition.inspect}, #{glyph_image.width}_i64, #{glyph_image.height}_i64, " \
         "#{String.new(glyph_image.deflate_blocks).inspect}.to_slice, #{glyph_image.definition_checksum}_u32),"
  end
  puts "  } of String => Mayu::GlyphImage,"
end
puts "} of String => Hash(String, Mayu::GlyphImage)"
