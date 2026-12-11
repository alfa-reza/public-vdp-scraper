# frozen_string_literal: true


module PublicVdpScraper
  # Normalized platform program record. Field names match the VDP Atlas
  # platform dataset schema (data/platforms/<platform>.json).
  module Model
    FIELDS = %w[
      id platform name program_url website country_code country_basis
      offers_bounties reward_min reward_max reward_currency safe_harbor
      scope_in scope_out submission_state managed last_synced
    ].freeze

    def self.program(**attrs)
      record = {}
      FIELDS.each { |f| record[f] = attrs[f.to_sym] }
      record["offers_bounties"] = !!record["offers_bounties"]
      record["managed"] = !!record["managed"]
      record["safe_harbor"] ||= "unknown"
      record["submission_state"] ||= "open"
      record["scope_in"] ||= []
      record["scope_out"] ||= []
      record["last_synced"] ||= Time.now.utc.strftime("%Y-%m-%d")
      %w[reward_min reward_max].each do |k|
        v = record[k]
        record[k] = v.to_i if v.is_a?(Float) && v == v.to_i
      end
      record
    end

    def self.asset(target, type)
      { "target" => target, "type" => type }
    end

    # Normalize an ID to lowercase slug form [a-z0-9-].
    def self.slugify(id)
      id.to_s.downcase.gsub(/[^a-z0-9]+/, "-").gsub(/\A-+|-+\z/, "")
    end
  end
end
