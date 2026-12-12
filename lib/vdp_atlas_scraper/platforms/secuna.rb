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
      DOMAIN_RE = %r{(?:https?://)?((?:[a-z0-9-]+\.)+(?:com|net|org|io|ph|asia|co|app|dev|me|info|biz|xyz|site|online|tech|ai|gg|to|cc|tv|ws|fm|ly|sh|am|be|de|uk|us|eu|id|sg|my|th|vn|jp|kr|in|au|ca|fr|nl|se|ch|es|it|pl|br|mx|ar|cl|pe|za|ng|ke|eg|ma|ae|sa|qa|kw|il|tr|ua|ru|cn|hk|tw|nz))\b}i

      attr_reader :failed_ids

      def scrape(limit: 0)
        @failed_ids = []
        key = ENV["FIRECRAWL_API_KEY"].to_s.strip
        raise "secuna: set FIRECRAWL_API_KEY to fetch through Firecrawl stealth proxy" if key.empty?

        require "firecrawl"
        @client = Firecrawl::Client.from_env

        programs = []
        parse_cards(fetch_markdown(LIST_URL)).each do |card|
          next unless card[:status] == "Active"
          next if card[:name].match?(/sandbox/i)

          prog = begin
            build_program(card)
          rescue StandardError => e
            @failed_ids << Model.slugify("sec-#{card[:uuid][0, 8]}")
            warn "secuna: skipping #{card[:name]}: #{e.class}: #{e.message}"
            next
          end
          programs << prog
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

        in_domains, out_domains, has_in_section, has_out_section = parse_scope_domains(md)
        scope_in = in_domains.map { |d| Model.asset(d, "domain") }
        scope_out = out_domains.map { |d| Model.asset(d, "domain") }
        website = in_domains.first ? "https://#{in_domains.first}" : nil

        scope_in_count = has_in_section && !scope_in.empty? ? scope_in.length : nil
        scope_out_count = has_out_section && !scope_out.empty? ? scope_out.length : nil

        Model.program(
          id: "sec-#{card[:uuid][0, 8]}",
          platform: "secuna",
          name: card[:name],
          program_url: url,
          website: website,
          country_code: Country.derive(in_domains, website: website),
          country_basis: "domain",
          org_type: OrgType.derive(in_domains, website: website),
          offers_bounties: !reward_max.nil?,
          reward_min: reward_min,
          reward_max: reward_max,
          reward_currency: reward_max.nil? ? nil : "USD",
          safe_harbor: "unknown",
          scope_in_count: scope_in_count,
          scope_out_count: scope_out_count,
          submission_state: card[:protected] ? "invite_only" : "open",
          managed: false
        )
      end

      def parse_scope_domains(md)
        in_lines = []
        out_lines = []
        mode = :none
        scope_level = 0
        has_in_section = false
        has_out_section = false

        md.to_s.each_line do |raw_line|
          line = raw_line.strip
          md_match = line.match(/\A(\#{1,6})\s+(.+)\z/)
          is_bold_heading = !md_match && line.match?(/\A\*\*[^*]+\*\*\s*:?\s*\z/)
          heading_text = (md_match ? md_match[2] : line).gsub(/[*_`]/, "").strip
          level = md_match ? md_match[1].length : (is_bold_heading ? 99 : 0)

          if level.positive? || heading_text.match?(/\A(in[- ]?scope|out[- ]?of[- ]?scope|not in scope)\s*:?\s*\z/i)
            effective_level = level.positive? ? level : 99
            case heading_text
            when /\A(out[- ]?of[- ]?scope|not in scope|excluded(?:\s+targets)?)\s*:?\z/i
              mode = :out
              scope_level = effective_level
              has_out_section = true
              next
            when /\A(in[- ]?scope|eligible\s+targets|scope|targets)\s*:?\z/i
              mode = :in
              scope_level = effective_level
              has_in_section = true
              next
            else
              if level.positive? && effective_level <= scope_level
                mode = :none
                scope_level = 0
              end
            end
          end

          in_lines << raw_line if mode == :in
          out_lines << raw_line if mode == :out
        end

        out_domains = extract_domains(out_lines.join)
        in_domains = extract_domains(in_lines.join) - out_domains
        [in_domains, out_domains, has_in_section, has_out_section]
      end

      def extract_domains(text)
        domains = text.scan(DOMAIN_RE).flatten.map(&:downcase).uniq
        domains.reject do |d|
          d.end_with?("secuna.io", "notion.site", "amazonaws.com", "stackexchange.com",
                      "wikipedia.org", "github.com", "google.com") ||
            d.include?("s3") ||
            d.match?(/\Aco\.[a-z]{2}\z/) # bare public suffix fragment, e.g. "*.co.th" examples
        end
      end
    end

    register(Secuna)
  end
end
