# frozen_string_literal: true

module VdpAtlasScraper
  module Platforms
    # Scrapes public programs from redstorm.io (Indonesia).
    #
    # The site sits behind a Cloudflare bot check that blocks datacenter
    # egress, so pages are fetched through the Firecrawl scrape API with
    # its stealth proxy when FIRECRAWL_API_KEY is set. Without a key the
    # module falls back to a direct fetch, which the bot check will
    # usually reject.
    class RedStorm
      def self.platform_name
        "redstorm"
      end

      CARD_RE = /\*\*([^*]+)\*\*[\s\\]*Rp([0-9.]+)\s*-\s*Rp([0-9.]+)/
      LINK_RE = %r{redstorm\.io/program/([a-z0-9]+)}
      URL_RE = %r{https?://[^\s)\]]+}
      DOMAIN_RE = /(?:\*\.)?[a-z0-9-]+\.[a-z0-9.-]+\.[a-z]{2,}/
      APP_RE = /id=([a-z][a-z0-9._]+)/

      attr_reader :failed_ids

      def scrape(limit: 0)
        @failed_ids = []
        @http = HttpClient.new
        list_md = fetch_markdown("https://www.redstorm.io/program")
        slugs = list_md.scan(LINK_RE).flatten.uniq
        cards = {}
        list_md.scan(CARD_RE) do |name, lo, hi|
          cards[name.strip] = [lo.delete(".").to_f, hi.delete(".").to_f]
        end

        programs = []
        slugs.each do |slug|
          program_url = "https://www.redstorm.io/program/#{slug}"
          program = begin
            md = fetch_markdown(program_url)
            prog = map_program(slug, program_url, md)
            if (range = cards[prog["name"]]) && range[1].positive?
              prog["reward_min"] = range[0] if range[0].positive?
              prog["reward_max"] = range[1]
              prog["reward_currency"] = "IDR"
              prog["offers_bounties"] = true
            end
            prog
          rescue StandardError => e
            @failed_ids << Model.slugify("rs-#{slug}")
            warn "redstorm: skipping #{slug}: #{e.class}: #{e.message}"
            next
          end
          programs << program
          break if limit.positive? && programs.length >= limit
        end
        programs
      end

      private

      def map_program(slug, program_url, md)
        name = slug
        if (m = md.match(/^####\s+(.+)$/))
          name = m[1].strip
        end
        scope_in = assets(section(md, ["### In-Scope", "# SCOPE", "### Scope"]))
        scope_out = assets(section(md, ["### Out-of-Scope", "### Out of Scope"]))
        targets = scope_in.map { |a| a["target"] }
        website = targets.find { |t| t.start_with?("http") }
        cc = Country.derive(targets, website: website)
        basis = "domain"
        if cc == "GLOBAL"
          cc = "ID"
          basis = "platform"
        end
        Model.program(
          id: "rs-#{slug}",
          platform: "redstorm",
          name: name,
          program_url: program_url,
          website: website,
          country_code: cc,
          country_basis: basis,
          org_type: OrgType.derive(targets, website: website),
          offers_bounties: false,
          safe_harbor: "unknown",
          scope_in_count: scope_in.length,
          scope_out_count: scope_out.length,
          submission_state: "open",
          managed: true
        )
      end

      def section(md, headings)
        headings.each do |h|
          idx = md.index(h)
          next unless idx

          rest = md[(idx + h.length)..]
          ["\n### ", "\n# ", "\n## "].each do |stop|
            j = rest.index(stop)
            rest = rest[0...j] if j&.positive?
          end
          return rest
        end
        ""
      end

      def assets(text)
        result = []
        seen = {}
        add = lambda do |target, type|
          target = target.sub(/[.,;\/]+\z/, "")
          next if target.empty? || seen[target]

          seen[target] = true
          result << Model.asset(target, type)
        end
        text.scan(URL_RE) do |url|
          if url.include?("play.google.com") && (m = url.match(APP_RE))
            add.call(m[1], "mobile")
          else
            add.call(url, "web")
          end
        end
        text.each_line do |line|
          line = line.strip.sub(/\A- /, "")
          add.call(line, "domain") if line.start_with?("*.") || (line.match?(DOMAIN_RE) && !line.include?(" ") && !line.start_with?("["))
        end
        result
      end

      def fetch_markdown(url)
        key = ENV["FIRECRAWL_API_KEY"].to_s.strip
        return firecrawl_markdown(url) unless key.empty?

        resp = @http.get(url)
        unless resp.status == 200
          raise "redstorm: status #{resp.status} (set FIRECRAWL_API_KEY to fetch through Firecrawl stealth proxy)"
        end

        resp.body
      end

      def firecrawl_markdown(url)
        require "firecrawl"
        client = (@firecrawl_client ||= Firecrawl::Client.from_env)
        options = Firecrawl::Models::ScrapeOptions.new(
          formats: ["markdown"], wait_for: 8000, proxy: "stealth"
        )
        doc = client.scrape(url, options)
        md = doc.markdown
        raise "redstorm: firecrawl returned no markdown for #{url}" if md.nil? || md.empty?

        md
      end
    end

    register(RedStorm)
  end
end
