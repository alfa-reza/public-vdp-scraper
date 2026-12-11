# frozen_string_literal: true

require "uri"

module VdpAtlasScraper
  module Platforms
    # Scrapes public programs from bugbase.ai.
    class Bugbase
      def self.platform_name
        "bugbase"
      end

      PROGRAM_JSON_RE = /\{"_id"\s*:\s*"/
      IN_SCOPE_HEADER_RE = /(in-?scope|in scope|eligible targets|targets|what you can test)/i
      OUT_SCOPE_HEADER_RE = /(out-?of-?scope|out of scope|what you cannot test|not in scope)/i
      URL_RE = %r{https?://[^\s<>"{}|\^`\[\]]+}
      BARE_DOMAIN_RE = /\b[a-z0-9.-]+\.[a-z]{2,}\b/
      RSC_CHUNK_RE = /self\.__next_f\.push\(\[1\s*,\s*"((?:[^"\\]|\\.)*)"\]\)/
      FILE_EXTS = %w[.js .css .json .png .jpg .jpeg .svg .ico .woff .woff2 .map .txt .md .gif .webp .mp4 .pdf].freeze

      def scrape(limit: 0)
        @http = HttpClient.new
        today = Time.now.utc.strftime("%Y-%m-%d")
        programs = []
        seen_ids = {}

        list_url = "https://bugbase.ai/programs"
        begin
          body, status = fetch(list_url)
        rescue => e
          raise "bugbase: fetch programs list: #{e.message}"
        end
        raise "bugbase: fetch programs list: status #{status}" unless status == 200

        begin
          blob = rsc_blob(body)
        rescue => e
          raise "bugbase: parse programs list blob: #{e.message}"
        end

        find_program_objects(blob).each do |raw|
          begin
            prog, ok = parse_program(raw)
          rescue => e
            raise "bugbase: parse program #{raw}: #{e.message}"
          end
          next unless ok

          id = if prog[:username].nil? || prog[:username].empty?
                 "bb-#{prog[:id_token]}"
               else
                 "bb-#{prog[:username]}"
               end
          next if seen_ids[id]

          seen_ids[id] = true

          begin
            program = detail(prog[:username].to_s, today, id, prog)
          rescue StandardError => e
            warn "bugbase: skipping #{prog[:username]}: #{e.class}: #{e.message}"
            next
          end
          programs << program
          return programs if limit.positive? && programs.length >= limit
        end
        programs
      end

      private

      # Extracts normalized fields from one raw program JSON object string.
      # Returns [hash, true], or [hash, false] when a required field is
      # missing or the program is private.
      def parse_program(raw)
        p = {
          id_token: "", name: "", username: "", program_type: "",
          is_private: false, is_managed: false,
          bounty_low: "", bounty_medium: "", bounty_high: "", bounty_critical: ""
        }
        v = extract_field(raw, "_id")
        return [p, false] if v.nil?
        p[:id_token] = v

        v = extract_field(raw, "programName")
        return [p, false] if v.nil?
        p[:name] = v

        v = extract_field(raw, "programUsername")
        return [p, false] if v.nil?
        p[:username] = v

        v = extract_field(raw, "programType")
        return [p, false] if v.nil?
        p[:program_type] = v

        b = extract_bool(raw, "isPrivate")
        p[:is_private] = b unless b.nil?
        b = extract_bool(raw, "isManaged")
        p[:is_managed] = b unless b.nil?

        v = extract_field(raw, "low")
        p[:bounty_low] = v unless v.nil?
        v = extract_field(raw, "medium")
        p[:bounty_medium] = v unless v.nil?
        v = extract_field(raw, "high")
        p[:bounty_high] = v unless v.nil?
        v = extract_field(raw, "critical")
        p[:bounty_critical] = v unless v.nil?

        return [p, false] if p[:is_private]

        [p, true]
      end

      def detail(username, today, id, parsed)
        detail_url = "https://bugbase.ai/programs/#{URI.encode_www_form_component(username)}"
        begin
          body, status = fetch(detail_url)
        rescue => e
          raise "bugbase: fetch program #{username}: #{e.message}"
        end
        raise "bugbase: fetch program #{username}: status #{status}" unless status == 200

        begin
          blob = rsc_blob(body)
        rescue => e
          raise "bugbase: parse program #{username} blob: #{e.message}"
        end

        scope_in, scope_out = parse_scope(blob)
        scope_in = filter_assets(scope_in)
        scope_out = filter_assets(scope_out)
        # A target cannot be both in and out of scope; in-scope wins.
        in_set = {}
        scope_in.each { |a| in_set[a["target"]] = true }
        scope_out = scope_out.reject { |a| in_set[a["target"]] }
        domains = scope_host_candidates(scope_in, scope_out)

        website = derive_website(scope_in, scope_out)

        offers, reward_min, reward_max, currency = bounty_info(parsed)

        derived = Country.derive(domains, website: website)
        country_code = derived
        country_basis = "domain"
        if country_code == "GLOBAL"
          country_code = "IN"
          country_basis = "platform"
        end

        Model.program(
          id: id,
          platform: "bugbase",
          name: parsed[:name],
          program_url: detail_url,
          website: website,
          country_code: country_code,
          country_basis: country_basis,
          org_type: OrgType.derive(domains, website: website),
          offers_bounties: offers,
          reward_min: reward_min,
          reward_max: reward_max,
          reward_currency: currency,
          safe_harbor: "unknown",
          scope_in_count: scope_in.length,
          scope_out_count: scope_out.length,
          submission_state: "open",
          managed: parsed[:is_managed]
        )
      end

      def bounty_info(p)
        values = [p[:bounty_low], p[:bounty_medium], p[:bounty_high], p[:bounty_critical]]
        offers = p[:program_type] == "bugbounty"
        positives = []
        values.each do |s|
          begin
            v = Float(s.to_s.strip)
          rescue ArgumentError, TypeError
            next
          end
          next unless v.positive?

          positives << v
          offers = true
        end
        return [false, nil, nil, nil] if positives.empty?

        # Emit whole-number rewards as integers without a trailing ".0".
        [offers, normalize_number(positives.min), normalize_number(positives.max), "USD"]
      end

      def normalize_number(n)
        n == n.truncate ? n.to_i : n
      end

      # Concatenates RSC flight chunks and JSON-unescapes the payload
      # strings to recover the embedded data blob.
      def rsc_blob(html_str)
        chunks = []
        html_str.to_s.scan(RSC_CHUNK_RE) do |m|
          s = m[0].to_s.strip
          next if s.empty?

          s = json_unescape(s)
          chunks << s unless s.empty?
        end
        raise "bugbase: no RSC flight chunks found" if chunks.empty?

        chunks.join("")
      end

      def json_unescape(s)
        out = +""
        chars = s.chars
        i = 0
        while i < chars.length
          b = chars[i]
          if b != "\\"
            out << b
            i += 1
            next
          end
          i += 1
          break if i >= chars.length

          case chars[i]
          when '"', "\\", "/"
            out << chars[i]
          when "b"
            out << "\b"
          when "f"
            out << "\f"
          when "n"
            out << "\n"
          when "r"
            out << "\r"
          when "t"
            out << "\t"
          when "u"
            if i + 4 < chars.length
              hex = chars[(i + 1)..(i + 4)].join
              if hex.match?(/\A[0-9a-fA-F]{4}\z/)
                r = hex.to_i(16)
                if (0xD800..0xDFFF).include?(r) || r > 0x10FFFF
                  out << "\uFFFD"
                else
                  begin
                    out << r.chr(Encoding::UTF_8)
                  rescue RangeError
                    out << "\uFFFD"
                  end
                end
              end
              i += 4
            end
          else
            out << chars[i]
          end
          i += 1
        end
        out
      end

      # Returns raw JSON-like substrings for each program object in blob.
      def find_program_objects(blob)
        idxs = []
        blob.scan(PROGRAM_JSON_RE) { idxs << Regexp.last_match.begin(0) }
        out = []
        seen = {}
        chars = blob.chars
        idxs.each do |start|
          finish = find_object_end(chars, start)
          next if finish.negative?

          obj = chars[start...finish].join.strip
          next if obj.empty? || seen[obj]

          seen[obj] = true
          out << obj
        end
        out
      end

      def find_object_end(chars, start)
        depth = 0
        in_string = false
        escape = false
        i = start
        while i < chars.length
          b = chars[i]
          if in_string
            if escape
              escape = false
            elsif b == "\\"
              escape = true
            elsif b == '"'
              in_string = false
            end
          else
            case b
            when '"'
              in_string = true
            when "{"
              depth += 1
            when "}"
              depth -= 1
              return i + 1 if depth.zero?
            end
          end
          i += 1
        end
        -1
      end

      def extract_field(raw, key)
        re = Regexp.new("\"#{Regexp.escape(key)}\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"")
        m = re.match(raw.to_s)
        return nil unless m

        json_unescape(m[1])
      end

      def extract_bool(raw, key)
        re = Regexp.new("\"#{Regexp.escape(key)}\"\\s*:\\s*(true|false)")
        m = re.match(raw.to_s)
        return nil unless m

        m[1] == "true"
      end

      def parse_scope(blob)
        in_start = -1
        in_end = -1
        out_start = -1
        out_end = -1

        if (m = IN_SCOPE_HEADER_RE.match(blob))
          in_start = m.begin(0)
          in_end = m.end(0)
        end
        if (m = OUT_SCOPE_HEADER_RE.match(blob))
          out_start = m.begin(0)
          out_end = m.end(0)
        end

        if in_start >= 0
          in_end = blob.length
          in_end = out_start if out_start > in_start && out_start < in_end
        end
        out_end = blob.length if out_start >= 0

        in_section = ""
        out_section = ""
        in_section = blob[in_start...in_end].strip if in_start >= 0 && in_start < in_end
        out_section = blob[out_start...out_end].strip if out_start >= 0 && out_start < out_end

        scope_in = in_section.empty? ? [] : extract_scope_assets(in_section)
        scope_out = out_section.empty? ? [] : extract_scope_assets(out_section)
        [scope_in, scope_out]
      end

      # Reports whether a dotted token is a filename or asset reference
      # rather than a host (e.g. chunk-abc.js, styles.css).
      def file_like?(w)
        FILE_EXTS.any? { |ext| w.end_with?(ext) }
      end

      # Drops platform and asset-host noise from scope lists.
      def filter_assets(assets)
        out = []
        assets.each do |a|
          host = host_of_url(a["target"])
          host = a["target"].to_s.downcase if host.empty?
          next if host == "bugbase.ai" || host.end_with?(".bugbase.ai") ||
                  host.end_with?(".amazonaws.com") || host == "amazonaws.com" ||
                  host.end_with?(".cloudfront.net") || host.end_with?(".googleapis.com") ||
                  host.end_with?(".gstatic.com") || host.end_with?(".w3.org")

          out << a
        end
        out
      end

      def extract_scope_assets(text)
        assets = []
        targets = {}

        text.scan(URL_RE) do |u|
          tgt = u.strip
          tgt = tgt[0...-1] if tgt.end_with?(".")
          if (i = tgt.index(")"))
            tgt = tgt[0...i]
          end
          tgt = tgt.sub(/[.,;]+\z/, "")
          next if tgt.empty? || file_like?(tgt.downcase)
          next unless tgt.start_with?("http://") || tgt.start_with?("https://")
          next if targets[tgt]

          targets[tgt] = true
          assets << Model.asset(tgt, "web") unless host_of_url(u).empty?
        end

        # Bare domains: words that look like hosts near scope prose; only
        # add if not already present as a URL target.
        text.downcase.scan(BARE_DOMAIN_RE) do |w0|
          w = w0.strip
          w = w[0...-1] if w.end_with?(".")
          next if w.empty? || targets[w] || file_like?(w)

          host = host_of_url("https://#{w}")
          next if host.empty? || !host.include?(".")

          targets[w] = true
          assets << Model.asset(host, "web")
        end

        # Deduplicate by target.
        seen = {}
        dedup = []
        assets.each do |a|
          next if seen[a["target"]]

          seen[a["target"]] = true
          dedup << a
        end
        dedup
      end

      def scope_host_candidates(scope_in, scope_out)
        hosts = []
        seen = {}
        (scope_in + scope_out).each do |a|
          h = host_of_url(a["target"])
          next if h.empty? || seen[h]

          seen[h] = true
          hosts << h
        end
        hosts
      end

      def derive_website(scope_in, scope_out)
        candidates = scope_in.select { |a| a["target"].start_with?("http://", "https://") }
        if candidates.empty?
          candidates = scope_out.select { |a| a["target"].start_with?("http://", "https://") }
        end
        return nil if candidates.empty?

        host = host_of_url(candidates[0]["target"])
        return nil if host.empty?

        "https://#{host}"
      end

      def host_of_url(s)
        Country.host_of(s)
      end

      def fetch(url)
        resp = @http.get(url)
        body = resp.body.to_s.dup
        body.force_encoding("UTF-8")
        body = body.scrub unless body.valid_encoding?
        [body, resp.status]
      end
    end

    register(Bugbase)
  end
end
