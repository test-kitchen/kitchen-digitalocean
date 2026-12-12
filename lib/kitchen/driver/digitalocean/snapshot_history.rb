# frozen_string_literal: true

module Kitchen
  module Driver
    class Digitalocean
      # Rebuild and restore can replace the disk without changing the
      # Droplet's ID, IP or base image. Require a complete history from create.
      class SnapshotHistory
        include SnapshotEvidence

        # Maximum page size for the Droplet actions endpoint.
        PAGE_SIZE = 200

        # @param client [DropletKit::Client] configured driver client
        # @param source [SnapshotSource] verified source
        def initialize(client, source)
          @connection = client.connection
          @source = source
        end

        # @param snapshot [DropletKit::Action, nil] completed publication, if any
        # @return [void]
        def check!(snapshot = nil)
          actions = all_actions
          unless actions.map { |action| action["id"] }.uniq.size == actions.size &&
              actions.all? { |action| valid_action?(action) } &&
              actions.one? { |action| action["type"] == "create" }
            raise ActionFailed, "Cannot verify Droplet action history from creation"
          end

          captures = actions.select { |action| action["type"] == "snapshot" }
          return if snapshot.nil? && captures.empty?

          if snapshot && captures.size == 1 && same_capture?(captures.first, snapshot)
            creation = actions.find { |action| action["type"] == "create" }
            return if timestamp(creation["completed_at"]) <= timestamp(snapshot.started_at)
          end

          raise ActionFailed, "Conflicting snapshot in Droplet action history"
        end

        private

        # Read explicit pages on the SDK connection. Older SDKs coerce meta.total
        # and cannot reliably enumerate multiple pages on current Ruby.
        # @return [Array<Hash>] complete inventory with consistent page counts
        def all_actions
          actions = []
          total = nil
          page = 1
          loop do
            response = @connection.get("/v2/droplets/#{@source.id}/actions", page: page, per_page: PAGE_SIZE)
            raise ActionFailed, "Cannot read Droplet action history" unless response.status == 200

            body = JSON.parse(response.body)
            total ||= body.dig("meta", "total")
            rows = body["actions"]
            unless valid_id?(total) && total.eql?(body.dig("meta", "total")) && rows.is_a?(Array) &&
                rows.size == [PAGE_SIZE, total - actions.size].min
              raise ActionFailed, "Incomplete Droplet action history"
            end

            actions.concat(rows)
            return actions if actions.size == total

            page += 1
          end
        end

        # @return [Boolean] only known actions on this source are accepted
        def valid_action?(action)
          finished = timestamp(action["completed_at"])
          valid_id?(action["id"]) && @source.id.eql?(action["resource_id"]) &&
            action["resource_type"] == "droplet" && action["status"] == "completed" &&
            %w{create shutdown power_off snapshot}.include?(action["type"]) &&
            matching_region?(@source.region, action["region_slug"], action.dig("region", "slug")) &&
            finished >= @source.created_at && finished.between?(timestamp(action["started_at"]), Time.now)
        end

        # @return [Boolean] exact completed action observed by the individual GET
        def same_capture?(capture, snapshot)
          capture["id"] == snapshot.id && timestamp(snapshot.started_at) >= @source.created_at &&
            timestamp(capture["started_at"]) == timestamp(snapshot.started_at) &&
            timestamp(capture["completed_at"]) == timestamp(snapshot.completed_at)
        end
      end
    end
  end
end
