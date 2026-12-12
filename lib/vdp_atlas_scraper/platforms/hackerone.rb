# frozen_string_literal: true

require "json"

module VdpAtlasScraper
  module Platforms
    # HackerOne: a guest session (cookie + CSRF token from the directory
    # page) drives the public GraphQL directory and per-program structured
    # scopes. No account is used.
    class HackerOne
      DIRECTORY_QUERY = <<~GRAPHQL
        query($after: String) {
          teams(first: 50, after: $after, secure_order_by: {started_accepting_at: {_direction: DESC}}, where: {
            _and:[
              {
                _or: [
                  {submission_state:{_eq:open}},
                  {external_program:{}}
                ]},
                {_not:{external_program:{}}},
                {_or:[
                  {_and:[
                    {state:{_neq:sandboxed}},
                    {state:{_neq:soft_launched}}
                  ]},
                {external_program:{}}
              ]}
            ]
          }) {
            pageInfo { endCursor, hasNextPage },
            nodes {
              handle, id, name, offers_bounties, submission_state, triage_active, url, website,
              base_bounty, currency,
              bounty_table {
                bounty_table_rows {
                  nodes { low, medium, high, critical }
                }
              }
            }
          }
        }
      GRAPHQL

      PROGRAM_QUERY = <<~GRAPHQL
        query($handle: String!, $after: String) {
          team(handle: $handle) {
            structured_scopes(first: 100, after: $after, archived: false) {
              pageInfo { endCursor, hasNextPage },
              nodes {
                asset_identifier, asset_type, eligible_for_bounty, eligible_for_submission
              }
            }
          }
        }
      GRAPHQL

      CSRF_RE = /name="csrf-token"\s+content="([^"]+)"/
      B64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

      def self.platform_name
        "hackerone"
      end

      attr_reader :failed_ids

      def scrape(limit: 0)
        @failed_ids = []
        new_session
        teams = directory
        teams = teams.first(limit) if limit.positive? && teams.length > limit
        today = Time.now.utc.strftime("%Y-%m-%d")
        teams.filter_map do |t|
          handle = t["handle"].to_s
          begin
            in_scope, out_scope = scopes(handle)
          rescue StandardError => e
            @failed_ids << Model.slugify("h1-#{handle}")
            warn "hackerone: skipping #{handle}: #{e.class}: #{e.message}"
            next
          end
          website_raw = t["website"].to_s.strip
          website = website_raw.empty? ? nil : website_raw
          domains = in_scope.map { |a| a["target"] }
          r_min, r_max, r_curr = extract_rewards(t)
          Model.program(
            id: "h1-#{handle}",
            platform: "hackerone",
            name: t["name"].to_s,
            program_url: t["url"].to_s,
            website: website,
            country_code: Country.derive(domains, website: website),
            country_basis: "domain",
            org_type: OrgType.derive(domains, website: website),
            offers_bounties: t["offers_bounties"],
            reward_min: r_min,
            reward_max: r_max,
            reward_currency: r_curr,
            safe_harbor: "unknown",
            scope_in_count: in_scope.length,
            scope_out_count: out_scope.length,
            submission_state: t["submission_state"].to_s,
            managed: t["triage_active"]
          )
        end
      end

      private

      def extract_rewards(team)
        vals = []
        base = team["base_bounty"]
        vals << base if base.is_a?(Numeric) && base.positive?

        rows = team.dig("bounty_table", "bounty_table_rows", "nodes") || []
        rows.each do |row|
          next unless row.is_a?(Hash)

          %w[low medium high critical].each do |tier|
            v = row[tier]
            vals << v if v.is_a?(Numeric) && v.positive?
          end
        end

        return [nil, nil, nil] if vals.empty?

        curr = team["currency"].to_s.strip.upcase
        curr = "USD" if curr.empty?
        [vals.min, vals.max, curr]
      end

      def new_session
        @http = HttpClient.new
        resp = @http.get("https://hackerone.com/directory/programs")
        raise "hackerone directory page: status #{resp.status}" unless resp.status == 200

        csrf = resp.body.to_s[CSRF_RE, 1]
        raise "hackerone: csrf token not found on directory page" if csrf.nil?

        @csrf = csrf
      end

      def graphql(query, vars)
        resp = @http.post_json(
          "https://hackerone.com/graphql",
          { "query" => query, "variables" => vars },
          headers: { "X-Csrf-Token" => @csrf }
        )
        raise "hackerone graphql: status #{resp.status}" unless resp.status == 200

        begin
          envelope = JSON.parse(resp.body)
        rescue JSON::ParserError => e
          raise "hackerone graphql: #{e.message}"
        end
        errors = envelope["errors"]
        raise "hackerone graphql errors: #{JSON.generate(errors)}" if errors && !errors.empty?

        envelope["data"]
      end

      def directory
        teams = []
        after = nil
        loop do
          data = graphql(DIRECTORY_QUERY, { "after" => after })
          node = ((data || {})["teams"] || {})
          teams.concat(node["nodes"] || [])
          page_info = node["pageInfo"] || {}
          end_cursor = page_info["endCursor"]
          break if !page_info["hasNextPage"] || end_cursor.nil? || (!after.nil? && end_cursor == after)

          after = end_cursor
        end
        teams.each_with_index.sort_by { |t, i| [numeric_id(t["id"]), i] }.map(&:first)
      end

      # Mirrors Go: ids are base64 GraphQL global ids wrapping
      # gid://hackerone/Engagements::Legacy/<n>; undecodable ids sort as 0.
      # Decoded by hand (StdEncoding semantics) because Ruby 3.4's
      # base64 is a bundled gem, not stdlib.
      def numeric_id(gid)
        raw = decode_base64(gid.to_s)
        return 0 if raw.nil?

        rest = raw.sub(/\Agid:\/\/hackerone\/Engagements::Legacy\//, "")
        rest.match?(/\A-?\d+\z/) ? rest.to_i : 0
      end

      # Strict-ish StdEncoding decode: ignores CR/LF like Go, rejects
      # other invalid characters, bad length, and misplaced padding.
      def decode_base64(s)
        s = s.delete("\r\n")
        return nil unless (s.length % 4).zero?
        return nil unless s.match?(/\A[A-Za-z0-9+\/]*={0,2}\z/)

        padding = s.end_with?("==") ? 2 : (s.end_with?("=") ? 1 : 0)
        core = padding.positive? ? s[0...-padding] : s
        out = String.new(encoding: Encoding::BINARY)
        acc = 0
        nbits = 0
        core.each_char do |c|
          v = B64_ALPHABET.index(c)
          return nil if v.nil?

          acc = (acc << 6) | v
          nbits += 6
          next unless nbits >= 8

          nbits -= 8
          out << ((acc >> nbits) & 0xff)
          acc &= (1 << nbits) - 1 if nbits.positive?
        end
        out
      end

      def scopes(handle)
        in_scope = []
        out_scope = []
        seen = {}
        after = nil
        loop do
          data = graphql(PROGRAM_QUERY, { "handle" => handle, "after" => after })
          node = (((data || {})["team"] || {})["structured_scopes"] || {})
          (node["nodes"] || []).each do |n|
            target = n["asset_identifier"].to_s.strip
            type = n["asset_type"].to_s.downcase.strip
            next if target.empty? || type.empty?

            asset = Model.asset(target, type)
            key = [asset["target"], asset["type"]]
            next if seen[key]

            seen[key] = true
            if n["eligible_for_submission"]
              in_scope << asset
            else
              out_scope << asset
            end
          end
          page_info = node["pageInfo"] || {}
          end_cursor = page_info["endCursor"]
          break if !page_info["hasNextPage"] || end_cursor.nil? || (!after.nil? && end_cursor == after)

          after = end_cursor
        end
        sort_assets(in_scope)
        sort_assets(out_scope)
        [in_scope, out_scope]
      end

      def sort_assets(assets)
        assets.sort! do |a, b|
          cmp = a["target"].to_s <=> b["target"].to_s
          cmp.zero? ? (a["type"].to_s <=> b["type"].to_s) : cmp
        end
      end
    end

    VdpAtlasScraper::Platforms.register(HackerOne)
  end
end
