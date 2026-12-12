# frozen_string_literal: true

require_relative "snapshot_evidence"
require_relative "snapshot_history"
require_relative "snapshot_source"
require_relative "snapshot_receipt"

module Kitchen
  module Driver
    class Digitalocean
      # One private, regional snapshot from one stopped Droplet.
      class SnapshotPublisher
        include SnapshotEvidence

        # @param client [DropletKit::Client] the driver's configured client
        # @param source [SnapshotSource] verified source
        # @param root [String] Kitchen project root
        # @param wait [Method] driver's polling helper
        def initialize(client, source, root, wait)
          @client = client
          @source = source
          @history = SnapshotHistory.new(client, source)
          @receipt = SnapshotReceipt.new(root, source)
          @wait = wait
        end

        # @yield [String] audit messages containing only validated identifiers
        # @return [Integer] private image ID
        def publish
          action_id = @receipt.resume || submit
          yield "DigitalOcean snapshot action #{action_id} for Droplet #{@source.id}"
          action = nil
          @wait.call("snapshot action #{action_id}") do
            action = @client.droplet_actions.find(droplet_id: @source.id, id: action_id)
            validate_action(action, action_id)
            action.status == "completed"
          end

          @wait.call("private image for Droplet #{@source.id}") { image_ready? }
          @history.check!(action)
          id = @receipt.snapshot_id
          @receipt.mark_ready
          yield "Published private DigitalOcean snapshot #{id} in #{@source.region} (image: #{id})"
          id
        rescue ActionFailed
          raise
        rescue ::StandardError
          # SDK and JSON errors can include response bodies or request headers.
          raise ActionFailed, "DigitalOcean publication failed for Droplet #{@source.id}. " \
            "Check the local receipt and provider actions before cleanup", cause: nil
        end

        private

        # @return [Integer] action ID recorded before polling
        def submit
          droplet = @client.droplets.find(id: @source.id)
          unless @source.snapshot_ids(droplet).empty? && droplet.locked == false
            raise ActionFailed, "Use an unlocked Droplet with no previous snapshots"
          end

          @history.check!
          @receipt.reserve
          action = @client.droplet_actions.snapshot(droplet_id: @source.id, name: @source.name)
          validate_action(action, action.id)
          action.id
        end

        # @param action [DropletKit::Action] provider action
        # @param id [Integer] expected action ID
        # @return [void]
        def validate_action(action, id)
          unless valid_id?(id) && id.eql?(action.id) && action.type == "snapshot" &&
              action.resource_type == "droplet" && @source.id.eql?(action.resource_id) &&
              matching_region?(@source.region, action.region_slug, action.region&.slug)
            raise ActionFailed, "Unexpected DigitalOcean snapshot action"
          end
          unless %w{in-progress completed}.include?(action.status)
            raise ActionFailed, "DigitalOcean snapshot action #{id} failed or returned an unknown status"
          end

          @receipt.observe_action(action)
        end

        # @return [Boolean] the one new snapshot is private and available
        def image_ready?
          droplet = @client.droplets.find(id: @source.id)
          id = @receipt.observe_inventory(@source.snapshot_ids(droplet))
          id && droplet.locked == false && regional_snapshot?(id) && private_image_available?(id)
        end

        # @return [Boolean] snapshot provenance and availability in the source region
        def regional_snapshot?(id)
          snapshot = find_snapshot(id)
          return false unless snapshot

          unless snapshot.id.to_s == id.to_s && snapshot.resource_type == "droplet" &&
              snapshot.resource_id.to_s == @source.id.to_s && snapshot.name == @source.name
            raise ActionFailed, "Snapshot does not match the requested Droplet and name"
          end

          @receipt.observe_creation(snapshot.created_at)
          snapshot.regions.is_a?(Array) && snapshot.regions.include?(@source.region)
        end

        # @param id [Integer] snapshot ID listed on the Droplet
        # @return [DropletKit::Snapshot, nil] snapshot once visible
        def find_snapshot(id)
          @client.snapshots.find(id: id)
        rescue DropletKit::Error => e
          raise unless e.message.start_with?("404")

          nil
        end

        # DropletKit's Image mapping drops status. Read it on the same connection.
        # @param id [Integer] snapshot ID confirmed against the source
        # @return [Boolean] readiness in the source region
        def private_image_available?(id)
          response = @client.connection.get("/v2/images/#{id}")
          return false if response.status == 404

          raise ActionFailed, "Cannot read DigitalOcean image #{id}" unless response.status == 200

          image = JSON.parse(response.body).fetch("image")
          unless id.eql?(image["id"]) && image["name"] == @source.name &&
              image["type"] == "snapshot" && image["public"] == false
            raise ActionFailed, "Image #{id} is not the expected private snapshot"
          end

          @receipt.observe_creation(image["created_at"]) if image.key?("created_at")
          case image["status"]
          when "available"
            image["regions"].is_a?(Array) && image["regions"].include?(@source.region)
          when "NEW", "pending"
            false
          else
            raise ActionFailed, "Image #{id} has a failed or unknown status"
          end
        end
      end
    end
  end
end
