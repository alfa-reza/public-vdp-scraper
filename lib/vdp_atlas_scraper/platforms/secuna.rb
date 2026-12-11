# frozen_string_literal: true

module VdpAtlasScraper
  module Platforms
    # Secuna (platform.secuna.io). The program list and public program
    # pages are JS-rendered and the platform API requires authorization,
    # so pages are fetched through the Firecrawl Ruby SDK stealth proxy
    # when FIRECRAWL_API_KEY is set.
    class Secuna
      def self.platform_name
        "secuna"
      end

      LIST_URL = "https://platform.secuna.io/programs"
      CARD_RE = /\[(Active|Ended)\\[\s\S]*?\]\(https:\/\/platform\.secuna\.io\/programs\/([0-9a-f-]{36})\)/
      SAFE_HARBOR_RE = /safe harbor|not pursue or support any legal action|will not initiate or support legal action|not initiate or support legal action/i
      DOMAIN_RE = %r{(?:https?://)?((?:[a-z0-9-]+\.)+(?:com|net|org|io|ph|asia|co|app|dev|me|info|biz|xyz|site|online|tech|ai|gg|to|cc|tv|ws|fm|ly|sh|am|be|de|uk|us|eu|id|sg|my|th|vn|jp|kr|in|au|ca|fr|nl|se|ch|es|it|pl|br|mx|ar|cl|pe|za|ng|ke|eg|ma|ae|sa|qa|kw|il|tr|ua|ru|cn|hk|tw|nz))\b}i

      def scrape(limit: 0)
        key = ENV["FIRECRAWL_API_KEY"].to_s.strip
        raise "secuna: set FIRECRAWL_API_KEY to fetch through Firecrawl stealth proxy" if key.empty?

        require "firecrawl"
        @client = Firecrawl::Client.from_env

        programs = []
        parse_cards(fetch_markdown(LIST_URL)).each do |card|
          next unless card[:status] == "Active"
          next if card[:name].match?(/sandbox/i)

          programs << build_program(card)
          break if limit.positive? && programs.length >= limit
        end
        programs
      end

      private

      def fetch_markdown(url)
        sleep 7 # Firecrawl free-tier rate limit is 10 requests/minute
        options = Firecrawl::Models::ScrapeOptions.new(
          formats: ["markdown"], wait_for: 6000, proxy: "stealth"
        )
        doc = @client.scrape(url, options)
        md = doc.markdown
        raise "secuna: firecrawl returned no markdown for #{url}" if md.nil? || md.empty?

        md
      end

      def parse_cards(md)
        cards = []
        md.scan(CARD_RE) do |status, uuid|
          chunk = Regexp.last_match(0)
          lines = chunk.gsub("\\", "").lines.map(&:strip).reject(&:empty?)
          lines.reject! { |l| l.start_with?("![") }
          name = lines[1].to_s.gsub(/!\[[^\]]*\]\([^)]*\)/, "").strip
          bounty = chunk.match(/Bounty Range: \$([\d,]+) - \$([\d,]+)/)
          cards << {
            status: status,
            uuid: uuid,
            name: name,
            protected: chunk.include?("Protected Program"),
            reward_min: bounty ? bounty[1].delete(",").to_i : nil,
            reward_max: bounty ? bounty[2].delete(",").to_i : nil
          }
        end
        cards
      end

      def build_program(card)
        url = "https://platform.secuna.io/programs/#{card[:uuid]}"
        md = fetch_markdown(url)

        reward_max = card[:reward_max]
        reward_min = card[:reward_min]
        if reward_max.nil?
          amounts = md.scan(/\$([\d,]+(?:\.\d+)?)/).flatten.map { |a| a.delete(",").to_f }
          reward_max = amounts.max
          reward_min = amounts.reject { |a| a.zero? }.min
        end

        domains = md.scan(DOMAIN_RE).flatten.map(&:downcase).uniq
        domains.reject! do |d|
          d.end_with?("secuna.io", "notion.site", "amazonaws.com", "stackexchange.com",
                      "wikipedia.org", "github.com", "google.com") ||
            d.include?("s3") ||
            d.match?(/\Aco\.[a-z]{2}\z/) # bare public suffix fragment, e.g. "*.co.th" examples
        end
        scope_in = domains.map { |d| Model.asset(d, "domain") }
        website = domains.first ? "https://#{domains.first}" : nil

        Model.program(
          id: "sec-#{card[:uuid][0, 8]}",
          platform: "secuna",
          name: card[:name],
          program_url: url,
          website: website,
          country_code: Country.derive(domains, website: website),
          country_basis: "domain",
          org_type: OrgType.derive(domains, website: website),
          offers_bounties: !reward_max.nil?,
          reward_min: reward_min,
          reward_max: reward_max,
          reward_currency: reward_max.nil? ? nil : "USD",
          safe_harbor: md.match?(SAFE_HARBOR_RE) ? "stated" : "unknown",
          scope_in_count: scope_in.length,
          scope_out_count: 0,
          submission_state: card[:protected] ? "invite_only" : "open",
          managed: false
        )
      end
    end

    register(Secuna)
  end
end
