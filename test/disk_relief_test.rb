require_relative 'test_helper'
require_relative '../lib/disk_relief'
require 'tmpdir'

class DiskReliefTest < Minitest::Test
  GIB = 1024**3
  FakeStatus = Struct.new(:success?)

  def setup
    @directory = Dir.mktmpdir('disk-relief-test')
    @marker = File.join(@directory, 'runtime', 'thin.last_attempt')
    @now = Time.at(1_800_000_000)
  end

  def teardown
    FileUtils.remove_entry(@directory)
  end

  def test_thins_snapshots_toward_the_deploy_reserve
    calls = []
    result, output = relieve(disk_status(free_gib: 7, available_gib: 150), calls: calls)

    assert result
    expected_target = (10 + 5 - 7) * GIB
    assert_equal [['/usr/bin/tmutil', 'thinlocalsnapshots', '/', expected_target.to_s, '3']], calls.map(&:first)
    assert_equal 120, calls.first.last[:timeout]
    assert_includes output, 'target 8.0 GiB'
    assert_equal @now.to_i, Integer(File.read(@marker))
    assert_equal 0o600, File.stat(@marker).mode & 0o777
  end

  def test_target_never_exceeds_reported_reclaimable_space
    calls = []
    relieve(disk_status(free_gib: 7, available_gib: 9), calls: calls)
    assert_equal (2 * GIB).to_s, calls.first.first[3]
  end

  def test_does_nothing_when_deploys_are_allowed_or_nothing_is_reclaimable
    [disk_status(free_gib: 12, available_gib: 150), disk_status(free_gib: 7, available_gib: 7)].each do |status|
      calls = []
      result, = relieve(status, calls: calls)
      refute result
      assert_empty calls
    end
    refute File.exist?(@marker)
  end

  def test_does_nothing_off_macos
    calls = []
    result, = relieve(disk_status(free_gib: 7, available_gib: 150), calls: calls, macos: false)
    refute result
    assert_empty calls
  end

  def test_attempts_are_throttled_even_after_failure
    calls = []
    result, output = relieve(disk_status(free_gib: 7, available_gib: 150), calls: calls, success: false)
    refute result
    assert_includes output, 'thinning failed'

    @now += 600
    result, output = relieve(disk_status(free_gib: 7, available_gib: 150), calls: calls)
    refute result
    assert_includes output, 'skipping'
    assert_equal 1, calls.length

    @now += 3600
    result, = relieve(disk_status(free_gib: 7, available_gib: 150), calls: calls)
    assert result
    assert_equal 2, calls.length
  end

  def test_missing_or_hung_tmutil_is_reported_without_raising
    [Core::CommandRunner::StartError, Core::CommandRunner::TimeoutError].each_with_index do |error_class, index|
      @now += 7200 * (index + 1)
      runner = ->(*_argv, **_options) { raise error_class, 'fixture' }
      result = nil
      output, = capture_output do
        Core::CommandRunner.stub(:capture3, runner) do
          result = Core::DiskRelief.relieve(disk_status(free_gib: 7, available_gib: 150),
                                            macos: true, now: @now, marker_path: @marker)
        end
      end
      refute result
      assert_includes output, 'unavailable'
    end
  end

  private

  def disk_status(free_gib:, available_gib:)
    Core::DiskMonitor::Status.new(
      percent_used: 90, level: free_gib < 5 ? :critical : :warning,
      available_bytes: free_gib * GIB, effective_available_bytes: available_gib * GIB,
      effective_percent_used: 60, deploy_reserve_exhausted: free_gib < 10
    )
  end

  def relieve(status, calls:, macos: true, success: true)
    runner = lambda do |*argv, **options|
      calls << [argv, options]
      ['', success ? '' : 'not permitted', FakeStatus.new(success)]
    end
    result = nil
    output, = capture_output do
      Core::CommandRunner.stub(:capture3, runner) do
        result = Core::DiskRelief.relieve(status, macos: macos, now: @now, marker_path: @marker)
      end
    end
    [result, output]
  end
end
