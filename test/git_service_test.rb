require 'tmpdir'
require_relative 'test_helper'
require_relative '../lib/git_service'

class GitServiceTest < Minitest::Test
  FakeStatus = Struct.new(:success?)
  ReleaseResponse = Struct.new(:body)
  IMAGE_ID = "sha256:#{'a' * 64}"

  class FakeHttp
    attr_accessor :use_ssl, :open_timeout, :read_timeout, :write_timeout

    def request(_request)
      ReleaseResponse.new('{"tag_name":"v1.2.3"}')
    end
  end

  def test_postcard_is_pinned_and_has_a_healthcheck
    postcard = Config::GIT_SERVICES.find { |service| service[:name] == 'postcard' }

    assert_equal 'main', postcard[:branch]
    assert_includes postcard.dig(:container_config, :healthcheck, :test), '/.postcard'
  end

  def test_manual_dashboard_container_names_match_explicit_compose_names
    manual = Config::GIT_SERVICES.find { |service| service[:name] == 'manual' }

    assert manual[:use_compose]
    assert_equal manual.dig(:compose_override, :services, :app, :container_name), manual.dig(:dashboard, :container_name)
    assert_equal [manual.dig(:compose_override, :services, :migrate, :container_name)], manual.dig(:dashboard, :one_shot_containers)
    refute_nil manual.dig(:dashboard, :container_name)
  end

  def test_camera_bridge_stays_off_until_its_marker_exists
    service = Marshal.load(Marshal.dump(Config::GIT_SERVICES.find { |entry| entry[:name] == 'uniease-homekit' }))
    assert_equal 'main', service[:branch]
    refute service[:env_file_path].start_with?("#{service[:local_path]}/")

    Dir.mktmpdir do |directory|
      repo = File.join(directory, 'repo')
      FileUtils.mkdir_p(repo)
      File.binwrite(File.join(repo, 'compose.yaml'), "services: {}\n")
      marker = File.join(directory, 'enabled.json')
      login = File.join(directory, 'login.csv')
      service.merge!(local_path: repo, enabled_if: marker, env_file_path: login,
                     deployment_marker_path: File.join(directory, 'bridge.head'))
      prepared = 0
      builds = []
      compose_calls = []
      lookups = []
      row = 'fixture@example.invalid,"not,a ""real"" password"'
      runner = ->(*_arguments, **_options) { ["container-id\n", '', FakeStatus.new(true)] }

      capture_output do
        Core::OnePassword.stub(:get_item, ->(item, field) { lookups << [item, field]; row.dup }) do
          Core::GitService.stub(:prepare_release, ->(_config) { prepared += 1; { head: 'head', cloned: false } }) do
            Core::GitService.stub(:with_release_snapshot, ->(path, _head, &block) { block.call(path) }) do
              Core::GitService.stub(:run_build_command, ->(_path, command, **_options) { builds << command }) do
                Core::GitService.stub(:run_command, runner) do
                  Core::GitService.stub(:docker_compose_up, ->(_path, force_recreate:) { compose_calls << force_recreate }) do
                    assert_equal true, Core::GitService.update_git_service(service)
                    assert_equal [0, [], [], []], [prepared, builds, compose_calls, lookups]
                    refute File.exist?(login)

                    File.write(marker, '{}')
                    2.times { Core::GitService.update_git_service(service) }
                  end
                end
              end
            end
          end
        end
      end

      # The second heartbeat finds the same release and login, so it starts nothing.
      assert_equal [service[:build_cmd]], builds
      assert_equal [true], compose_calls
      assert_equal [['UniEase', 'username,password']], lookups.uniq
      assert_equal row, File.binread(login)
      assert_equal 0o600, File.stat(login).mode & 0o777
    end
  end

  def test_stopped_git_service_container_is_removed_before_start
    events = []
    service = {
      name: 'fixture',
      repo_url: 'https://example.com/fixture.git',
      local_path: nil,
      branch: 'main',
      auto_update: true,
      container_config: { image_name: 'fixture' }
    }

    Dir.mktmpdir do |directory|
      service[:local_path] = directory
      service[:deployment_marker_path] = File.join(directory, 'marker')
      capture_output do
        Core::GitService.stub(:prepare_release, { head: 'head', cloned: false }) do
          Core::GitService.stub(:with_release_snapshot, ->(path, _head, &block) { block.call(path) }) do
            Core::GitService.stub(:build_docker_image, IMAGE_ID) do
              Core::GitService.stub(:image_exists?, true) do
                Core::DockerService.stub(:container_running?, false) do
                  Core::DockerService.stub(:stop_container, ->(name) { events << [:stop, name] }) do
                    Core::DockerService.stub(:start_container, ->(config) { events << [:start, config[:name]] }) do
                      Core::GitService.update_git_service(service)
                    end
                  end
                end
              end
            end
          end
        end
      end
    end

    assert_equal [[:stop, 'fixture'], [:start, 'fixture']], events
  end

  def test_paused_deploys_leave_a_running_container_on_its_current_release
    Dir.mktmpdir do |directory|
      service = { name: 'fixture', local_path: directory, container_config: { image_name: 'fixture' } }
      result = nil
      output, = capture_output do
        Core::GitService.stub(:prepare_release, ->(_service) { flunk 'release preparation must not run' }) do
          Core::DockerService.stub(:container_running?, true) do
            result = Core::GitService.update_git_service(service, deploys_allowed: false)
          end
        end
      end
      assert_equal :paused, result
      assert_includes output, 'leaving fixture on its current release'
    end
  end

  def test_paused_deploys_still_recover_a_stopped_container
    Dir.mktmpdir do |directory|
      service = { name: 'fixture', local_path: directory, container_config: { image_name: 'fixture' } }
      output, = capture_output do
        Core::GitService.stub(:prepare_release, ->(_service) { raise 'entered recovery' }) do
          Core::DockerService.stub(:container_running?, false) do
            error = assert_raises(RuntimeError) { Core::GitService.update_git_service(service, deploys_allowed: false) }
            assert_equal 'entered recovery', error.message
          end
        end
      end
      assert_includes output, 'recovering it'
    end
  end

  def test_paused_deploys_recover_compose_services_only_when_down
    Dir.mktmpdir do |directory|
      service = { name: 'wiki', local_path: directory, use_compose: true }
      [["container-id\n", :paused], ["\n", :recovered]].each do |stdout, expected|
        result = nil
        capture_output do
          Core::GitService.stub(:run_command, ->(*_arguments, **_options) { [stdout, '', FakeStatus.new(true)] }) do
            Core::GitService.stub(:prepare_release, ->(_service) { throw :recovered, :recovered }) do
              result = catch(:recovered) { Core::GitService.update_git_service(service, deploys_allowed: false) }
            end
          end
        end
        assert_equal expected, result
      end
    end
  end

  def test_paused_deploys_use_readiness_for_supervised_compose_services
    Dir.mktmpdir do |directory|
      service = { name: 'bully', local_path: directory, use_compose: true, compose_file: File.join(directory, 'compose.json'),
                  compose_readiness_services: %w[app proxy] }
      [[true, :paused], [false, :recovered]].each do |healthy, expected|
        result = nil
        capture_output do
          Core::GitService.stub(:compose_recovery_required?, ->(_path, _file, services) { assert_equal %w[app proxy], services; !healthy }) do
            Core::GitService.stub(:prepare_release, ->(_service) { throw :recovered, :recovered }) do
              result = catch(:recovered) { Core::GitService.update_git_service(service, deploys_allowed: false) }
            end
          end
        end
        assert_equal expected, result
      end
    end
  end

  def test_docker_build_never_receives_runtime_secrets_as_build_args
    command = nil
    runner = lambda do |*arguments, **_options|
      command = arguments
      File.write(arguments.fetch(arguments.index('--iidfile') + 1), IMAGE_ID)
      ['', '', FakeStatus.new(true)]
    end

    Dir.mktmpdir do |directory|
      Core::CommandRunner.stub(:capture3, runner) do
        Core::GitService.build_docker_image(directory, 'postcard')
      end
    end

    assert_equal ['docker', 'build'], command.take(2)
    assert_equal ['-t', 'postcard', '.'], command.last(3)
    assert_includes command, '--iidfile'
    refute_includes command.join(' '), 'SECRET'
    refute_includes command, '--build-arg'
  end

  def test_single_container_env_is_external_private_and_legacy_copy_is_removed
    Dir.mktmpdir do |directory|
      repo = File.join(directory, 'repo')
      runtime_env = File.join(directory, 'runtime', 'postcard.env')
      FileUtils.mkdir_p(repo)
      File.binwrite(File.join(repo, '.env'), 'LEGACY=secret')
      service = {
        name: 'postcard',
        repo_url: 'https://example.com/postcard.git',
        local_path: repo,
        branch: 'main',
        auto_update: true,
        env_config: 'SECRET=runtime-only',
        deployment_marker_path: File.join(directory, 'postcard.head'),
        container_config: { image_name: 'postcard' }
      }
      started_config = nil

      capture_output do
        Core::GitService.stub(:prepare_release, { head: 'head', cloned: false }) do
          Core::GitService.stub(:with_release_snapshot, ->(path, _head, &block) { block.call(path) }) do
            Core::GitService.stub(:runtime_env_path, runtime_env) do
              Core::GitService.stub(:build_docker_image, IMAGE_ID) do
                Core::GitService.stub(:image_exists?, true) do
                  Core::DockerService.stub(:container_running?, false) do
                    Core::DockerService.stub(:stop_container, true) do
                      Core::DockerService.stub(:start_container, ->(config) { started_config = config }) do
                        Core::GitService.update_git_service(service)
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end

      assert_equal runtime_env, started_config[:env_file]
      refute runtime_env.start_with?("#{repo}/")
      assert_equal 0o600, File.stat(runtime_env).mode & 0o777
      refute File.exist?(File.join(repo, '.env'))
      assert_equal 'SECRET=runtime-only', File.binread(runtime_env)
    end
  end

  def test_failed_deployment_retries_same_head_until_marker_is_written
    Dir.mktmpdir do |directory|
      repo = File.join(directory, 'repo')
      FileUtils.mkdir_p(repo)
      service = {
        name: 'fixture',
        repo_url: 'https://example.com/fixture.git',
        local_path: repo,
        branch: 'main',
        auto_update: true,
        build_cmd: 'build',
        deployment_marker_path: File.join(directory, 'fixture.head')
      }
      attempts = 0
      builder = lambda do |_path, _command|
        attempts += 1
        raise 'build failed' if attempts == 1
      end

      Core::GitService.stub(:prepare_release, { head: 'head', cloned: false }) do
        Core::GitService.stub(:with_release_snapshot, ->(path, _head, &block) { block.call(path) }) do
          Core::GitService.stub(:run_build_command, builder) do
            assert_raises(RuntimeError) { Core::GitService.update_git_service(service) }
            refute File.exist?(service[:deployment_marker_path])
            Core::GitService.update_git_service(service)
            assert File.exist?(service[:deployment_marker_path])
            Core::GitService.update_git_service(service)
          end
        end
      end

      assert_equal 2, attempts
    end
  end

  def test_unhealthy_container_does_not_mark_deployment_successful
    Dir.mktmpdir do |directory|
      repo = File.join(directory, 'repo')
      FileUtils.mkdir_p(repo)
      marker = File.join(directory, 'postcard.head')
      service = {
        name: 'postcard',
        repo_url: 'https://example.com/postcard.git',
        local_path: repo,
        branch: 'main',
        auto_update: true,
        deployment_marker_path: marker,
        container_config: {
          image_name: 'postcard',
          healthcheck: { test: 'curl http://127.0.0.1:3000/.postcard' }
        }
      }

      capture_output do
        Core::GitService.stub(:prepare_release, { head: 'head', cloned: false }) do
          Core::GitService.stub(:with_release_snapshot, ->(path, _head, &block) { block.call(path) }) do
            Core::GitService.stub(:build_docker_image, IMAGE_ID) do
              Core::GitService.stub(:image_exists?, true) do
                Core::DockerService.stub(:container_running?, false) do
                  Core::DockerService.stub(:stop_container, true) do
                    Core::DockerService.stub(:start_container, true) do
                      Core::DockerService.stub(:wait_for_healthy, 'unhealthy') do
                        error = assert_raises(RuntimeError) do
                          Core::GitService.update_git_service(service)
                        end
                        assert_includes error.message, 'failed readiness'
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end

      refute File.exist?(marker)
    end
  end

  def test_compose_yml_override_change_forces_recreation
    Dir.mktmpdir do |directory|
      repo = File.join(directory, 'repo')
      FileUtils.mkdir_p(File.join(repo, '.git'))
      File.binwrite(File.join(repo, 'compose.yml'), "services: {}\n")
      service = {
        name: 'plausible',
        repo_url: 'https://example.com/plausible.git',
        local_path: repo,
        branch: 'main',
        auto_update: false,
        deployment_marker_path: File.join(directory, 'plausible.head'),
        compose_override: { services: { plausible: { logging: { driver: 'local' } } } }
      }
      compose_calls = []
      status_runner = ->(*_arguments, **_options) { ["container-id\n", '', FakeStatus.new(true)] }

      capture_output do
        Core::GitService.stub(:prepare_release, { head: 'head', cloned: false }) do
          Core::GitService.stub(:run_command, status_runner) do
            Core::GitService.stub(:docker_compose_up, ->(path, force_recreate:) { compose_calls << [path, force_recreate] }) do
              Core::GitService.update_git_service(service)
              Core::GitService.update_git_service(service)
            end
          end
        end
      end

      assert_equal File.join(repo, 'compose.yml'), Core::GitService.compose_file_path(repo)
      assert_equal [[repo, true]], compose_calls
      override = YAML.safe_load_file(File.join(repo, 'compose.override.yml'))
      assert_equal 'local', override.dig('services', 'plausible', 'logging', 'driver')
      assert_equal 0o600, File.stat(File.join(repo, 'compose.override.yml')).mode & 0o777
    end
  end

  def test_manual_device_configuration_recreates_once_without_rewriting_credentials
    Dir.mktmpdir do |directory|
      repo = File.join(directory, 'repo')
      FileUtils.mkdir_p(File.join(repo, '.git'))
      File.binwrite(File.join(repo, 'compose.yml'), "services: {}\n")
      service = Marshal.load(Marshal.dump(Config::GIT_SERVICES.find { |entry| entry[:name] == 'manual' }))
      service.merge!(local_path: repo, auto_update: false,
                     env_config: "DATABASE_URL=fixture-only\nHUE_APPLICATION_KEY=fixture-key\n",
                     deployment_marker_path: File.join(directory, 'manual.head'))
      service.delete(:build_cmd)
      settings = service[:compose_override][:services][:app].delete(:environment)
      refute_nil settings, 'The production app must receive its nonsecret device settings'
      compose_calls = []
      original_env = nil
      runner = ->(*_arguments, **_options) { ["container-id\n", '', FakeStatus.new(true)] }

      capture_output do
        Core::GitService.stub(:prepare_release, { head: 'head', cloned: false }) do
          Core::GitService.stub(:run_command, runner) do
            Core::GitService.stub(:docker_compose_up, ->(path, force_recreate:) { compose_calls << [path, force_recreate] }) do
              Core::GitService.update_git_service(service)
              original_env = File.binread(File.join(repo, '.env'))
              service[:compose_override][:services][:app][:environment] = settings
              Core::GitService.update_git_service(service)
              Core::GitService.update_git_service(service)
            end
          end
        end
      end

      assert_equal [[repo, true], [repo, true]], compose_calls
      override = YAML.safe_load_file(File.join(repo, 'compose.override.yml'))
      assert_equal 'http://awair-elem-1425e2.local', override.dig('services', 'app', 'environment', 'AWAIR_LOCAL_URL')
      assert_equal '70:88:6B:14:25:E2', override.dig('services', 'app', 'environment', 'AWAIR_DEVICE_MAC')
      assert_equal 'https://0017886136a4.local', override.dig('services', 'app', 'environment', 'HUE_BRIDGE_URL')
      assert_equal '001788FFFE6136A4', override.dig('services', 'app', 'environment', 'HUE_BRIDGE_ID')
      refute override.dig('services', 'app', 'environment').key?('HUE_APPLICATION_KEY')
      refute override.dig('services', 'migrate').key?('environment')
      assert_equal "DATABASE_URL=fixture-only\nHUE_APPLICATION_KEY=fixture-key", original_env
      assert_equal original_env, File.binread(File.join(repo, '.env'))
    end
  end

  def test_compose_up_failure_is_propagated
    runner = ->(*_arguments, **_options) { ['', 'compose failed', FakeStatus.new(false)] }

    Dir.mktmpdir do |directory|
      error = Core::CommandRunner.stub(:capture3, runner) do
        assert_raises(RuntimeError) { Core::GitService.docker_compose_up(directory) }
      end
      assert_includes error.message, 'compose failed'
    end
  end

  def test_release_lookup_has_http_timeouts
    http = FakeHttp.new

    capture_output do
      Net::HTTP.stub(:new, http) do
        assert_equal 'v1.2.3', Core::GitService.get_latest_release_tag('https://github.com/example/repo.git')
      end
    end

    assert_equal Core::GitService::HTTP_OPEN_TIMEOUT, http.open_timeout
    assert_equal Core::GitService::HTTP_READ_TIMEOUT, http.read_timeout
    assert_equal Core::GitService::HTTP_WRITE_TIMEOUT, http.write_timeout
  end
end
