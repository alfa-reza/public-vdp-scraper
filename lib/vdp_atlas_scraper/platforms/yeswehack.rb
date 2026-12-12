# frozen_string_literal: true

require "json"

module VdpAtlasScraper
  module Platforms
    # YesWeHack scrapes public programs from api.yeswehack.com.
    class YesWeHack
      def self.platform_name
        "yeswehack"
      end

      attr_reader :failed_ids

      # Fetches every public program, stopping after the last page
      # (items shorter than results_per_page) or after limit programs
      # when limit > 0.
      def scrape(limit: 0)
        @failed_ids = []
        @http = HttpClient.new
        today = Time.now.utc.strftime("%Y-%m-%d")
        programs = []

        page = 1
        loop do
          url = "https://api.yeswehack.com/programs?page=#{page}"
          begin
            body, status = fetch(url)
          rescue StandardError => e
            raise "yeswehack: fetch programs page #{page}: #{e.message}"
          end
          raise "yeswehack: fetch programs page #{page}: status #{status}" unless status == 200

          begin
            dir = JSON.parse(body)
          rescue JSON::ParserError => e
            raise "yeswehack: decode programs page #{page}: #{e.message}"
          end

          items = dir["items"] || []
          items.each do |item|
            next if item["disabled"] == true

            slug = item["slug"].to_s.strip
            next if slug.empty?

            detail = begin
              fetch_detail(slug)
            rescue StandardError => e
              @failed_ids << Model.slugify("ywh-#{slug}")
              warn "yeswehack: skipping #{slug}: #{e.class}: #{e.message}"
              next
            end
            next if detail["disabled"] == true

            submission_state = "open"
            reward_min = positive_or_nil(item["bounty_reward_min"])
            reward_max = positive_or_nil(item["bounty_reward_max"])
            reward_currency =
              if reward_min.nil? && reward_max.nil?
                nil
              else
                "EUR"
              end

            domains = []
            scope_in_count = 0
            (detail["scopes"] || []).each do |s|
              target = s["scope"].to_s.strip
              next if target.empty?

              scope_in_count += 1
              domains << target
            end
            scope_out_count = 0
            (detail["out_of_scope"] || []).each do |s|
              target = s.to_s.strip
              next if target.empty?

              scope_out_count += 1
            end

            program = Model.program(
              id: "ywh-#{slug}",
              platform: "yeswehack",
              name: item["title"].to_s,
              program_url: "https://yeswehack.com/programs/#{slug}",
              website: nil,
              country_code: Country.derive(domains),
              country_basis: "domain",
              org_type: OrgType.derive(domains),
              offers_bounties: positive?(item["bounty_reward_max"]),
              reward_min: reward_min,
              reward_max: reward_max,
              reward_currency: reward_currency,
              safe_harbor: "unknown",
              scope_in_count: scope_in_count,
              scope_out_count: scope_out_count,
              submission_state: submission_state,
              managed: item["managed"]
            )

            programs << program
            return programs if limit.positive? && programs.length >= limit
          end

          results_per_page = (dir["pagination"] || {})["results_per_page"]
          break if results_per_page.nil? || results_per_page <= 0 || items.length < results_per_page

          page += 1
        end
        programs
      end

      private

      def positive?(value)
        !value.nil? && value.is_a?(Numeric) && value.positive?
      end

      def positive_or_nil(value)
        positive?(value) ? value : nil
      end

      # GETs and decodes one program's scopes document.
      def fetch_detail(slug)
        url = "https://api.yeswehack.com/programs/#{URI.encode_www_form_component(slug)}"
        begin
          body, status = fetch(url)
        rescue StandardError => e
          raise "yeswehack: fetch program #{slug.inspect}: #{e.message}"
        end
        raise "yeswehack: fetch program #{slug.inspect}: status #{status}" unless status == 200

        begin
          JSON.parse(body)
        rescue JSON::ParserError => e
          raise "yeswehack: decode program #{slug.inspect}: #{e.message}"
        end
      end

      # GETs url through the paced client and returns [body, status];
      # the caller decides how to treat non-200 statuses.
      def fetch(url)
        resp = @http.get(url, headers: { "Accept" => "application/json" })
        [resp.body, resp.status]
      end
    end

    VdpAtlasScraper::Platforms.register(YesWeHack)
  end
end
