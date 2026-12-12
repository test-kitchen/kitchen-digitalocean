# frozen_string_literal: true

require "digest" unless defined?(Digest)
require "json" unless defined?(JSON)

module Kitchen
  module Driver
    class Digitalocean
      # Checks the local verification and the live Droplet independently.
      class SnapshotSource
        include SnapshotEvidence
        extend SnapshotEvidence

        # Distributions that identify a Linux guest unambiguously.
        LINUX = ["AlmaLinux", "Arch Linux", "CentOS", "CoreOS", "Debian", "Fedora",
                 "Fedora Atomic", "Gentoo", "openSUSE", "RancherOS", "Rocky Linux", "Ubuntu"].freeze

        # @return [String, nil] identity captured only after a successful create
        def self.identity(droplet, instance, endpoint)
          return unless valid_id?(droplet.id) && valid_id?(droplet.image&.id)

          attributes = [droplet.id, droplet.name, droplet.created_at, droplet.region&.slug,
                        droplet.image.id, droplet.public_ip, instance, endpoint]
          return if attributes.any? { |value| value.to_s.empty? }

          Digest::SHA256.hexdigest(JSON.generate(attributes))
        end

        # @return [Integer] Kitchen's Droplet ID
        attr_reader :id

        # @return [Time] creation time of the fingerprinted Droplet
        attr_reader :created_at

        # @return [String] source region
        attr_reader :region

        # @return [String] unique snapshot name for this verification
        attr_reader :name

        # @param state [Hash] state read under Core's publication lock
        # @param instance [String] Kitchen instance name
        # @param config [Hash] driver settings
        def initialize(state, instance, config)
          @id = state[:server_id]
          @identity = state[:digitalocean_source]
          @hostname = state[:hostname]
          @instance = instance
          @endpoint = config[:api_url]
          @region = config[:region]
          unless valid_id?(id) && @identity && @hostname
            raise ActionFailed, "Recreate and verify the Droplet with this driver before publishing"
          end

          verification = state[:last_action_id]
          unless state[:last_action] == "verify" && state[:last_error].nil? &&
              !state[:verification_in_progress] && !state[:publication_cleanup_pending] &&
              verification.is_a?(String) && verification.match?(/\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/) &&
              config[:sealed_verification_id] == verification
            raise ActionFailed, "Verify, seal and stop the Droplet before setting sealed_verification_id to the verification ID"
          end

          @name = "kitchen-#{id}-#{verification}"
        end

        # @param droplet [DropletKit::Droplet] current provider response
        # @return [Array<Integer>] snapshot IDs on the stopped source
        def snapshot_ids(droplet)
          unless id.eql?(droplet.id) && droplet.region&.slug == region && droplet.public_ip == @hostname &&
              self.class.identity(droplet, @instance, @endpoint) == @identity
            raise ActionFailed, "Droplet identity does not match the Kitchen source"
          end

          @created_at = timestamp(droplet.created_at)
          if created_at > Time.now
            raise ActionFailed, "Invalid Droplet creation time"
          end
          unless droplet.status == "off" && LINUX.include?(droplet.image.distribution) && droplet.volume_ids == []
            raise ActionFailed, "Publishing requires a stopped Linux Droplet without attached volumes"
          end
          unless droplet.snapshot_ids.is_a?(Array)
            raise ActionFailed, "Cannot verify the Droplet snapshot inventory"
          end

          droplet.snapshot_ids
        end
      end
    end
  end
end
