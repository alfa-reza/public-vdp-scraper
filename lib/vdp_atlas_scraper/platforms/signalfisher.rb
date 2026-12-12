# frozen_string_literal: true

require "json"
require "time"

module VdpAtlasScraper
  module Platforms
    # SignalFisher scrapes public engagements from the Bug Bounty CH successor.
    # SignalFisher scrapes public programs from bugbounty.ch (slug "bugbountych").
    class SignalFisher
      def self.platform_name
        "bugbountych"
      end

      attr_reader :enrichment_skipped

      # Fetches public engagements page by page (up to 100 pages), stopping
      # after limit programs when limit > 0.
      def scrape(limit: 0)
        @enrichment_skipped = false
        @http = HttpClient.new
        today = Time.now.utc.strftime("%Y-%m-%d")
        programs = []

        seen_first = {}
        (1..100).each do |page|
          url = "https://api-hacker.signalfisher.com/public/engagements/list?page=#{page}"
          begin
            body, status = fetch(url)
          rescue StandardError => e
            raise "bugbountych: fetch engagements page #{page}: #{e.message}"
          end
          raise "bugbountych: fetch engagements page #{page}: status #{status}" unless status == 200

          begin
            dir = JSON.parse(body)
          rescue JSON::ParserError => e
            raise "bugbountych: decode engagements page #{page}: #{e.message}"
          end

          engagements = dir["engagements"] || []
          break if engagements.empty?

          first = engagements[0]
          first_id = first.is_a?(Hash) ? first["id"].to_s : ""
          break if seen_first[first_id]

          seen_first[first_id] = true
          engagements.each do |eng|
            program = map_engagement(eng, today)
            next if program.nil?

            programs << program
            return programs if limit.positive? && programs.length >= limit
          end
        end
        remaining = limit.positive? ? [limit - programs.length, 0].max : 0
        if !limit.positive? || remaining.positive?
          programs.concat(firecrawl_bug_bounty_programs(today, remaining))
        end
        programs
      end

      # The public API lists only vulnerability disclosure engagements.
      # The rendered public list page also shows bug bounty programs;
      # when FIRECRAWL_API_KEY is set, read them from that page.
      def firecrawl_bug_bounty_programs(today, limit)
        key = ENV["FIRECRAWL_API_KEY"].to_s.strip
        if key.empty?
          @enrichment_skipped = true
          return []
        end

        require "firecrawl"
        client = Firecrawl::Client.from_env
        options = Firecrawl::Models::ScrapeOptions.new(
          formats: ["markdown"], wait_for: 5000, proxy: "stealth"
        )
        doc = client.scrape("https://app.signalfisher.com/public/engagement/list", options)
        md = doc.markdown.to_s
        if md.empty?
          @enrichment_skipped = true
          return []
        end
        section = md.split("## Bug Bounty Programs").last.to_s
        section = section.split("## Vulnerability Disclosure Programs").first.to_s

        programs = []
        section.scan(/^(.+)\n\nActive\n\nDetails\n\n\1\n\nActive\n\nDetails\n\nOrganization\n\n(.+)$/) do |name, _org|
          programs << Model.program(
            id: "bbch-#{Model.slugify(name)}",
            platform: "bugbountych",
            name: name.strip,
            program_url: "https://app.signalfisher.com/public/engagement/list",
            website: nil,
            country_code: "CH",
            country_basis: "platform",
            org_type: "unknown",
            offers_bounties: true,
            reward_min: nil,
            reward_max: nil,
            reward_currency: nil,
            safe_harbor: "unknown",
            scope_in_count: nil,
            scope_out_count: nil,
            submission_state: "open",
            managed: false
          )
          break if limit.positive? && programs.length >= limit
        end
        if programs.empty?
          warn "bugbountych: firecrawl markdown did not match any bug bounty cards; preserving prior enriched records"
          @enrichment_skipped = true
        end
        programs
      rescue StandardError => e
        warn "bugbountych: firecrawl enrichment failed (#{e.class}: #{e.message}); preserving prior enriched records"
        @enrichment_skipped = true
        []
      end

      private

      # Maps one engagement onto a Model.program hash, or nil when the
      # engagement should be skipped (e.g. ended in the past).
      def map_engagement(eng, today)
        end_date_time = eng["endDateTime"].to_s
        if end_date_time != ""
          begin
            end_time = Time.iso8601(end_date_time)
          rescue ArgumentError
            end_time = nil
          end
          return nil if end_time && end_time.utc < Time.now.utc
        end

        return nil unless eng["state"] == 1

        id = eng["id"].to_s
        return nil if id.strip.empty?

        Model.program(
          id: "bbch-#{id}",
          platform: "bugbountych",
          name: eng["title"].to_s,
          program_url: "https://app.signalfisher.com/public/engagement/list",
          website: nil,
          country_code: "CH",
          country_basis: "platform",
          org_type: "unknown",
          offers_bounties: eng["type"] != 10,
          reward_min: nil,
          reward_max: nil,
          reward_currency: nil,
          safe_harbor: "unknown",
          scope_in_count: nil,
          scope_out_count: nil,
          submission_state: submission_state_of(eng["state"]),
          managed: true
        )
      end

      def submission_state_of(state)
        state == 1 ? "open" : "closed"
      end

      # GETs url through the paced client and returns [body, status];
      # the caller decides how to treat non-200 statuses.
      def fetch(url)
        resp = @http.get(url, headers: { "Accept" => "application/json" })
        [resp.body, resp.status]
      end
    end

    VdpAtlasScraper::Platforms.register(SignalFisher)
  end
end
