require "./theme_catalog"

module Mayu
  module Homepage
    def self.render(template : String, version : String, themes : ThemeCatalog,
                    maximum_name_bytesize : Int32) : String
      template
        .gsub("{{ MAXIMUM_NAME_BYTESIZE }}", maximum_name_bytesize.to_s)
        .gsub("{{ VERSION }}", version)
        .gsub("{{ THEME_OPTIONS }}", themes.options_html)
    end
  end
end
