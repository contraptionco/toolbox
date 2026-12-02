require_relative 'test_helper'
require_relative '../lib/service_manager'

class ServiceManagerTest < Minitest::Test
  def test_retired_location_cleanup_failure_is_reported_without_blocking_application_checks
    failures = nil
    capture_output do
      Core::RetiredManualLocation.stub(:remove, -> { raise 'cleanup unavailable' }) do
        failures = Core::ServiceManager.retire_manual_location
      end
    end
    assert_equal ['retired-manual-location'], failures.map { |failure| failure[:component] }
  end

  def test_dashboard_failure_is_reported_without_raising_before_other_services
    failures = nil
    capture_output do
      Core::DashboardService.stub(:ensure_running, -> { raise 'dashboard unavailable' }) do
        failures = Core::ServiceManager.start_dashboard
      end
    end
    assert_equal ['dashboard'], failures.map { |failure| failure[:component] }
  end

  def test_git_service_failures_do_not_block_later_services
    original = Config::GIT_SERVICES.dup
    Config::GIT_SERVICES.replace([{ name: 'first' }, { name: 'second' }])
    calls = []
    updater = lambda do |service, deploys_allowed:|
      assert deploys_allowed
      calls << service[:name]
      raise 'first failed' if service[:name] == 'first'
    end

    failures = nil
    capture_output do
      Core::GitService.stub(:update_git_service, updater) do
        failures = Core::ServiceManager.start_git_services
      end
    end

    assert_equal %w[first second], calls
    assert_equal ['git:first'], failures.map { |failure| failure[:component] }
  ensure
    Config::GIT_SERVICES.replace(original) if original
  end

  def test_failures_suppress_uptime_and_scripts_run_before_git_deploys
    events = []
    script_failure = { component: 'script:postgres_backup', error: StandardError.new('backup failed') }
    git_failure = { component: 'git:postcard', error: StandardError.new('deploy failed') }
    disk_status = Core::DiskMonitor::Status.new(percent_used: 50, level: :ok)

    error = capture_output do
      Core::ServiceManager.stub(:retire_manual_location, []) do
        Core::ServiceManager.stub(:start_dashboard, []) do
          Core::ServiceManager.stub(:ensure_prerequisites, -> { events << :prerequisites }) do
            Core::ServiceManager.stub(:handle_tunnel, ->(_changed) { events << :tunnel }) do
              Core::ServiceManager.stub(:start_system_services, -> { events << :system }) do
                Core::ServiceManager.stub(:start_docker_services, -> { events << :docker }) do
                  Core::ServiceManager.stub(:prune_docker_cache, -> { events << :prune; [] }) do
                    Core::ServiceManager.stub(:run_scripts, -> { events << :scripts; [script_failure] }) do
                      Core::ServiceManager.stub(:start_git_services, ->(deploys_allowed:) { events << [:git, deploys_allowed]; [git_failure] }) do
                        Core::ServiceManager.stub(:configured_healthcheck_failures, []) do
                          Core::ServiceManager.stub(:report_uptime, -> { events << :uptime; true }) do
                            Core::DiskMonitor.stub(:check, disk_status) do
                              assert_raises(Core::ServiceManager::RunFailed) do
                                Core::ServiceManager.start_all
                              end
                            end
                          end
                        end
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end
    end

    assert_operator events.index(:prune), :<, events.index(:docker)
    assert_operator events.index(:scripts), :<, events.index([:git, true])
    refute_includes events, :uptime
    assert error
  end

  def test_low_free_space_pauses_releases_but_keeps_services_and_backups_running
    events = []
    paused = Core::DiskMonitor::Status.new(percent_used: 94, level: :warning, available_bytes: 8 * 1024**3,
                                           effective_available_bytes: 8 * 1024**3, deploy_reserve_exhausted: true)
    error = nil
    capture_output do
      error = run_start_all(events, paused)
    end

    assert_includes events, :docker
    assert_includes events, :scripts
    assert_includes events, [:git, false]
    refute_includes events, :uptime
    assert_includes error.message, 'disk'
  end

  def test_preflight_rechecks_after_time_machine_thinning
    low = Core::DiskMonitor::Status.new(percent_used: 99, level: :critical, available_bytes: 4 * 1024**3,
                                        effective_available_bytes: 100 * 1024**3, deploy_reserve_exhausted: true)
    relieved = Core::DiskMonitor::Status.new(percent_used: 90, level: :ok, available_bytes: 20 * 1024**3,
                                             effective_available_bytes: 100 * 1024**3, deploy_reserve_exhausted: false)
    statuses = [low, relieved]
    result = nil
    capture_output do
      Core::DiskMonitor.stub(:check, -> { statuses.shift }) do
        Core::DiskRelief.stub(:relieve, ->(status) { assert_same low, status; true }) do
          result = Core::ServiceManager.preflight_disk!
        end
      end
    end
    assert_same relieved, result
  end

  def test_preflight_does_not_recheck_when_thinning_did_nothing
    low = Core::DiskMonitor::Status.new(percent_used: 99, level: :critical, available_bytes: 4 * 1024**3,
                                        effective_available_bytes: 4 * 1024**3, deploy_reserve_exhausted: true)
    checks = 0
    capture_output do
      Core::DiskMonitor.stub(:check, -> { checks += 1; low }) do
        Core::DiskRelief.stub(:relieve, false) do
          assert_raises(Core::ServiceManager::RunFailed) { Core::ServiceManager.preflight_disk! }
        end
      end
    end
    assert_equal 1, checks
  end

  def test_retention_and_age_prune_failures_are_reported_separately
    failures = nil
    capture_output do
      Core::DockerService.stub(:prune_release_images, -> { raise 'record unreadable' }) do
        Core::DockerService.stub(:prune_old_cache, -> { raise 'daemon down' }) do
          failures = Core::ServiceManager.prune_docker_cache
        end
      end
    end
    assert_equal %w[docker:retention docker:prune], failures.map { |failure| failure[:component] }
  end

  def test_unhealthy_configured_container_is_a_failure
    failures = nil

    capture_output do
      Core::DockerService.stub(:wait_for_healthy, 'unhealthy') do
        failures = Core::ServiceManager.configured_healthcheck_failures
      end
    end

    assert_includes failures.map { |failure| failure[:component] }, 'health:postcard'
  end

  def run_start_all(events, disk_status)
    Core::ServiceManager.stub(:retire_manual_location, []) do
      Core::ServiceManager.stub(:start_dashboard, []) do
        Core::ServiceManager.stub(:ensure_prerequisites, -> { events << :prerequisites }) do
          Core::ServiceManager.stub(:handle_tunnel, ->(_changed) { events << :tunnel }) do
            Core::ServiceManager.stub(:start_system_services, -> { events << :system }) do
              Core::ServiceManager.stub(:start_docker_services, -> { events << :docker }) do
                Core::ServiceManager.stub(:prune_docker_cache, -> { events << :prune; [] }) do
                  Core::ServiceManager.stub(:run_scripts, -> { events << :scripts; [] }) do
                    Core::ServiceManager.stub(:start_git_services, ->(deploys_allowed:) { events << [:git, deploys_allowed]; [] }) do
                      Core::ServiceManager.stub(:configured_healthcheck_failures, []) do
                        Core::ServiceManager.stub(:report_uptime, -> { events << :uptime; true }) do
                          Core::DiskRelief.stub(:relieve, false) do
                            Core::DiskMonitor.stub(:check, disk_status) do
                              assert_raises(Core::ServiceManager::RunFailed) { Core::ServiceManager.start_all }
                            end
                          end
                        end
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end
    end
  end

  def test_critical_preflight_stops_before_write_heavy_work
    critical = Core::DiskMonitor::Status.new(percent_used: 95, level: :critical)
    prerequisites_started = false

    capture_output do
      Core::DiskMonitor.stub(:check, critical) do
        Core::ServiceManager.stub(:ensure_prerequisites, -> { prerequisites_started = true }) do
          assert_raises(Core::ServiceManager::RunFailed) do
            Core::ServiceManager.start_all
          end
        end
      end
    end

    refute prerequisites_started
  end
end
