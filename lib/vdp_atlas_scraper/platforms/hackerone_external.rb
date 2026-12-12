# frozen_string_literal: true

module VdpAtlasScraper
  module Platforms
    # HackerOne (External Directory): external program references listed in the
    # HackerOne directory without submission_state: open filtering, without
    # per-program scope requests, and without crawling external websites.
    class HackerOneExternal
      include VdpAtlasScraper::HackerOneBase

      DIRECTORY_QUERY = <<~GRAPHQL
        query($after: String) {
          teams(first: 100, after: $after, secure_order_by: {started_accepting_at: {_direction: DESC}}, where: {
            external_program: {}
          }) {
            pageInfo { endCursor, hasNextPage },
            nodes {
              handle, id, name, url, website,
              external_program {
                id, _id, handle, name, disclosure_url, disclosure_email, policy_url
              }
            }
          }
        }
      GRAPHQL

      def self.platform_name
        "hackerone-external"
      end

      def scrape(limit: 0)
        @failed_ids = []
        new_session
        teams = fetch_directory(DIRECTORY_QUERY)
        raise "hackerone-external: no programs found" if teams.empty?

        programs = []
        seen_pids = {}

        teams.each do |t|
          next unless t.is_a?(Hash)

          ep = t["external_program"]
          next unless ep.is_a?(Hash)

          pid = stable_id(t, ep)
          next if seen_pids[pid]

          record = begin
            build_program(t, ep, pid)
          rescue StandardError => e
            @failed_ids << pid
            warn "hackerone-external: skipping #{t['handle'] || pid}: #{e.class}: #{e.message}"
            next
          end

          seen_pids[pid] = true
          programs << record
          break if limit.positive? && programs.length >= limit
        end

        programs
      end

      private

      def stable_id(team, ep)
        raw_ep = ep["_id"].to_s.strip
        ep_num = raw_ep.match?(/\A\d+\z/) ? raw_ep.to_i : numeric_gid(ep["id"])
        return "h1-ext-#{ep_num}" if ep_num.positive?

        team_num = numeric_gid(team["id"])
        return "h1-ext-t#{team_num}" if team_num.positive?

        Model.slugify("h1-ext-#{ep['handle'] || team['handle'] || team['id']}")
      end

      def build_program(team, ep, pid)
        handle = (ep["handle"] || team["handle"]).to_s.strip
        name = ep["name"].to_s.strip
        name = team["name"].to_s.strip if name.empty?
        name = handle if name.empty?
        raise "missing external program name" if name.empty?

        program_url = normalize_http_url(team["url"])
        program_url ||= "https://hackerone.com/#{handle}" unless handle.empty?
        raise "missing directory url" if program_url.nil?

        website = normalize_http_url(team["website"])
        policy_url = normalize_http_url(ep["policy_url"])
        disclosure_url = normalize_http_url(ep["disclosure_url"])
        email = ep["disclosure_email"].to_s.strip
        contact_email = email.empty? ? nil : email

        domain_hints = [website, policy_url, disclosure_url].compact

        # External directory entries are reference-only; unknown bounty,
        # scope, and submission fields stay null and safe_harbor stays unknown.
        Model.program(
          preserve_nil: true,
          id: pid,
          platform: self.class.platform_name,
          name: name,
          program_url: program_url,
          website: website,
          policy_url: policy_url,
          disclosure_url: disclosure_url,
          contact_email: contact_email,
          country_code: Country.derive(domain_hints, website: website),
          country_basis: "domain",
          org_type: OrgType.derive(domain_hints, website: website),
          offers_bounties: nil,
          reward_min: nil,
          reward_max: nil,
          reward_currency: nil,
          safe_harbor: "unknown",
          scope_in_count: nil,
          scope_out_count: nil,
          submission_state: nil,
          managed: false
        )
      end
    end

    register(HackerOneExternal)
  end
end
