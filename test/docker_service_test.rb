require_relative 'test_helper'
require_relative '../lib/docker_service'
require 'tmpdir'

class DockerServiceTest < Minitest::Test
  FakeStatus = Struct.new(:success?)

  def test_docker_run_has_bounded_logs_and_healthcheck
    captured = nil
    runtime_env = nil
    runner = lambda do |*arguments, **options|
      captured = [arguments, options]
      env_paths = arguments.each_index.filter_map do |index|
        arguments[index + 1] if arguments[index] == '--env-file'
      end
      runtime_path = env_paths.find { |path| path != '/runtime/postcard.env' }
      runtime_env = {
        path: runtime_path,
        content: File.binread(runtime_path),
        mode: File.stat(runtime_path).mode & 0o777
      }
      ['container-id', '', FakeStatus.new(true)]
    end
    config = {
      name: 'postcard',
      image: 'postcard',
      env_file: '/runtime/postcard.env',
      environment: { TOKEN: 'secret' },
      cmd: 'bundle exec puma',
      healthcheck: {
        test: 'curl --fail http://127.0.0.1:3000/.postcard',
        interval: '30s',
        timeout: '5s',
        retries: 3,
        start_period: '30s'
      }
    }

    Dir.mktmpdir do |directory|
      capture_output do
        Core::OnePassword.stub(:resolve_env_vars, { TOKEN: 'secret' }) do
          Core::DockerService.stub(:runtime_environment_directory, directory) do
            Core::CommandRunner.stub(:capture3, runner) do
              Core::DockerService.start_container(config)
            end
          end
        end
      end
      refute File.exist?(runtime_env[:path])
    end

    command, options = captured
    assert_equal 'docker', command.first
    assert_sequence command, '--log-driver', 'local'
    assert_sequence command, '--log-opt', 'max-size=10m'
    assert_sequence command, '--log-opt', 'max-file=3'
    assert_sequence command, '--env-file', '/runtime/postcard.env'
    assert_sequence command, '--env-file', runtime_env[:path]
    assert_sequence command, '--health-cmd', config[:healthcheck][:test]
    assert_sequence command, '--health-start-period', '30s'
    refute_includes command.join(' '), 'secret'
    assert_equal "TOKEN=secret\n", runtime_env[:content]
    assert_equal 0o600, runtime_env[:mode]
    assert_nil options[:env]
    assert_equal 'Docker container start', options[:label]
  end

  def test_stopped_container_is_found_and_removed_without_stopping_again
    commands = []
    runner = lambda do |*arguments, **_options|
      commands << arguments
      case arguments[1]
      when 'ps'
        ["container-id\n", '', FakeStatus.new(true)]
      when 'inspect'
        ["false\n", '', FakeStatus.new(true)]
      when 'rm'
        ['', '', FakeStatus.new(true)]
      else
        flunk "Unexpected command: #{arguments.inspect}"
      end
    end

    capture_output do
      Core::CommandRunner.stub(:capture3, runner) do
        Core::DockerService.stop_container('postcard')
      end
    end

    lookup = commands.find { |command| command[1] == 'ps' }
    assert_includes lookup, '-a'
    refute commands.any? { |command| command[1] == 'stop' }
    assert commands.any? { |command| command[1] == 'rm' }
  end

  def test_runtime_environment_file_is_removed_when_docker_start_fails
    runtime_path = nil
    command = nil
    runner = lambda do |*arguments, **_options|
      command = arguments
      env_index = arguments.each_index.find { |index| arguments[index] == '--env-file' }
      runtime_path = arguments.fetch(env_index + 1)
      assert File.exist?(runtime_path)
      ['', 'daemon failed', FakeStatus.new(false)]
    end
    config = { name: 'fixture', image: 'fixture', environment: { TOKEN: 'secret' } }

    Dir.mktmpdir do |directory|
      raised = nil
      output = capture_output do
        Core::OnePassword.stub(:resolve_env_vars, { TOKEN: 'secret' }) do
          Core::DockerService.stub(:runtime_environment_directory, directory) do
            Core::CommandRunner.stub(:capture3, runner) do
              raised = assert_raises(RuntimeError) { Core::DockerService.start_container(config) }
            end
          end
        end
      end

      refute File.exist?(runtime_path)
      refute_includes command.join(' '), 'secret'
      refute_includes raised.message, 'secret'
      refute_includes output.to_s, 'secret'
    end
  end

  def test_invalid_utf8_secret_is_rejected_without_running_docker
    called = false
    runner = lambda do |*_arguments, **_options|
      called = true
      ['', '', FakeStatus.new(true)]
    end
    invalid_secret = "\xFF".b
    config = { name: 'fixture', image: 'fixture', environment: { TOKEN: invalid_secret } }

    Dir.mktmpdir do |directory|
      raised = nil
      output = capture_output do
        Core::OnePassword.stub(:resolve_env_vars, { TOKEN: invalid_secret }) do
          Core::DockerService.stub(:runtime_environment_directory, directory) do
            Core::CommandRunner.stub(:capture3, runner) do
              raised = assert_raises(RuntimeError) { Core::DockerService.start_container(config) }
            end
          end
        end
      end

      refute called
      assert_empty Dir.children(directory)
      assert_equal 'Environment variable TOKEN for fixture contains invalid UTF-8', raised.message
      refute_includes output.to_s.b, invalid_secret
    end
  end

  def test_runtime_environment_file_is_removed_before_post_start_command
    runtime_path = nil
    runner = lambda do |*arguments, **_options|
      if arguments.first == 'docker'
        env_index = arguments.each_index.find { |index| arguments[index] == '--env-file' }
        runtime_path = arguments.fetch(env_index + 1)
        assert File.exist?(runtime_path)
      else
        refute File.exist?(runtime_path)
      end
      ['', '', FakeStatus.new(true)]
    end
    config = {
      name: 'fixture',
      image: 'fixture',
      environment: { TOKEN: 'secret' },
      post_start_cmd: 'true'
    }

    Dir.mktmpdir do |directory|
      capture_output do
        Core::OnePassword.stub(:resolve_env_vars, { TOKEN: 'secret' }) do
          Core::DockerService.stub(:runtime_environment_directory, directory) do
            Core::DockerService.stub(:sleep, nil) do
              Core::CommandRunner.stub(:capture3, runner) do
                assert Core::DockerService.start_container(config)
              end
            end
          end
        end
      end
      refute File.exist?(runtime_path)
    end
  end

  def test_readiness_poll_waits_for_healthy
    statuses = %w[starting starting healthy]
    sleeps = []

    result = Core::DockerService.stub(:container_health_status, ->(_name) { statuses.shift }) do
      Core::DockerService.wait_for_healthy(
        'postcard',
        timeout: 10,
        interval: 0.01,
        sleeper: ->(seconds) { sleeps << seconds }
      )
    end

    assert_equal 'healthy', result
    assert_equal 2, sleeps.length
  end

  def test_logging_inspection_requires_local_caps
    calls = 0
    runner = lambda do |*arguments, **_options|
      calls += 1
      if arguments[1] == 'ps'
        ["container-id\n", '', FakeStatus.new(true)]
      else
        ['{"Type":"local","Config":{"max-size":"10m","max-file":"3"}}', '', FakeStatus.new(true)]
      end
    end

    compliant = Core::CommandRunner.stub(:capture3, runner) do
      Core::DockerService.container_logging_compliant?('postcard')
    end

    assert compliant
    assert_equal 2, calls
  end

  def test_standalone_container_recreates_to_apply_logging_caps
    events = []
    config = { name: 'postgres', image: 'postgres:latest' }

    capture_output do
      Core::DockerService.stub(:container_running?, true) do
        Core::DockerService.stub(:get_container_id, 'container-id') do
          Core::DockerService.stub(:get_container_image_details, { full_name: 'postgres:latest', id: 'old' }) do
            Core::DockerService.stub(:container_logging_compliant?, false) do
              Core::DockerService.stub(:stop_container, ->(name) { events << [:stop, name] }) do
                Core::DockerService.stub(:start_container, ->(service) { events << [:start, service[:name]] }) do
                  Core::DockerService.ensure_container_running(config)
                end
              end
            end
          end
        end
      end
    end

    assert_equal [[:stop, 'postgres'], [:start, 'postgres']], events
  end

  def test_old_unused_images_and_build_cache_are_pruned_at_most_daily
    commands = []
    runner = lambda do |*arguments, **_options|
      commands << arguments
      ['', '', FakeStatus.new(true)]
    end

    Dir.mktmpdir do |directory|
      marker = File.join(directory, 'prune.last_success')
      now = Time.at(1_800_000_000)
      capture_output do
        Core::CommandRunner.stub(:capture3, runner) do
          assert Core::DockerService.prune_old_cache(marker_path: marker, now: now)
          refute Core::DockerService.prune_old_cache(marker_path: marker, now: now + 60)
        end
      end

      assert_equal 2, commands.length
      assert_equal ['docker', 'image', 'prune', '--all', '--force', '--filter', 'until=168h'], commands[0]
      assert_equal ['docker', 'builder', 'prune', '--all', '--force', '--filter', 'until=168h'], commands[1]
      assert_equal 0o600, File.stat(marker).mode & 0o777
    end
  end

  def test_failed_prune_does_not_write_success_marker
    runner = ->(*_arguments, **_options) { ['', 'daemon failed', FakeStatus.new(false)] }

    Dir.mktmpdir do |directory|
      marker = File.join(directory, 'prune.last_success')
      capture_output do
        Core::CommandRunner.stub(:capture3, runner) do
          assert_raises(RuntimeError) do
            Core::DockerService.prune_old_cache(marker_path: marker)
          end
        end
      end
      refute File.exist?(marker)
    end
  end

  RELEASE_REPO = 'bully-pulpit-production'.freeze

  def release_id(digit)
    "sha256:#{digit.to_s * 64}"
  end

  # Seven releases, newest first by creation time; release 1 has two tags.
  def release_listing
    [
      [7, 'r7', '2026-12-02 10:00:00 -0500 EST'], [6, 'r6', '2026-12-02 09:00:00 -0500 EST'],
      [5, 'r5', '2026-12-01 09:00:00 -0500 EST'], [4, 'r4', '2026-11-30 09:00:00 -0500 EST'],
      [3, 'r3', '2026-11-29 09:00:00 -0500 EST'], [2, 'r2', '2026-11-28 09:00:00 -0500 EST'],
      [1, 'r1-short', '2026-11-27 09:00:00 -0500 EST'], [1, 'r1-sha', '2026-11-27 09:00:00 -0500 EST'],
      [8, '<none>', '2026-11-20 09:00:00 -0500 EST']
    ].shuffle(random: Random.new(4)).map { |digit, tag, created| "#{release_id(digit)}\t#{tag}\t#{created}\n" }.join
  end

  def run_retention(directory, references:, records: {}, listing: release_listing, failing_tags: [])
    paths = %w[deployment.json previous-deployment.json pending-deployment.json].map { |file| File.join(directory, file) }
    records.each { |file, content| File.write(File.join(directory, file), content) }
    commands = []
    runner = lambda do |*arguments, **_options|
      commands << arguments
      case arguments[1]
      when 'ps' then [references.join("\n") + "\n", '', FakeStatus.new(true)]
      when 'image'
        if arguments[2] == 'ls'
          [listing, '', FakeStatus.new(true)]
        else
          failed = failing_tags.include?(arguments.last.split(':', 2).last)
          ['', failed ? 'conflict: image is being used' : '', FakeStatus.new(!failed)]
        end
      else raise "unexpected #{arguments.inspect}"
      end
    end
    removed = nil
    output, = capture_output do
      Core::CommandRunner.stub(:capture3, runner) do
        removed = Core::DockerService.prune_release_images([{ repository: RELEASE_REPO, keep: 3, protected_records: paths }])
      end
    end
    [removed, commands.select { |command| command[1, 2] == %w[image rm] }.map(&:last), output, commands]
  end

  def test_release_retention_keeps_newest_recorded_and_in_use_images
    Dir.mktmpdir do |directory|
      removed, removals, output, commands = run_retention(
        directory,
        references: ["sha256:#{'4' * 64}", "#{RELEASE_REPO}:r2", 'postcard', 'python:3.13@sha256:abc'],
        records: { 'previous-deployment.json' => JSON.generate('image' => release_id(1)) }
      )

      assert_equal ["#{RELEASE_REPO}:r3"], removals
      assert_equal 1, removed
      assert_includes output, 'keeping the newest 3'
      assert_includes commands, ['docker', 'ps', '--all', '--no-trunc', '--format', '{{.Image}}']
      refute(commands.any? { |command| command.include?('--force') || command.include?('-f') })
    end
  end

  def test_release_retention_removes_every_tag_of_an_unprotected_image
    Dir.mktmpdir do |directory|
      _removed, removals, = run_retention(directory, references: [])
      assert_equal %w[r1-sha r1-short r2 r3 r4].map { |tag| "#{RELEASE_REPO}:#{tag}" }.sort, removals.sort
      refute_includes removals, "#{RELEASE_REPO}:<none>"
    end
  end

  def test_short_image_id_references_protect_their_image
    Dir.mktmpdir do |directory|
      _removed, removals, = run_retention(directory, references: ['333333333333'])
      refute_includes removals, "#{RELEASE_REPO}:r3"
    end
  end

  def test_release_retention_reports_docker_refusals_without_raising
    Dir.mktmpdir do |directory|
      removed, removals, output, = run_retention(directory, references: [], failing_tags: ['r2'])
      assert_includes removals, "#{RELEASE_REPO}:r2"
      assert_equal 4, removed
      assert_includes output, "Kept #{RELEASE_REPO}:r2"
    end
  end

  def test_unreadable_deployment_record_stops_retention
    ['{', '{}', JSON.generate('image' => 'latest'), JSON.generate('image' => 7)].each do |content|
      Dir.mktmpdir do |directory|
        error = assert_raises(RuntimeError) do
          run_retention(directory, references: [], records: { 'deployment.json' => content })
        end
        assert_includes error.message, 'deployment.json'
      end
    end
  end

  def test_digest_reference_to_release_repository_stops_retention
    Dir.mktmpdir do |directory|
      error = assert_raises(RuntimeError) do
        run_retention(directory, references: ["#{RELEASE_REPO}@sha256:#{'f' * 64}"])
      end
      assert_includes error.message, 'by digest'
    end
  end

  def test_unexpected_listing_stops_retention
    ["not-an-id\tr1\t2026-12-02 10:00:00 -0500 EST\n", "#{'sha256:' + '1' * 64}\tr1\tyesterday\n"].each do |listing|
      Dir.mktmpdir do |directory|
        assert_raises(RuntimeError) { run_retention(directory, references: [], listing: listing) }
      end
    end
  end

  def test_invalid_keep_count_is_rejected
    capture_output do
      Core::CommandRunner.stub(:capture3, ["\n", '', FakeStatus.new(true)]) do
        assert_raises(ArgumentError) do
          Core::DockerService.prune_release_images([{ repository: RELEASE_REPO, keep: 0 }])
        end
      end
    end
  end

  def test_production_retention_protects_bully_pulpit_records
    rule = Config::RELEASE_IMAGE_RETENTION.find { |item| item[:repository] == RELEASE_REPO }
    assert_operator rule[:keep], :>=, 2
    %w[deployment.json previous-deployment.json pending-deployment.json].each do |file|
      assert_includes rule[:protected_records], "#{Config::DATA_DIR}/bully-pulpit/#{file}"
    end
  end

  private

  def assert_sequence(command, *sequence)
    index = command.each_index.find { |candidate| command[candidate, sequence.length] == sequence }
    refute_nil index, "Expected #{command.inspect} to include #{sequence.inspect}"
  end
end
