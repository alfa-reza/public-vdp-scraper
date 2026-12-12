# frozen_string_literal: true

module VdpAtlasScraper
  # Normalized compact platform program record matching VDP Atlas
  # schema/platforms.schema.json (data/platforms/<platform>.json).
  module Model
    FIELDS = %w[
      id platform name program_url website country_code country_basis org_type
      offers_bounties reward_min reward_max reward_currency safe_harbor
      scope_in_count scope_out_count submission_state managed
    ].freeze

    OPTIONAL_FIELDS = %w[policy_url disclosure_url contact_email].freeze

    def self.program(preserve_nil: false, **attrs)
      record = {}
      FIELDS.each { |f| record[f] = attrs[f.to_sym] }
      OPTIONAL_FIELDS.each do |f|
        val = attrs[f.to_sym]
        record[f] = val unless val.nil?
      end

      record["managed"] = !!record["managed"]
      record["org_type"] ||= "unknown"
      record["safe_harbor"] ||= "unknown"

      if preserve_nil
        record["offers_bounties"] = !!record["offers_bounties"] unless record["offers_bounties"].nil?
        record["scope_in_count"] = record["scope_in_count"].to_i unless record["scope_in_count"].nil?
        record["scope_out_count"] = record["scope_out_count"].to_i unless record["scope_out_count"].nil?
      else
        record["offers_bounties"] = !!record["offers_bounties"]
        record["submission_state"] ||= "open"
        record["scope_in_count"] = (record["scope_in_count"] || 0).to_i
        record["scope_out_count"] = (record["scope_out_count"] || 0).to_i
      end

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
