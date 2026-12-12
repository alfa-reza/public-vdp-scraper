# frozen_string_literal: true

require "uri"

module VdpAtlasScraper
  module Platforms
    # Scrapes public programs from whitehub.net (Vietnam).
    class WhiteHub
      def self.platform_name
        "whitehub"
      end

      SLUG_RE = /href="(?:https:\/\/whitehub\.net)?(?:\/en)?\/programs\/([a-z0-9][a-z0-9\-]*)(?:[?#][^"]*)?"/
      PAGE_RE = /href="((?:https:\/\/whitehub\.net)?(?:\/en)?\/programs\?page=\d+(?:&amp;[^"]*)?)"/
      TITLE_RE = /<title[^>]*>(.*?)<\/title>/im
      SCRIPT_RE = /<script\b[^>]*>.*?<\/script>/im
      STYLE_RE = /<style\b[^>]*>.*?<\/style>/im
      TAG_RE = /<[^>]+>/
      PAUSED_RE = /^\s*(paused|tạm dừng|program paused|chương trình tạm dừng)\s*\.?\s*$/i
      PAUSED_PHRASE_RE = /\b(chương trình đã tạm dừng|program (is|has been) paused)\b/i
      CLOSED_RE = /^\s*(closed|ended|inactive|đã kết thúc|đã đóng|program closed|program ended|chương trình đã kết thúc)\s*\.?\s*$/i
      ENDED_PHRASE_RE = /\b((this|the) program (is|has been) (closed|ended)|program has (ended|closed)|chương trình đã (kết thúc|đóng))\b/i
      AMT_CURR_RE = /([0-9]+(?:[.,][0-9]+)*)\s*(USD|VND)\b/i
      CURR_AMT_RE = /\b(USD|VND)\s*([0-9]+(?:[.,][0-9]+)*)/i
      RANGE_RE = /([0-9]+(?:[.,][0-9]+)*)\s*-\s*([0-9]+(?:[.,][0-9]+)*)\s*(USD|VND)\b/i
      URL_RE = %r{https?://[^\s<>"{}|\^`\[\]]+}
      DOMAIN_TEXT_RE = /\b(\*\.)?[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+/i
      PACKAGE_TEXT_RE = /[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+/
      BARE_DOMAIN_RE = /\A(\*\.)?([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}\z/i
      MOBILE_LABEL_RE = /\b(android|ios|mobile|package|bundle)\b/i
      THOUSAND_DOT_RE = /\A\d+(\.\d{3})+\z/

      attr_reader :failed_ids

      def scrape(limit: 0)
        @failed_ids = []
        @http = HttpClient.new
        today = Time.now.utc.strftime("%Y-%m-%d")
        programs = []

        slugs = directory
        slugs.each do |slug|
          program = begin
            fetch_program(slug, today)
          rescue StandardError => e
            @failed_ids << Model.slugify("wh-#{slug}")
            warn "whitehub: skipping #{slug}: #{e.class}: #{e.message}"
            next
          end
          next if program.nil?

          programs << program
          return programs if limit.positive? && programs.length >= limit
        end
        programs
      end

      private

      # Fetches the programs directory (and its /en twin) plus any
      # pagination pages linked from them, returning deduplicated slugs
      # in first-seen order.
      def directory
        queue = [
          "https://whitehub.net/programs",
          "https://whitehub.net/en/programs"
        ]
        visited = {}
        seen_slug = {}
        slugs = []

        idx = 0
        while idx < queue.length
          break if visited.length >= 40

          page_url = queue[idx]
          idx += 1
          next if visited[page_url]

          visited[page_url] = true
          begin
            body, status = fetch(page_url)
          rescue StandardError => e
            raise "whitehub: incomplete directory fetch #{page_url}: #{e.message}"
          end
          raise "whitehub: incomplete directory fetch #{page_url}: status #{status}" unless status == 200

          page = body
          page.scan(SLUG_RE) do |m|
            slug = m[0].to_s.strip.downcase
            next if slug.empty? || seen_slug[slug]

            seen_slug[slug] = true
            slugs << slug
          end
          page.scan(PAGE_RE) do |m|
            href = html_unescape(m[0].to_s.strip)
            next if href.empty?

            resolved = href.start_with?("http") ? href : "https://whitehub.net#{href}"
            queue << resolved unless visited[resolved]
          end
        end

        slugs
      end

      # Fetches one program; returns nil only for programs intentionally
      # excluded (closed/ended/inactive). HTTP/parse/enrichment failures raise
      # so scrape records them in failed_ids.
      def fetch_program(slug, today)
        detail_url = "https://whitehub.net/programs/#{slug}"
        begin
          body, status = fetch(detail_url)
        rescue StandardError => e
          raise "fetch program #{slug}: #{e.message}"
        end
        raise "fetch program #{slug}: status #{status}" unless status == 200

        page = body
        name = name_from_title(title_text(page))
        raise "missing program name for #{slug}" if name.empty?

        lines = visible_lines(page)
        return nil if closed?(lines)

        submission_state = paused?(lines) ? "paused" : "open"
        reward_max, reward_currency, has_reward = reward_from_text(visible_text(lines))

        scope_in = []
        scope_out = []
        targets_url = "https://whitehub.net/en/programs/#{slug}/targets"
        begin
          tbody, tstatus = fetch(targets_url)
        rescue StandardError => e
          raise "fetch targets #{slug}: #{e.message}"
        end
        if tstatus == 200
          scope_in, scope_out = parse_targets_table(visible_lines(tbody))
        elsif tstatus != 404
          raise "fetch targets #{slug}: status #{tstatus}"
        end
        pol_in, pol_out = policy_scope(lines)
        scope_in = merge_assets(scope_in, pol_in, scope_out)
        scope_out = merge_assets(scope_out, pol_out, scope_in)

        unless has_reward
          bounty_url = "https://whitehub.net/en/programs/#{slug}/bounty"
          begin
            bbody, bstatus = fetch(bounty_url)
          rescue StandardError => e
            raise "fetch bounty #{slug}: #{e.message}"
          end
          if bstatus == 200
            amt, curr, ok = reward_from_bounty_text(visible_lines(bbody))
            reward_max, reward_currency, has_reward = amt, curr, ok if ok
          elsif bstatus != 404
            raise "fetch bounty #{slug}: status #{bstatus}"
          end
        end

        offers = has_reward && reward_max.positive?
        # Emit whole-number rewards as integers without a trailing ".0".
        reward_max = normalize_number(reward_max) if offers
        reward_max = nil unless offers
        reward_currency = nil unless offers

        targets = scope_in.map { |a| a["target"] }
        website = derive_website(scope_in)
        country_code = Country.derive(targets, website: website)
        country_basis = "domain"
        if country_code == "GLOBAL"
          country_code = "VN"
          country_basis = "platform"
        end

        Model.program(
          id: "wh-#{slug}",
          platform: "whitehub",
          name: name,
          program_url: detail_url,
          website: website,
          country_code: country_code,
          country_basis: country_basis,
          org_type: OrgType.derive(targets, website: website),
          offers_bounties: offers,
          reward_min: nil,
          reward_max: reward_max,
          reward_currency: reward_currency,
          safe_harbor: "unknown",
          scope_in_count: scope_in.length,
          scope_out_count: scope_out.length,
          submission_state: submission_state,
          managed: true
        )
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

      def title_text(html_str)
        m = TITLE_RE.match(html_str.to_s)
        return "" unless m

        s = m[1].gsub(TAG_RE, " ")
        s = html_unescape(s)
        s.split.join(" ")
      end

      def visible_lines(html_str)
        s = html_str.to_s.gsub(SCRIPT_RE, "")
        s = s.gsub(STYLE_RE, "")
        s = s.gsub(TAG_RE, "\n")
        s = html_unescape(s)
        lines = []
        s.split("\n").each do |ln|
          ln = ln.split.join(" ")
          lines << ln unless ln.empty?
        end
        lines
      end

      def visible_text(lines)
        lines.join("\n")
      end

      def name_from_title(title)
        t = html_unescape(title.to_s.strip).split.join(" ")
        return "" if t.empty?

        idx = t.index(" | ")
        t = t[0...idx].strip if idx

        lower = t.downcase
        ["mức thưởng bug bounty ", "phạm vi kiểm thử bug bounty ", "phạm vi kiểm thử "].each do |prefix|
          if lower.start_with?(prefix)
            t = t[prefix.length..].strip
            lower = t.downcase
            break
          end
        end

        if lower.start_with?("bug bounty")
          rest = t["bug bounty".length..].strip
          rest = rest.sub(/\A[\s:\-–—]+/, "")
          t = rest.strip
          lower = t.downcase
        end

        ["’s bug bounty", "'s bug bounty"].each do |sep|
          i = lower.index(sep)
          if i && i.positive?
            t = t[0...i].strip
            lower = t.downcase
            break
          end
        end
        if (i = lower.index(" bug bounty")) && i.positive?
          t = t[0...i].strip
        end

        if (i = t.index(": ")) && i.positive?
          suffix = t[(i + 2)..].strip.downcase
          ["phạm vi", "mức thưởng", "scope", "reward", "bounty"].each do |kw|
            if suffix.include?(kw)
              t = t[0...i].strip
              break
            end
          end
        end
        t = t.strip.sub(/\A[\s:\-–—.]+/, "").sub(/[\s:\-–—.]+$/, "")
        return "" if t.empty? || t.casecmp("whitehub").zero?

        t
      end

      def closed?(lines)
        lines.any? { |ln| ln.match?(CLOSED_RE) || ln.match?(ENDED_PHRASE_RE) }
      end

      def paused?(lines)
        lines.any? { |ln| ln.match?(PAUSED_RE) || ln.match?(PAUSED_PHRASE_RE) }
      end

      def reward_from_text(text)
        best = 0.0
        currency = ""
        text.scan(AMT_CURR_RE) do |amt_s, curr|
          amt, ok = parse_amount(amt_s)
          if ok && amt > best
            best = amt
            currency = curr.upcase
          end
        end
        text.scan(CURR_AMT_RE) do |curr, amt_s|
          amt, ok = parse_amount(amt_s)
          if ok && amt > best
            best = amt
            currency = curr.upcase
          end
        end
        return [best, currency, true] if best.positive? && !currency.empty?

        [0.0, "", false]
      end

      def reward_from_bounty_text(lines)
        text = lines.join(" ")
        best = 0.0
        currency = ""
        text.scan(RANGE_RE) do |_lo, hi, curr|
          amt, ok = parse_amount(hi)
          if ok && amt > best
            best = amt
            currency = curr.upcase
          end
        end
        return [best, currency, true] if best.positive? && !currency.empty?

        reward_from_text(text)
      end

      def normalize_number(n)
        n == n.truncate ? n.to_i : n
      end

      def parse_amount(s)
        s = s.to_s.strip.gsub(",", "")
        return [0.0, false] if s.empty?
        s = s.gsub(".", "") if s.match?(THOUSAND_DOT_RE)
        begin
          n = Float(s)
        rescue ArgumentError, TypeError
          return [0.0, false]
        end
        return [0.0, false] unless n.positive?

        [n, true]
      end

      def parse_targets_table(lines)
        in_scope = []
        out_scope = []
        start = -1
        (0...(lines.length - 2)).each do |i|
          name_hdr = norm_line(lines[i]) == "name" || norm_line(lines[i]) == "tên"
          type_hdr = norm_line(lines[i + 1]) == "type" || norm_line(lines[i + 1]) == "kiểu"
          scope_hdr = norm_line(lines[i + 2]) == "scope" || norm_line(lines[i + 2]) == "phạm vi"
          if name_hdr && type_hdr && scope_hdr
            start = i + 3
            break
          end
        end
        return [in_scope, out_scope] if start.negative?

        seen_in = {}
        seen_out = {}
        i = start
        while i + 2 < lines.length
          status = norm_line(lines[i + 2])
          is_in = status == "in scope" || status == "trong phạm vi"
          is_out = status == "out of scope" || status == "ngoài phạm vi"
          unless is_in || is_out
            i += 1
            next
          end
          asset = classify_target(lines[i], lines[i + 1])
          if asset
            key = "#{asset['target']}\x00#{asset['type']}"
            if is_in && !seen_in[key]
              seen_in[key] = true
              in_scope << asset
            end
            if is_out && !seen_out[key]
              seen_out[key] = true
              out_scope << asset
            end
          end
          i += 3
        end
        [in_scope, out_scope]
      end

      def classify_target(target, type_label)
        t = target.to_s.strip.sub(/[.,;:]+\z/, "")
        return nil if t.empty?

        lower = t.downcase
        if lower.start_with?("http://") || lower.start_with?("https://")
          cleaned = clean_url(t)
          return nil if Country.raw_host_of(cleaned).empty?

          return Model.asset(cleaned, "web")
        end
        if type_label.to_s.match?(MOBILE_LABEL_RE) && looks_like_package_id?(t)
          return Model.asset(t, "mobile")
        end
        if t.match?(BARE_DOMAIN_RE)
          return Model.asset(t.downcase, "domain")
        end

        nil
      end

      def policy_scope(lines)
        in_scope = []
        out_scope = []
        lines.each_with_index do |line, i|
          kind = scope_heading_kind(line)
          next if kind.zero?

          j = i + 1
          while j < lines.length && j <= i + 30
            break if stop_heading?(lines[j])

            extract_assets_from_line(lines[j]).each do |asset|
              if kind == 2
                out_scope = append_asset(out_scope, asset)
              else
                in_scope = append_asset(in_scope, asset)
              end
            end
            j += 1
          end
        end
        [in_scope, out_scope]
      end

      def scope_heading_kind(line)
        n = trim_one_suffix(norm_line(line), ":")
        case n
        when "out of scope", "out-of-scope", "out of scope items", "ngoài phạm vi", "ngoài phạm vi chương trình"
          2
        when "scope", "in scope", "in-scope", "program scope", "program targets",
             "phạm vi", "phạm vi chương trình",
             "program policy", "chính sách chương trình"
          1
        else
          0
        end
      end

      def stop_heading?(line)
        return true unless scope_heading_kind(line).zero?

        n = trim_one_suffix(norm_line(line), ":")
        case n
        when "required policies", "qualifying vulnerabilities", "overview",
             "chính sách bắt buộc", "các lỗ hổng cần tập trung",
             "các lỗi không hợp lệ", "các lỗi hợp lệ", "phần mềm bên thứ ba",
             "nhà nghiên cứu", "tổng quan", "cách hoạt động",
             "nguyên tắc hoạt động", "đối tượng của chương trình"
          true
        else
          false
        end
      end

      def extract_assets_from_line(line)
        assets = []
        line.scan(URL_RE) do |u|
          cleaned = clean_url(u)
          next if cleaned.empty? || Country.raw_host_of(cleaned).empty?

          assets = append_asset(assets, Model.asset(cleaned, "web"))
        end
        rest = line.gsub(URL_RE, " ")

        if line.match?(MOBILE_LABEL_RE)
          rest.scan(PACKAGE_TEXT_RE) do |_m|
            tok = Regexp.last_match(0)
            next unless looks_like_package_id?(tok)

            assets = append_asset(assets, Model.asset(tok, "mobile"))
            rest = rest.split(tok).join(" ")
          end
        end

        rest.scan(DOMAIN_TEXT_RE) do |_m|
          tok = Regexp.last_match(0)
          tok = tok.to_s.strip.sub(/[.,;:]+\z/, "")
          next unless tok.match?(BARE_DOMAIN_RE)

          assets = append_asset(assets, Model.asset(tok.downcase, "domain"))
        end
        assets
      end

      def merge_assets(base, extra, other)
        base = base ? base.dup : []
        seen = {}
        base.each { |a| seen["#{a['target']}\x00#{a['type']}"] = true }
        other.each { |a| seen["#{a['target']}\x00#{a['type']}"] = true }
        extra.each do |a|
          key = "#{a['target']}\x00#{a['type']}"
          next if seen[key]

          seen[key] = true
          base << a
        end
        base
      end

      def append_asset(assets, asset)
        return assets if assets.any? { |a| a["target"] == asset["target"] && a["type"] == asset["type"] }

        assets << asset
        assets
      end

      def clean_url(u)
        u = u.to_s.strip.sub(/[.,;:]+\z/, "")
        u = u[0...-1] if u.end_with?(")") && !u.include?("(")
        u = u[0...-1] if u.end_with?("]") && !u.include?("[")
        u
      end

      def looks_like_package_id?(s)
        return false if s.count(".") < 2 || s.match?(/[ \t\/]/)

        m = PACKAGE_TEXT_RE.match(s)
        !m.nil? && m[0].length == s.length
      end

      def derive_website(scope_in)
        scope_in.each do |a|
          lower = a["target"].to_s.strip.downcase
          next unless lower.start_with?("http://") || lower.start_with?("https://")

          host = host_of(a["target"])
          return "https://#{host}" unless host.empty?
        end
        nil
      end

      def host_of(s)
        Country.host_of(s)
      end

      def norm_line(s)
        s = s.to_s.strip
        s = trim_one_suffix(s, ".")
        s.strip.downcase.split.join(" ")
      end

      def trim_one_suffix(s, suffix)
        s.end_with?(suffix) ? s[0...-suffix.length] : s
      end

      def fetch(url)
        resp = @http.get(url)
        body = resp.body.to_s.dup
        body.force_encoding("UTF-8")
        body = body.scrub unless body.valid_encoding?
        [body, resp.status]
      end
    end

    register(WhiteHub)
  end
end
