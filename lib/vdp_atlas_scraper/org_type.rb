# frozen_string_literal: true

module VdpAtlasScraper
  # Classifies a program's organisation type passively from domain suffixes
  # (e.g. .gov/.go.<cc> -> "government", .edu/.ac.<cc> -> "education",
  # otherwise "unknown").
  module OrgType
    GOV_RE = /
      (?:^|\.)(?:gov|mil)\z|
      (?:^|\.)(?:gov|go|gouv|gob|govt|gv|gub|mil|fed|state)\.[a-z]{2}\z|
      (?:^|\.)(?:admin\.ch|gc\.ca|lg\.jp|kommune\.no)\z
    /x
    EDU_RE = /(?:^|\.)edu\z|(?:^|\.)(?:edu|ac|ed|sch)\.[a-z]{2}\z/

    # Infers org_type. Prioritizes website when present; otherwise evaluates
    # unique scope hosts and requires a strict non-tied majority.
    def self.derive(domains = [], website: nil)
      w_host = Country.host_of(website)
      return type_of_host(w_host) unless w_host.empty?

      hosts = Array(domains).map { |d| Country.host_of(d) }.reject(&:empty?).uniq
      return "unknown" if hosts.empty?

      counts = Hash.new(0)
      hosts.each { |h| counts[type_of_host(h)] += 1 }
      gov_n = counts["government"]
      edu_n = counts["education"]

      return "government" if gov_n.positive? && gov_n > edu_n && gov_n >= hosts.length / 2.0
      return "education" if edu_n.positive? && edu_n > gov_n && edu_n >= hosts.length / 2.0

      "unknown"
    end

    def self.type_of_host(host)
      return "unknown" if host.empty?
      return "government" if GOV_RE.match?(host)
      return "education" if EDU_RE.match?(host)

      "unknown"
    end
  end
end
