require 'fileutils'
require_relative '../config'
require_relative 'command_runner'
require_relative 'disk_monitor'

module Core
  # Asks macOS to release space held by local Time Machine snapshots when the
  # physical deploy reserve is short. Each backup keeps a volume-wide local
  # snapshot for about a day. It also pins Docker.raw blocks that Docker has
  # since freed, even though Docker.raw is excluded from the backup itself.
  #
  # thinlocalsnapshots is Time Machine's own space-reclamation request. It
  # never touches the backup disk, and it does not need root. Failures are
  # reported and leave the deploy guard in place.
  module DiskRelief
    TMUTIL = '/usr/bin/tmutil'.freeze
    THIN_TIMEOUT = 120
    THIN_URGENCY = 3
    # Ask for a little more than the deploy reserve so one build does not
    # immediately trip the guard again.
    HEADROOM_BYTES = 5 * 1024**3
    MIN_INTERVAL = 3600
    MARKER = File.join(Config::RUNTIME_DIR, 'time_machine_thin.last_attempt')

    def self.relieve(status, macos: RUBY_PLATFORM.include?('darwin'), now: Time.now,
                     marker_path: MARKER, min_interval: MIN_INTERVAL, mount_point: '/')
      return false unless macos && status.deploy_blocked? && status.reclaimable_bytes.positive?

      if (last_attempt = last_attempt_at(marker_path)) && now - last_attempt < min_interval
        puts "Time Machine snapshot thinning last ran at #{last_attempt}; skipping."
        return false
      end

      target = Core::DiskMonitor::DEPLOY_FREE_BYTES + HEADROOM_BYTES - status.available_bytes
      target = [target, status.reclaimable_bytes].min
      return false unless target.positive?

      # Record the attempt first so a hung or failing tmutil is not retried
      # every minute by the heartbeat.
      write_marker(marker_path, now)
      puts format('Free space is below the deploy reserve; asking Time Machine to thin local snapshots ' \
                  '(target %.1f GiB).', target.fdiv(1024**3))
      _stdout, stderr, status_result = Core::CommandRunner.capture3(
        TMUTIL, 'thinlocalsnapshots', mount_point, target.to_s, THIN_URGENCY.to_s,
        timeout: THIN_TIMEOUT,
        label: 'Time Machine local snapshot thinning'
      )
      unless status_result.success?
        puts "WARNING: Time Machine snapshot thinning failed: #{stderr.to_s.strip[0, 500]}"
        return false
      end

      true
    rescue Core::CommandRunner::StartError, Core::CommandRunner::TimeoutError, SystemCallError => e
      puts "WARNING: Time Machine snapshot thinning unavailable (#{e.class})."
      false
    end

    def self.last_attempt_at(marker_path)
      return nil unless File.file?(marker_path)

      Time.at(Integer(File.read(marker_path).strip))
    rescue ArgumentError, TypeError, SystemCallError
      File.mtime(marker_path)
    end
    private_class_method :last_attempt_at

    def self.write_marker(path, now)
      FileUtils.mkdir_p(File.dirname(path))
      temporary_path = "#{path}.tmp-#{Process.pid}-#{rand(1_000_000)}"
      File.write(temporary_path, "#{now.to_i}\n", perm: 0o600)
      File.rename(temporary_path, path)
    ensure
      File.delete(temporary_path) if temporary_path && File.exist?(temporary_path)
    end
    private_class_method :write_marker
  end
end
