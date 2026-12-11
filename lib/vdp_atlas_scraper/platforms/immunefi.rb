# frozen_string_literal: true

require "json"
require "time"

module VdpAtlasScraper
  module Platforms
    # Immunefi: scrapes public bug bounty programs from its public
    # JSON catalog (single request, no authentication).
    class Immunefi
      def self.platform_name
        "immunefi"
      end

      CATALOG_URL = "https://immunefi.com/public-api/bounties.json"

      def scrape(limit: 0)
        http = HttpClient.new
        catalog = http.get_json(CATALOG_URL)
        raise "immunefi: catalog response is not an array" unless catalog.is_a?(Array)

        programs = []
        now = Time.now.utc
        catalog.each do |p|
          next unless p.is_a?(Hash)
          next if p["slug"].to_s.empty? || p["project"].to_s.empty?

          end_date = p["endDate"].to_s
          unless end_date.empty?
            begin
              end_time = Time.parse(end_date)
              next if end_time < now
            rescue ArgumentError
              # Go ignores unparseable dates (only skips when the parsed
              # end date is before now).
            end
          end

          scope_in = []
          targets = []
          safe_harbor = "unknown"
          (p["assets"] || []).each do |a|
            next unless a.is_a?(Hash)
            next if a["url"].to_s.empty?

            t = a["type"].to_s
            t = "other" if t.empty?
            scope_in << Model.asset(a["url"].to_s, t)
            targets << a["url"].to_s
            safe_harbor = "stated" if a["isSafeHarbor"]
          end

          website = nil
          if p["websiteUrl"].to_s != ""
            website = p["websiteUrl"].to_s
            targets << website
          end

          state = if p["inviteOnly"]
                    "invite_only"
                  elsif p["isPaused"]
                    "paused"
                  else
                    "open"
                  end

          max_bounty = p["maxBounty"].is_a?(Numeric) ? p["maxBounty"] : 0
          # Emit whole-number rewards as integers without a trailing ".0".
          max_bounty = max_bounty.to_i if max_bounty.is_a?(Float) && max_bounty.finite? && max_bounty == max_bounty.trunc
          reward_max = nil
          currency = nil
          if max_bounty.positive?
            reward_max = max_bounty
            currency = "USD"
          end

          programs << Model.program(
            id: "im-#{p['slug']}",
            platform: "immunefi",
            name: p["project"].to_s,
            program_url: "https://immunefi.com/bug-bounty/#{p['slug']}/information/",
            website: website,
            country_code: Country.derive(targets, website: website),
            country_basis: "domain",
            org_type: OrgType.derive(targets, website: website),
            offers_bounties: max_bounty.positive?,
            reward_min: nil,
            reward_max: reward_max,
            reward_currency: currency,
            safe_harbor: safe_harbor,
            submission_state: state,
            managed: true,
            scope_in_count: scope_in.length,
            scope_out_count: 0
          )
          break if limit.positive? && programs.length >= limit
        end
        programs
      end
    end

    VdpAtlasScraper::Platforms.register(Immunefi)
  end
end
