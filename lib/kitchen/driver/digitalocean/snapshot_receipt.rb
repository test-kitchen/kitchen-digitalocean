# frozen_string_literal: true

require "fileutils" unless defined?(FileUtils)
require "json" unless defined?(JSON)
require "tempfile" unless defined?(Tempfile)

module Kitchen
  module Driver
    class Digitalocean
      # Core does not persist publish state. Reserve the source before the
      # non-idempotent POST and keep the receipt after Kitchen destroys it.
      class SnapshotReceipt
        include SnapshotEvidence

        # @param root [String] Kitchen project root
        # @param source [SnapshotSource] verified source
        def initialize(root, source)
          @directory = File.join(root, ".kitchen", "digitalocean")
          @path = File.join(@directory, "#{source.id}.json")
          @data = { droplet_id: source.id, name: source.name, region: source.region }
        end

        # @return [Integer, nil] recorded action ID, or nil before first submission
        def resume
          return unless File.exist?(@path)

          saved = JSON.parse(File.read(@path), symbolize_names: true)
          if saved.is_a?(Hash) && saved[:ambiguous]
            raise ActionFailed, "Ambiguous snapshot inventory on a previous attempt. Inspect the Droplet before cleanup"
          end
          unless saved.is_a?(Hash) && saved.slice(*@data.keys).eql?(@data) &&
              valid_id?(saved[:action_id]) && saved[:started_at] && saved[:requested_at] &&
              (!saved.key?(:snapshot_id) || valid_id?(saved[:snapshot_id])) &&
              (!saved.key?(:ready_at) || saved.key?(:snapshot_id))
            raise ActionFailed, "Unconfirmed or conflicting snapshot request. Inspect the receipt and Droplet actions before cleanup"
          end

          @data.merge!(saved.slice(:requested_at, :action_id, :started_at, :completed_at, :snapshot_id, :created_at, :ready_at))
          saved[:action_id]
        end

        # @return [void] reserve exactly one attempt, even if the response is lost
        def reserve
          @data[:requested_at] = Time.now.utc.iso8601
          FileUtils.mkdir_p(@directory, mode: 0o700)
          File.open(@path, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
            file.write(JSON.generate(@data))
            file.fsync
          end
        end

        # @param action [DropletKit::Action] validated submission or poll response
        # @return [void] keep the same operation time across retries
        def observe_action(action)
          started = timestamp(action.started_at)
          unless started.between?(timestamp(@data[:requested_at]), Time.now) &&
              (!@data[:started_at] || started == timestamp(@data[:started_at]))
            raise ActionFailed, "Stale or changed snapshot action start time"
          end

          if action.status == "completed"
            finished = timestamp(action.completed_at)
            unless finished.between?(started, Time.now) &&
                (!@data[:completed_at] || finished == timestamp(@data[:completed_at]))
              raise ActionFailed, "Contradictory snapshot action completion time"
            end
          elsif action.completed_at || @data[:completed_at]
            raise ActionFailed, "Contradictory snapshot action status and completion time"
          end

          return if @data[:action_id] && (@data[:completed_at] || !action.completed_at)

          record(action_id: action.id, started_at: @data[:started_at] || action.started_at, completed_at: action.completed_at)
        end

        # @param ids [Array<Integer>] inventory observed after action completion
        # @return [Integer, nil] pin the first unique ID before any detail request
        def observe_inventory(ids)
          return if ids.empty?

          id = ids.first
          unless ids.size == 1 && valid_id?(id) && (!snapshot_id || snapshot_id == id)
            record(ambiguous: true)
            raise ActionFailed, "Ambiguous or changed Droplet snapshot ID"
          end

          record(snapshot_id: id) unless snapshot_id
          id
        end

        # @return [void] reject stale or replaced snapshot details
        def observe_creation(value)
          created = timestamp(value)
          unless created.between?(timestamp(@data[:started_at]), timestamp(@data[:completed_at])) &&
              (!@data[:created_at] || created == timestamp(@data[:created_at]))
            raise ActionFailed, "Unexpected snapshot creation time"
          end

          record(created_at: value) unless @data[:created_at]
        end

        # @return [Integer, nil] previously observed snapshot, if any
        def snapshot_id
          @data[:snapshot_id]
        end

        # @return [void] preserve the original publication time on retries
        def mark_ready
          record(ready_at: Time.now.utc.iso8601) unless @data[:ready_at]
        end

        private

        # @param fields [Hash] confirmed provider identifiers
        # @return [void]
        def record(**fields)
          @data.merge!(fields)
          Tempfile.create("snapshot", @directory) do |file|
            file.write(JSON.generate(@data))
            file.fsync
            file.close
            File.rename(file.path, @path)
          end
        end
      end
    end
  end
end
