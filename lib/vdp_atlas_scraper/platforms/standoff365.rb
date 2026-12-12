# frozen_string_literal: true

require "json"
require "uri"

module VdpAtlasScraper
  module Platforms
    # Standoff 365 Bug Bounty (bugbounty.standoff365.com).
    # Uses the public REST API for directory listing and structured scope, and
    # Next.js SSR data for English program titles and structured reward tiers.
    class Standoff365
      class ParseError < StandardError; end

      def self.platform_name
        "standoff365"
      end

      WEB_BASE = "https://bugbounty.standoff365.com"
      API_BASE = "https://api.standoff365.com/api/bug-bounty"
      LIST_API_URL = "#{API_BASE}/program"
      SCOPE_API_URL = "#{API_BASE}/program/scope"
      PROGRAMS_PAGE_URL = "#{WEB_BASE}/en-US/programs"

      PAID_TIERS = %w[low medium high critical].freeze
      OUT_MARKER_RE = /\Aout[- ]?of[- ]?scope\b:?\z|\A(?:вне\s+скоупа|исключения)\b:?\z/i
      OUT_PREFIX_RE = /\Aout[- ]?of[- ]?scope\s*:\s*(.+)\z/i
      IN_MARKER_RE = /\Ain[- ]?scope\b:?\z|\Aв\s+скоупе\b:?\z/i
      URL_OR_HOST_RE = %r{https?://[^\s<>"'),;]+|(?:\*\.)?[a-z0-9-]+(?:\.[a-z0-9-]+)+}i
      NEXT_DATA_RE = %r{<script\s+id="__NEXT_DATA__"[^>]*>(.*?)</script>}m

      attr_reader :failed_ids

      def initialize(http: VdpAtlasScraper::HttpClient.new)
        @http = http
      end

      def scrape(limit: 0)
        @failed_ids = []
        @build_id = nil

        items = fetch_published_listing
        raise "standoff365: no published programs found" if items.empty?

        programs = []
        items.each do |item|
          next unless item["status"].to_s == "published"
          next if item["finished"] == true || !item["archivedAt"].nil?

          if item["terms"].to_s == "only_risks"
            # Schema platforms.schema.json does not yet support a distinct
            # program_type for NTE (only_risks) programs.
            warn "standoff365: skipping #{item['slug'] || item['id']} (only_risks/NTE unsupported by current schema)"
            next
          end

          raw_id = item["id"].to_i
          next unless raw_id.positive?

          pid = "standoff365-#{raw_id}"
          prog = begin
            build_program(item, pid)
          rescue StandardError => e
            @failed_ids << pid
            warn "standoff365: skipping #{item['slug'] || pid}: #{e.class}: #{e.message}"
            next
          end

          programs << prog
          break if limit.positive? && programs.length >= limit
        end
        programs
      end

      private

      def fetch_published_listing
        items_by_id = {}
        page = 1

        loop do
          url = "#{LIST_API_URL}?page=#{page}"
          body, status = fetch_json_text(url)
          raise "standoff365: HTTP #{status} from #{url}" unless status == 200

          data = JSON.parse(body)
          page_items = Array(data["items"])
          break if page_items.empty?

          added = 0
          page_items.each do |item|
            id = item["id"].to_i
            next unless id.positive?
            next if items_by_id.key?(id)

            items_by_id[id] = item
            added += 1
          end

          total_pages = data["total"].to_i
          break if total_pages.positive? && page >= total_pages
          break if added.zero?

          page += 1
        end

        items_by_id.values
      end

      def build_program(item, pid)
        slug = item["slug"].to_s.strip
        raise ParseError, "missing program slug" if slug.empty?

        raw_id = item["id"].to_i
        requires_confirmation = item["withConfirmation"] == true || item["needsConfirmation"] == true

        detail_props = fetch_detail_page_props(slug)
        detail_prog = detail_props["program"].is_a?(Hash) ? detail_props["program"] : {}

        name = detail_prog["name"].to_s.strip
        name = item["name"].to_s.strip if name.empty?
        raise ParseError, "missing program name" if name.empty?

        offers_bounties, reward_min, reward_max, reward_currency = derive_bounty_info(
          detail_props["reward"],
          reward_kind: item["rewardKind"] || detail_prog["rewardKind"]
        )
        submission_state = derive_submission_state(item, requires_confirmation: requires_confirmation)

        if requires_confirmation
          # Do not accept special rules or request restricted /scope details.
          scope_in_count = nil
          scope_out_count = nil
          in_domains = []
        else
          scope_rows = fetch_scopes(raw_id)
          scope = parse_scopes(scope_rows)
          raise ParseError, "missing in-scope assets" if scope[:in_items].empty?

          scope_in_count = scope[:in_items].length
          scope_out_count = scope[:out_items].length
          in_domains = extract_domains(scope[:in_items])
        end

        validate_parsed_fields!(
          name: name,
          offers_bounties: offers_bounties,
          submission_state: submission_state,
          requires_confirmation: requires_confirmation,
          scope_in_count: scope_in_count,
          scope_out_count: scope_out_count
        )

        # Platform metadata does not expose a dedicated company website URL.
        website = nil
        managed = item["standoffTriage"] == true ||
                  item["triageType"].to_s == "full" ||
                  item["hasTriagers"] == true

        Model.program(
          id: pid,
          platform: self.class.platform_name,
          name: name,
          program_url: "#{WEB_BASE}/en-US/programs/#{URI.encode_www_form_component(slug)}",
          website: website,
          country_code: Country.derive(in_domains, website: website),
          country_basis: "domain",
          org_type: OrgType.derive(in_domains, website: website),
          offers_bounties: offers_bounties,
          reward_min: reward_min,
          reward_max: reward_max,
          reward_currency: reward_currency,
          safe_harbor: "unknown",
          scope_in_count: scope_in_count,
          scope_out_count: scope_out_count,
          submission_state: submission_state,
          managed: managed
        )
      end

      def fetch_scopes(program_id)
        url = "#{SCOPE_API_URL}?program_id=#{program_id}&sort=severity"
        body, status = fetch_json_text(url)
        raise ParseError, "scope HTTP #{status}" unless status == 200

        parsed = JSON.parse(body)
        raise ParseError, "unexpected scope payload" unless parsed.is_a?(Array)

        parsed
      rescue JSON::ParserError => e
        raise ParseError, "invalid scope JSON: #{e.message}"
      end

      def parse_scopes(rows)
        in_items = []
        out_items = []
        seen_in = {}
        seen_out = {}

        rows.each do |row|
          next unless row.is_a?(Hash)

          # severity == "none" is used for unrated/mobile/domain assets that are
          # still in-scope; only switch to out-of-scope on explicit markers.
          mode = :in
          row["scope"].to_s.split(/\r?\n/).each do |raw_line|
            line = raw_line.strip
            next if line.empty?

            if OUT_MARKER_RE.match?(line)
              mode = :out
              next
            end
            if IN_MARKER_RE.match?(line)
              mode = :in
              next
            end

            if (m = line.match(OUT_PREFIX_RE))
              target = m[1].strip
              next if target.empty?

              unless seen_out[target]
                seen_out[target] = true
                out_items << target
              end
              next
            end

            if mode == :out
              unless seen_out[line]
                seen_out[line] = true
                out_items << line
              end
            else
              unless seen_in[line]
                seen_in[line] = true
                in_items << line
              end
            end
          end
        end

        { in_items: in_items, out_items: out_items }
      end

      def extract_domains(lines)
        domains = []
        seen = {}
        lines.each do |line|
          cleaned = line.gsub('\*', "*")
          cleaned.scan(URL_OR_HOST_RE) do |token|
            host = Country.host_of(token)
            next if host.empty?
            next if host == "standoff365.com" || host.end_with?(".standoff365.com")
            next if seen[host]

            seen[host] = true
            domains << host
          end
        end
        domains
      end

      def derive_bounty_info(reward, reward_kind:)
        if reward_kind.to_s != "money" && reward.nil?
          return [false, nil, nil, nil]
        end

        raise ParseError, "missing reward data" unless reward.is_a?(Hash)

        # Exclude the "none" (informative) tier so it never inflates or sets
        # monetary bounty ranges.
        paid_tiers = PAID_TIERS.filter_map do |tier|
          t = reward[tier]
          next unless t.is_a?(Hash)

          max_val = positive_amount(t["maxReward"])
          next if max_val.nil?

          {
            min: positive_amount(t["minReward"]),
            max: max_val
          }
        end

        reward_max = paid_tiers.map { |t| t[:max] }.max
        if reward_max.nil?
          return [false, nil, nil, nil] if reward_kind.to_s != "money"

          raise ParseError, "money program has no positive paid tier"
        end

        reward_min = if reward["onlyMaxPayment"] == true
                       nil
                     else
                       paid_tiers.first[:min]
                     end

        currency = reward["currency"].to_s.strip.upcase
        raise ParseError, "missing reward currency" if currency.empty?

        [true, reward_min, reward_max, currency]
      end

      def derive_submission_state(item, requires_confirmation:)
        return "closed" if item["finished"] == true || !item["archivedAt"].nil?
        return "paused" if item["reportsForbidden"] == true
        return "invite_only" if requires_confirmation || item["visibility"].to_s != "public"

        "open"
      end

      def fetch_detail_page_props(slug)
        build_id = resolve_build_id
        escaped_slug = URI.encode_www_form_component(slug)
        data_url = "#{WEB_BASE}/_next/data/#{build_id}/en-US/programs/#{escaped_slug}.json"
        body, status = fetch_json_text(data_url)

        if status == 200
          parsed = JSON.parse(body)
          props = parsed["pageProps"]
          return props if props.is_a?(Hash)
        end

        if status == 404
          # Build ID may have rotated; fall back to SSR HTML once and refresh.
          html, html_status = fetch_html_text("#{WEB_BASE}/en-US/programs/#{escaped_slug}")
          raise ParseError, "detail HTML HTTP #{html_status}" unless html_status == 200

          next_data = parse_next_data(html)
          new_build_id = next_data["buildId"].to_s.strip
          @build_id = new_build_id unless new_build_id.empty?
          props = next_data.dig("props", "pageProps")
          return props if props.is_a?(Hash)
        end

        raise ParseError, "detail SSR HTTP #{status}"
      rescue JSON::ParserError => e
        raise ParseError, "invalid detail JSON: #{e.message}"
      end

      def resolve_build_id
        return @build_id if @build_id && !@build_id.empty?

        html, status = fetch_html_text(PROGRAMS_PAGE_URL)
        raise "standoff365: HTTP #{status} from #{PROGRAMS_PAGE_URL}" unless status == 200

        next_data = parse_next_data(html)
        bid = next_data["buildId"].to_s.strip
        raise "standoff365: missing Next.js buildId at #{PROGRAMS_PAGE_URL}" if bid.empty?

        @build_id = bid
      end

      def parse_next_data(html)
        m = html.match(NEXT_DATA_RE)
        raise ParseError, "missing __NEXT_DATA__" unless m

        JSON.parse(m[1])
      end

      def validate_parsed_fields!(fields)
        raise ParseError, "invalid name" if fields[:name].to_s.empty?
        raise ParseError, "missing offers_bounties" if fields[:offers_bounties].nil?
        raise ParseError, "invalid submission_state" unless %w[open paused closed invite_only].include?(fields[:submission_state])

        return if fields[:requires_confirmation]
        raise ParseError, "missing scope counts" if fields[:scope_in_count].nil? || fields[:scope_out_count].nil?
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

      def fetch_json_text(url)
        resp = @http.get(url, headers: { "Accept" => "application/json, text/plain, */*" })
        [resp.body.to_s.dup.force_encoding("UTF-8").scrub, resp.status]
      end

      def fetch_html_text(url)
        resp = @http.get(url, headers: { "Accept" => "text/html,application/xhtml+xml,*/*;q=0.8" })
        [resp.body.to_s.dup.force_encoding("UTF-8").scrub, resp.status]
      end
    end

    register(Standoff365)
  end
end
