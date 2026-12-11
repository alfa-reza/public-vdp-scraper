# frozen_string_literal: true

module PublicVdpScraper
  # Derives a program's country passively from its domains: the dominant
  # country-code TLD among the website and in-scope domains. Generic TLDs
  # yield GLOBAL. The derivation is marked country_basis "domain" in the
  # output; it is an inference, not a verification.
  module Country
    FOLD = { "uk" => "GB", "eu" => "GLOBAL", "su" => "GLOBAL" }.freeze

    # Country codes marketed and used as generic domain suffixes; they
    # carry no reliable country signal and are ignored.
    GENERIC = %w[ai am cc co fm gg io ly me sh to tv ws].freeze

    def self.derive(domains)
      counts = Hash.new(0)
      domains.each do |d|
        host = host_of(d)
        next if host.empty?

        tld = host.split(".").last
        next if tld.length != 2 || GENERIC.include?(tld) || tld !~ /\A[a-z]+\z/

        code = tld.upcase
        if FOLD.key?(tld)
          next if FOLD[tld] == "GLOBAL"

          code = FOLD[tld]
        end
        counts[code] += 1
      end
      best = "GLOBAL"
      best_n = 0
      counts.each do |code, n|
        if n > best_n || (n == best_n && code < best)
          best = code
          best_n = n
        end
      end
      best
    end

    def self.host_of(s)
      s = s.to_s.strip.downcase.sub(/\A\*\./, "")
      s = s.sub(%r{\A[a-z][a-z0-9+.-]*://}, "")
      s = s.split("/").first.to_s.split(":").first.to_s.split("?").first.to_s
      return "" unless s.include?(".") && !s.end_with?(".")

      s
    end
  end
end
