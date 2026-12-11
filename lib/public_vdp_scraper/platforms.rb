# frozen_string_literal: true

module PublicVdpScraper
  module Platforms
    # Registry of platform scrapers. Each scraper responds to .name and
    # #scrape(limit:) returning an array of Model.program hashes.
    def self.registry
      @registry ||= {}
    end

    def self.register(klass)
      registry[klass.platform_name] = klass
    end

    def self.all
      registry.values
    end

    def self.fetch(name)
      key = registry.keys.find { |k| k.casecmp?(name) }
      raise "unknown platform: #{name}" unless key

      registry[key]
    end
  end
end

Dir[File.expand_path("platforms/*.rb", __dir__)].sort.each { |f| require f }
