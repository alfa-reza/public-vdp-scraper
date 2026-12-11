# frozen_string_literal: true

require "uri"

module PublicVdpScraper
  module Platforms
    # GoBugFree scrapes public programs from gobugfree.com.
    # Port of the Go gobugfree module.
    #
    # Go regexp flags translated to Ruby: Go (?i) is Ruby /i, Go (?m)
    # (multiline anchors) is Ruby's default line anchors ^/$, and Go (?s)
    # (dotall) is Ruby /m.
    class GoBugFree
      def self.platform_name
        "gobugfree"
      end

      # Extracts engagement links from the programs directory HTML.
      LIST_RE = %r{href="((?:https?://)?app\.gobugfree\.com/public/engagements/[^"]+)"}
      # Extracts the page title before the first " | " separator.
      TITLE_RE = /<title>([^<]*?)\s*\|\s*/
      # Matches the active state marker in visible text.
      ACTIVE_RE = /^\s*active\s*$/i
      # Matches a max bounty text like "CHF 5,000 Max Bounty".
      BOUNTY_RE = /(CHF|EUR|USD)\s*([0-9][0-9,]*)\s*(?:max|maximum)?\s*bounty/i
      # Splits the document into labelled sections by header text.
      SECTION_RE = /^\s*(scope|in\s*scope|out\s*of\s*scope|out\s*of\s*scope\s*items)\s*[:.\-]?\s*$/i
      # Extracts http(s) URLs from text.
      URL_RE = %r{https?://[^\s<>"{}|\^`\[\]]+}
      # Removes <script> and <style> blocks and their content.
      SCRIPT_RE = /<script\b[^>]*>.*?<\/script>/m
      STYLE_RE = /<style\b[^>]*>.*?<\/style>/m
      TAG_RE = /<[^>]+>/
      # Splits an in-scope / out-of-scope entry line like:
      #   Web MyAsset - this is a description
      ENTRY_RE = %r{^\s*([A-Za-z][A-Za-z0-9 /&-&]*?)\s*[-:]\s*(.+)$}
      # Extracts Launch URL - https://... patterns.
      LAUNCH_URL_RE = %r{launch\s*url\s*[-:]\s*(https?://\S+)}i

      # Fetches the programs directory, then each engagement page.
      # It stops after limit programs when limit > 0.
      def scrape(limit: 0)
        @http = HttpClient.new(pacing: 0.3)
        today = Time.now.utc.strftime("%Y-%m-%d")
        programs = []

        # 1. Fetch the directory page and extract engagement links.
        list_url = "https://gobugfree.com/programs"
        begin
          body, status = fetch(list_url)
        rescue StandardError => e
          raise "gobugfree: fetch programs list: #{e.message}"
        end
        raise "gobugfree: fetch programs list: status #{status}" unless status == 200

        links = extract_links(body)
        return programs if links.empty?

        links.each do |link|
          u = link.strip
          next if u.empty?

          begin
            program = fetch_program(u, today)
          rescue StandardError => e
            raise "gobugfree: #{e.message}"
          end
          next if program.nil?

          programs << program
          return programs if limit.positive? && programs.length >= limit
        end
        programs
      end

      private

      # Fetches one engagement page and maps it onto the schema.
      # Returns nil when the page is skipped (non-200, or unparseable).
      def fetch_program(url, today)
        body, status = fetch(url)
        return nil unless status == 200

        map_program(body, url, today)
      end

      # Parses server-rendered HTML text and maps it to a program,
      # or nil when the page should be skipped (no title, no id).
      def map_program(html_str, url, today)
        # Title before " | " (read from raw HTML before tags are stripped).
        m = TITLE_RE.match(html_str.to_s)
        title = m ? html_unescape(m[1]).strip : ""
        return nil if title.empty?

        text = visible_text(html_str)

        # Active state from visible text.
        submission_state = "closed"
        submission_state = "open" if ACTIVE_RE.match?(text)

        # Max bounty.
        reward_max = nil
        reward_currency = nil
        bounty_offers = false
        if (bm = BOUNTY_RE.match(text))
          code = bm[1].upcase
          raw = bm[2].gsub(",", "")
          begin
            amount = Float(raw)
          rescue ArgumentError, TypeError
            amount = 0.0
          end
          if amount.positive?
            # Go marshals integral float64 rewards without a decimal
            # point; normalize here so the JSON output matches.
            reward_max = normalize_number(amount)
            reward_currency = code
            bounty_offers = true
          end
        end

        # Split into sections.
        sections = section_split(text)

        in_scope, in_domains = parse_scope(sections["inscope"], true)
        out_scope, _out_domains = parse_scope(sections["outscope"], false)

        # Derive a website from the first in-scope URL host, if any.
        website = nil
        unless in_domains.empty?
          host = host_of_url(in_domains[0])
          website = "https://#{host}" unless host.empty?
        end

        # Build id from company + program extracted from url.
        id = id_from_url(url)
        return nil if id.nil?

        country_code = derive_country(in_domains)
        Model.program(
          id: "gbf-#{id}",
          platform: "gobugfree",
          name: title,
          program_url: url,
          website: website,
          country_code: country_code,
          country_basis: country_basis(country_code),
          offers_bounties: bounty_offers,
          reward_min: nil,
          reward_max: reward_max,
          reward_currency: reward_currency,
          safe_harbor: "unknown",
          scope_in: in_scope,
          scope_out: out_scope,
          submission_state: submission_state,
          managed: true,
          last_synced: today
        )
      end

      def id_from_url(raw_url)
        u = raw_url.to_s.strip
        return nil if u.empty?

        trimmed = u.sub(/\Ahttps:\/\//, "")
        trimmed = trimmed.sub(/\Ahttp:\/\//, "")
        trimmed = trim_one_suffix(trimmed, "/")
        parts = trimmed.split("/", -1)
        # expected: app.gobugfree.com/public/engagements/<company>/<program>
        return nil if parts.length < 5

        company = parts[-2]
        program = parts[-1]
        return nil if company.strip.empty? || program.strip.empty?

        "#{company.downcase}-#{program.downcase}"
      end

      # Extracts engagement links from directory HTML.
      def extract_links(html_str)
        text = strip_scripts(html_str)
        out = []
        seen = {}
        text.scan(LIST_RE) do |match|
          u = match[0].to_s.strip
          next if u.empty?

          u = "https://#{u}" unless u.start_with?("http")
          next if seen[u]

          seen[u] = true
          out << u
        end
        out
      end

      # Removes <script> and <style> blocks and their content.
      def strip_scripts(html_str)
        html_str.to_s.gsub(SCRIPT_RE, "").gsub(STYLE_RE, "")
      end

      # Returns the page text with scripts, styles and tags removed and
      # entities unescaped, whitespace normalized.
      def visible_text(html_str)
        s = strip_scripts(html_str).gsub(TAG_RE, "\n")
        s = html_unescape(s)
        s.split("\n", -1).map { |ln| ln.split.join(" ") }.join("\n")
      end

      # Minimal HTML entity unescape (stdlib-only constraint excludes the
      # cgi library): named amp/lt/gt/quot/apos/nbsp plus numeric
      # decimal/hex character references. Unknown entities are left as-is,
      # matching Go's html.UnescapeString for unrecognized names.
      def html_unescape(s)
        s.to_s.gsub(/&(#[xX][0-9a-fA-F]+|#\d+|[a-zA-Z][a-zA-Z0-9]*);/) do
          entity = Regexp.last_match(1)
          case entity.downcase
          when "amp" then "&"
          when "lt" then "<"
          when "gt" then ">"
          when "quot" then '"'
          when "apos" then "'"
          when "nbsp" then " "
          else
            if entity.start_with?("#x", "#X")
              codepoint_to_char(entity[2..].to_i(16))
            elsif entity.start_with?("#")
              codepoint_to_char(entity[1..].to_i(10))
            else
              "&#{entity};"
            end
          end
        end
      end

      def codepoint_to_char(cp)
        return "�" if cp.zero? || cp > 0x10FFFF || (0xD800..0xDFFF).include?(cp)

        cp.chr(Encoding::UTF_8)
      rescue RangeError
        "�"
      end

      # Splits text into labelled sections.
      def section_split(text)
        matches = []
        offset = 0
        while (m = SECTION_RE.match(text, offset))
          matches << [m.begin(0), m.end(0), m.begin(1), m.end(1), m[1]]
          offset = m.end(0)
          offset += 1 if m.end(0) == m.begin(0)
          break if offset > text.length
        end
        return { "inscope" => text, "outscope" => "" } if matches.empty?

        out = {}
        matches.each_with_index do |(_whole_begin, whole_end, cap_begin, cap_end, _cap), i|
          label = normalize_section_label(text[cap_begin...cap_end].to_s.strip.downcase)
          fin = i + 1 < matches.length ? matches[i + 1][0] : text.length
          chunk = text[whole_end...fin].to_s.strip
          next if chunk.empty?

          if out.key?(label)
            out["#{label}_2"] = chunk
          else
            out[label] = chunk
          end
        end
        if out["inscope"].to_s.empty? && out["inscope_2"].to_s.empty?
          if !out["scope"].to_s.empty?
            out["inscope"] = out["scope"]
          else
            out["inscope"] = text
          end
        end
        out
      end

      def normalize_section_label(label)
        label = label.split.join(" ")
        case label
        when "in scope" then "inscope"
        when "out of scope", "out of scope items" then "outscope"
        when "scope" then "scope"
        else label
        end
      end

      # Parses an in-scope or out-of-scope section and returns
      # [assets, derived domains].
      def parse_scope(section, in_scope)
        section = section.to_s
        return [[], []] if section.empty?

        pending_list = []
        section.split("\n", -1).each do |line|
          l = line.strip
          next if l.empty?

          if (m = ENTRY_RE.match(l))
            name = m[1].strip
            desc = m[2].strip
            next if name.empty?

            pending_list << { name: name, lines: [desc] }
            next
          end
          pending_list[-1][:lines] << l unless pending_list.empty?
        end

        assets = []
        domains = []
        pending_list.each do |p|
          full = p[:lines].join("\n")

          # Look for "Launch URL - https://..." patterns first.
          if (lm = LAUNCH_URL_RE.match(full))
            u = trim_one_suffix(lm[1], ".").strip
            if !u.empty? && asset_url?(u)
              assets << Model.asset(u, "web")
              h = host_of_url(u)
              domains << h if !h.empty? && !contains_string?(domains, h)
              next
            end
          end

          urls = extract_urls(full)
          if !urls.empty?
            urls.each do |u|
              tgt = trim_one_suffix(u, ".").strip
              next if tgt.empty?

              if asset_url?(tgt)
                assets << Model.asset(tgt, "web")
                h = host_of_url(tgt)
                domains << h if !h.empty? && !contains_string?(domains, h)
                break
              end
            end
            next
          end

          name = p[:name].strip
          next if name.empty?

          h = host_of_url(name)
          unless h.empty?
            assets << Model.asset("https://#{h}", "web")
            domains << h unless contains_string?(domains, h)
            next
          end
          assets << Model.asset(name, "other")
        end

        return [assets, domains] if in_scope

        out = []
        out_domains = []
        assets.each do |a|
          if asset_url?(a["target"])
            out << a
            h = host_of_url(a["target"])
            out_domains << h unless h.empty?
          end
        end
        [out, out_domains]
      end

      def extract_urls(text)
        out = []
        seen = {}
        text.to_s.scan(URL_RE) do |u0|
          u = trim_one_suffix(u0, ".").strip
          next if u.empty? || seen[u]

          seen[u] = true
          out << u
        end
        out
      end

      def asset_url?(s)
        s.start_with?("http://") || s.start_with?("https://")
      end

      # GETs url through the paced client and returns [body, status];
      # the caller decides how to treat non-200 statuses.
      def fetch(url)
        resp = @http.get(url)
        body = resp.body.to_s.dup
        body.force_encoding("UTF-8")
        body = body.scrub unless body.valid_encoding?
        [body, resp.status]
      end

      def host_of_url(s)
        Country.host_of(s)
      end

      def contains_string?(ss, s)
        ss.include?(s)
      end

      def derive_country(domains)
        code = Country.derive(domains)
        return "CH" if code == "GLOBAL"

        code
      end

      def country_basis(code)
        code == "CH" ? "platform" : "domain"
      end

      # Removes exactly one trailing suffix, mirroring Go's TrimSuffix.
      def trim_one_suffix(s, suffix)
        s = s.to_s
        s.end_with?(suffix) ? s[0...-suffix.length] : s
      end

      def normalize_number(n)
        n == n.truncate ? n.to_i : n
      end
    end

    PublicVdpScraper::Platforms.register(GoBugFree)
  end
end
