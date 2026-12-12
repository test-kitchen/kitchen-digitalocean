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
          unless saved.is_a?(Hash) && saved.slice(*@data.keys) == @data &&
              saved[:action_id].is_a?(Integer) && saved[:action_id] > 0 &&
              (!saved.key?(:snapshot_id) || (saved[:snapshot_id].is_a?(Integer) && saved[:snapshot_id] > 0)) &&
              (!saved.key?(:ready_at) || saved.key?(:snapshot_id))
            raise ActionFailed, "Unconfirmed or conflicting snapshot request. Inspect the receipt and Droplet actions before cleanup"
          end

          @data.merge!(saved.slice(:action_id, :snapshot_id, :ready_at))
          saved[:action_id]
        end

        # @return [void] reserve exactly one attempt, even if the response is lost
        def reserve
          FileUtils.mkdir_p(@directory, mode: 0o700)
          File.open(@path, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
            file.write(JSON.generate(@data))
            file.fsync
          end
        end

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

        # @return [Integer, nil] previously observed snapshot, if any
        def snapshot_id
          @data[:snapshot_id]
        end

        # @return [void] preserve the original publication time on retries
        def mark_ready
          record(ready_at: Time.now.utc.iso8601) unless @data[:ready_at]
        end
      end
    end
  end
end
