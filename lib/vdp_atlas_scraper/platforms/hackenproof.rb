# frozen_string_literal: true

require "json"
require "uri"

module VdpAtlasScraper
  module Platforms
    # Hackenproof scrapes public bug bounty (non-audit) and VDP programs
    # from hackenproof.com/programs-api.
    class Hackenproof
      BASE_URL = "https://hackenproof.com/programs-api"
      PER_PAGE = 100

      SOURCES = [
        {
          kind: :bounty,
          path: "programs",
          query: "not_audits=true",
          web_prefix: "https://hackenproof.com/programs"
        },
        {
          kind: :vdp,
          path: "vdp_programs",
          query: nil,
          web_prefix: "https://hackenproof.com/vdp-programs"
        }
      ].freeze

      def self.platform_name
        "hackenproof"
      end

      EXCLUDED_STATES = %w[completed finished ended closed disabled archived].freeze
      EXCLUDED_TYPES = %w[audit audits hackathon challenge competition contest].freeze

      attr_reader :failed_ids

      def scrape(limit: 0)
        @failed_ids = []
        @http = HttpClient.new(pacing: 0.5)
        @company_websites = {}
        programs = []
        seen = {}

        SOURCES.each do |src|
          page = 1
          loop do
            url = list_url(src, page)
            body, status = begin
              fetch(url)
            rescue StandardError => e
              raise "hackenproof: fetch #{src[:path]} page #{page}: #{e.message}"
            end
            raise "hackenproof: fetch #{src[:path]} page #{page}: status #{status}" unless status == 200

            dir = begin
              JSON.parse(body)
            rescue JSON::ParserError => e
              raise "hackenproof: decode #{src[:path]} page #{page}: #{e.message}"
            end

            items = dir["programs"] || []
            break if items.empty?

            items.each do |item|
              next unless item.is_a?(Hash)
              next if excluded_program?(item)

              slug = item["slug"].to_s.strip
              next if slug.empty? || seen[slug]

              seen[slug] = true
              program = begin
                fetch_program(src, item, slug)
              rescue StandardError => e
                @failed_ids << Model.slugify("hp-#{slug}")
                warn "hackenproof: skipping #{slug}: #{e.class}: #{e.message}"
                next
              end
              next if program == :excluded

              if program.nil?
                @failed_ids << Model.slugify("hp-#{slug}")
                warn "hackenproof: skipping #{slug}: unavailable or forbidden"
                next
              end

              programs << program
              return programs if limit.positive? && programs.length >= limit
            end

            next_page = dir["next_page"]
            break if next_page.nil? || next_page.to_i <= page

            page = next_page.to_i
          end
        end

        programs
      end

      private

      def list_url(src, page)
        params = []
        params << src[:query] if src[:query]
        params << "page=#{page}"
        params << "per_page=#{PER_PAGE}"
        "#{BASE_URL}/#{src[:path]}?#{params.join('&')}"
      end

      def fetch_program(src, item, slug)
        detail_url = "#{BASE_URL}/#{src[:path]}/#{URI.encode_www_form_component(slug)}"
        body, status = fetch(detail_url)
        return nil if status == 403

        raise "fetch #{detail_url}: status #{status}" unless status == 200

        detail = JSON.parse(body)
        raise "unexpected detail payload for #{slug}" unless detail.is_a?(Hash)
        return :excluded if excluded_program?(item, detail)

        map_program(src, item, detail, slug)
      end

      def map_program(src, item, detail, slug)
        domains = []
        scope_in_count = 0
        scope_out_count = 0

        Array(detail["scopes"]).each do |s|
          next unless s.is_a?(Hash)

          target = s["target"].to_s.strip
          next if target.empty?

          if s["out_of_scope"]
            scope_out_count += 1
          else
            scope_in_count += 1
            domains << target
          end
        end

        company_slug = detail.dig("company", "slug").to_s.strip
        website = company_slug.empty? ? nil : fetch_company_website(company_slug)

        is_vdp = src[:kind] == :vdp || detail["program_type"].to_s.strip.downcase == "vdp"
        offers_bounties, reward_min, reward_max, reward_currency = bounty_info(item, detail, is_vdp)

        name = (detail["title"] || item["title"]).to_s.strip
        name = slug if name.empty?

        mgr = (detail["managed_by_company_name"] || item["managed_by_company_name"]).to_s.strip.downcase
        managed = mgr.start_with?("hacken")

        Model.program(
          id: "hp-#{slug}",
          platform: "hackenproof",
          name: name,
          program_url: "#{src[:web_prefix]}/#{slug}",
          website: website,
          country_code: Country.derive(domains, website: website),
          country_basis: "domain",
          org_type: OrgType.derive(domains, website: website),
          offers_bounties: offers_bounties,
          reward_min: reward_min,
          reward_max: reward_max,
          reward_currency: reward_currency,
          safe_harbor: "unknown",
          scope_in_count: scope_in_count,
          scope_out_count: scope_out_count,
          submission_state: derive_submission_state(item, detail),
          managed: managed
        )
      end

      def bounty_info(item, detail, is_vdp)
        return [false, nil, nil, nil] if is_vdp

        r_min = positive_amount(detail["min_bounty"]) || positive_amount(item["min_bounty"])
        r_max = positive_amount(detail["max_bounty"]) || positive_amount(item["max_bounty"])

        if r_max.nil? && detail["rewards"].is_a?(Hash)
          vals = detail["rewards"].values.filter_map { |v| positive_amount(v) }
          unless vals.empty?
            r_max = vals.max
            r_min ||= vals.min
          end
        end

        currency = (r_min || r_max) ? "USD" : nil
        [true, r_min, r_max, currency]
      end

      def excluded_program?(item, detail = nil)
        src = detail || item
        state = (detail&.dig("state") || item["state"]).to_s.strip.downcase
        status_name = (detail&.dig("status", "name") || item.dig("status", "name")).to_s.strip.downcase
        ptype = (detail&.dig("program_type") || item["program_type"]).to_s.strip.downcase
        archived = src["archived"] == true || item["archived"] == true

        archived ||
          EXCLUDED_STATES.include?(state) ||
          EXCLUDED_STATES.include?(status_name) ||
          EXCLUDED_TYPES.include?(ptype)
      end

      def derive_submission_state(item, detail)
        is_private = detail["private"].nil? ? item["private"] : detail["private"]
        return "invite_only" if is_private

        state = (detail["state"] || item["state"]).to_s.strip.downcase
        status_name = (detail.dig("status", "name") || item.dig("status", "name")).to_s.strip.downcase

        return "paused" if state == "paused" || status_name == "paused"

        "open"
      end

      def fetch_company_website(company_slug)
        return @company_websites[company_slug] if @company_websites.key?(company_slug)

        url = "#{BASE_URL}/companies/#{URI.encode_www_form_component(company_slug)}"
        body, status = fetch(url)
        if status == 404
          @company_websites[company_slug] = nil
          return nil
        end
        raise "fetch company #{company_slug}: status #{status}" unless status == 200

        data = JSON.parse(body)
        raise "unexpected company payload for #{company_slug}" unless data.is_a?(Hash)

        website = normalize_website(data["website_link"])
        @company_websites[company_slug] = website
      end

      def normalize_website(raw)
        val = raw.to_s.strip
        return nil if val.empty? || val.match?(/\s/)

        val = "https://#{val}" unless val.match?(%r{\Ahttps?://}i)
        uri = URI.parse(val)
        return nil unless %w[http https].include?(uri.scheme&.downcase)
        return nil if uri.userinfo && !uri.userinfo.empty?

        host = uri.host.to_s
        return nil if host.empty? || !host.include?(".")

        val
      rescue URI::InvalidURIError
        nil
      end

      def positive_amount(val)
        return nil if val.nil?

        num = case val
              when Numeric
                val.to_f
              when String
                s = val.strip
                return nil if s.empty?

                Float(s, exception: false)
              end
        return nil if num.nil? || !num.finite? || num <= 0

        num
      end

      def fetch(url)
        resp = @http.get(url, headers: { "Accept" => "application/json" })
        [resp.body, resp.status]
      end
    end

    VdpAtlasScraper::Platforms.register(Hackenproof)
  end
end
