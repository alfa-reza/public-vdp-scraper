# frozen_string_literal: true

require "uri"

module VdpAtlasScraper
  # Derives a program's country passively from its domains without forcing
  # weak or ambiguous matches: generic TLDs (.com, .io, .ai, etc.) and
  # vanity ccTLDs yield GLOBAL. Valid codes are constrained to the set
  # supported by vdp-atlas (data/countries.json).
  module Country
    FOLD = { "uk" => "GB", "eu" => "GLOBAL", "su" => "GLOBAL" }.freeze

    # Country codes commonly used as generic/vanity domain suffixes; they
    # carry no reliable country signal on their own and yield GLOBAL.
    VANITY_CCTLDS = %w[
      ai am as ax bz cc co cx fm gg gl gp im io la ly me mn ms mu
      nu pm re sc sh so st tk tl to tv vc vu ws
    ].freeze

    # Codes present in vdp-atlas data/countries.json (excluding GLOBAL).
    VALID_CODES = %w[
      AD AE AG AL AM AR AT AU AZ BA BB BD BE BF BG BH BJ BN BO BR BS BT BW BZ
      CA CD CG CH CI CK CL CM CN CO CR CU CV CW CY CZ DE DJ DK DO DZ EC EE EG
      ES ET FI FJ FR GB GD GE GH GM GN GR GT GY HK HN HR HU ID IE IL IN IQ IR
      IS IT JM JO JP KE KG KH KM KR KW KZ LA LB LI LK LR LS LT LU LV LY MA MC
      MD ME MG MK ML MM MN MO MT MU MV MW MX MY MZ NA NG NI NL NO NP NZ OM PA
      PE PG PH PK PL PS PT PY QA RO RS RU RW SA SB SC SD SE SG SI SK SL SN SO
      SR SS SV SY SZ TD TG TH TJ TL TN TO TR TT TW TZ UA UG US UY UZ VE VN VU
      WS YE ZA ZM ZW
    ].each_with_object({}) { |c, h| h[c] = true }.freeze

    IGNORED_HOSTS = %w[
      github.com gitlab.com bitbucket.org docs.google.com drive.google.com
      play.google.com apps.apple.com explorer.hiro.so etherscan.io
      hackerone.com bugcrowd.com intigriti.com yeswehack.com immunefi.com
      amazonaws.com cloudflare.com
    ].freeze

    IPV4_RE = /\A\d{1,3}(?:\.\d{1,3}){3}\z/
    ANDROID_PKG_RE = /\A(?:com|org|net|io|app|de|id|uk)\.[a-z0-9_]+(?:\.[a-z0-9_]+)+\z/

    # Infers country_code. When website is present and resolves to a real
    # domain, only website is evaluated (so a .com company is not overridden
    # by regional subdomains in scope). Otherwise unique domains are voted on
    # and ties or gTLD majorities return GLOBAL.
    def self.derive(domains = [], website: nil)
      w_host = host_of(website)
      return code_of_host(w_host) unless w_host.empty?

      counts = Hash.new(0)
      global_n = 0
      unique_hosts = Array(domains).map { |d| host_of(d) }.reject(&:empty?).uniq
      unique_hosts.each do |host|
        c = code_of_host(host)
        if c == "GLOBAL"
          global_n += 1
        else
          counts[c] += 1
        end
      end

      return "GLOBAL" if counts.empty?

      max_n = counts.values.max
      leaders = counts.select { |_, n| n == max_n }.keys
      return "GLOBAL" if leaders.length != 1 || max_n < global_n

      leaders.first
    end

    def self.code_of_host(host)
      return "GLOBAL" if host.empty?

      tld = host.split(".").last
      return "GLOBAL" if tld.length != 2 || VANITY_CCTLDS.include?(tld) || tld !~ /\A[a-z]+\z/

      if FOLD.key?(tld)
        folded = FOLD[tld]
        return folded == "GLOBAL" ? "GLOBAL" : (VALID_CODES[folded] ? folded : "GLOBAL")
      end

      code = tld.upcase
      VALID_CODES[code] ? code : "GLOBAL"
    end

    # Extracts a normalized hostname from a URL or domain string without
    # filtering IGNORED_HOSTS. Suitable for URL host validation.
    def self.raw_host_of(s)
      raw = s.to_s.strip.downcase
      return "" if raw.empty?

      has_scheme = raw.match?(%r{\A[a-z][a-z0-9+.-]*://})
      if has_scheme
        begin
          uri = URI.parse(raw)
        rescue URI::InvalidURIError
          return ""
        end
        return "" if uri.userinfo && !uri.userinfo.empty?

        s = uri.host.to_s.downcase.sub(/\A\*\./, "")
      else
        s = raw.sub(/\A\*\./, "")
        s = s.split("/").first.to_s.split(":").first.to_s.split("?").first.to_s
      end
      return "" if s.empty? || !s.include?(".") || s.end_with?(".")
      return "" if IPV4_RE.match?(s) || s.include?("[") || s.include?("]")
      return "" if !has_scheme && ANDROID_PKG_RE.match?(s)

      s
    end

    def self.host_of(s)
      h = raw_host_of(s)
      return "" if h.empty?
      return "" if IGNORED_HOSTS.any? { |ih| h == ih || h.end_with?(".#{ih}") }

      h
    end
  end
end
