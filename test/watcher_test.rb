# frozen_string_literal: true

require "test_helper"
require "fileutils"

class WatcherTest < Minitest::Spec
  def wait_for_event(watcher)
    40.times do
      watcher.io.wait_readable(0.1)

      begin
        watcher.io.read_nonblock(4096)
      rescue IO::WaitReadable, IOError
        nil
      end

      while (event = watcher.poll)
        return event if yield(event)
      end
    end

    nil
  end

  it "exposes a readable IO and a non-blocking poll" do
    directory = Dir.mktmpdir("cruise-watcher")
    watcher = Cruise::Watcher.new(directory, debounce: 0.02)

    begin
      assert_kind_of IO, watcher.io
      assert_nil watcher.poll, "poll should be non-blocking and return nil when idle"

      File.write(File.join(directory, "poll.txt"), "hey")

      event = wait_for_event(watcher) { |candidate| candidate.path.include?("poll.txt") }

      refute_nil event, "expected an event for poll.txt"
      assert_equal "created", event.kind
    ensure
      watcher.close
      FileUtils.rm_rf(directory)
    end
  end

  it "can be driven from a plain Fiber with no scheduler" do
    directory = Dir.mktmpdir("cruise-plain-fiber")
    watcher = Cruise::Watcher.new(directory, debounce: 0.02)
    received = nil
    resumes = 0

    fiber = Fiber.new do
      loop do
        event = watcher.poll

        if event&.path&.include?("plain.txt")
          received = event
          break
        end

        Fiber.yield
      end
    end

    writer = Thread.new do
      sleep 0.05

      File.write(File.join(directory, "plain.txt"), "hey")
    end

    begin
      100.times do
        break if received

        fiber.resume if fiber.alive?
        resumes += 1
        sleep 0.02
      end

      writer.join

      refute_nil received, "expected the event to reach the plain fiber via poll"
      assert_operator resumes, :>, 1, "fiber should have yielded while idle, not blocked on the first resume"
    ensure
      watcher.close
      FileUtils.rm_rf(directory)
    end
  end

  it "exposes a non-blocking poll_error that is nil while healthy" do
    directory = Dir.mktmpdir("cruise-watcher-errors")
    watcher = Cruise::Watcher.new(directory, debounce: 0.02)

    begin
      assert_nil watcher.poll_error

      File.write(File.join(directory, "fine.txt"), "hey")

      event = wait_for_event(watcher) { |candidate| candidate.path.include?("fine.txt") }

      refute_nil event
      assert_nil watcher.poll_error, "a healthy watcher should not report errors"
    ensure
      watcher.close
      FileUtils.rm_rf(directory)
    end
  end

  it "poll_error returns nil after close" do
    directory = Dir.mktmpdir("cruise-watcher-error-close")
    watcher = Cruise::Watcher.new(directory, debounce: 0.02)

    watcher.close

    assert_nil watcher.poll_error
  ensure
    FileUtils.rm_rf(directory)
  end

  it "poll returns nil after close" do
    directory = Dir.mktmpdir("cruise-watcher-close")
    watcher = Cruise::Watcher.new(directory, debounce: 0.02)

    watcher.close

    assert_nil watcher.poll
    assert_predicate watcher.io, :closed?
    watcher.close # idempotent
  ensure
    FileUtils.rm_rf(directory)
  end

  it "reports the destination of a rename as renamed" do
    directory = File.realpath(Dir.mktmpdir("cruise-rename"))
    source = File.join(directory, "before.txt")
    destination = File.join(directory, "after.txt")

    File.write(source, "hey")
    watcher = Cruise::Watcher.new(directory, debounce: 0.02)

    begin
      sleep 0.2
      File.rename(source, destination)

      event = wait_for_event(watcher) { |candidate| candidate.path == destination && candidate.kind == "renamed" }

      refute_nil event, "expected a renamed event for the destination"
    ensure
      watcher.close
      FileUtils.rm_rf(directory)
    end
  end

  it "reports events without a delay when debounce is 0" do
    directory = File.realpath(Dir.mktmpdir("cruise-immediate"))
    watcher = Cruise::Watcher.new(directory, debounce: 0)

    begin
      source = File.join(directory, "before.txt")
      destination = File.join(directory, "after.txt")
      File.write(source, "hey")

      refute_nil(wait_for_event(watcher) { |event| event.path == source && event.kind == "created" })

      File.rename(source, destination)

      refute_nil(wait_for_event(watcher) { |event| event.path == destination && event.kind == "renamed" })
    ensure
      watcher.close
      FileUtils.rm_rf(directory)
    end
  end

  it "does not use the CPU while idle when debounce is 0" do
    directory = Dir.mktmpdir("cruise-idle")
    watcher = Cruise::Watcher.new(directory, debounce: 0)

    begin
      sleep 0.1
      before = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
      sleep 0.5

      assert_operator Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - before, :<, 0.1
    ensure
      watcher.close
      FileUtils.rm_rf(directory)
    end
  end

  [0, 0.02].each do |debounce|
    it "keeps at most limit events and reports the dropped ones once with a debounce of #{debounce}" do
      directory = Dir.mktmpdir("cruise-limit")
      watcher = Cruise::Watcher.new(directory, debounce: debounce, limit: 3)

      begin
        10.times { |index| File.write(File.join(directory, "#{index}.txt"), "hey") }
        sleep 0.5

        assert_equal 3, Array.new(10) { watcher.poll }.compact.size
        assert_match(/queue is full/, watcher.poll_error)
        assert_nil watcher.poll_error
      ensure
        watcher.close
        FileUtils.rm_rf(directory)
      end
    end
  end

  it "rejects a limit that is not positive" do
    assert_raises(ArgumentError) { Cruise::Watcher.new(Dir.tmpdir, limit: 0) }
  end

  it "survives being inherited by a forked process" do
    directory = File.realpath(Dir.mktmpdir("cruise-fork"))
    watcher = Cruise::Watcher.new(directory, debounce: 0)

    begin
      pid = fork do
        watcher.poll
        watcher.close
      end

      _, status = Process.wait2(pid)

      assert_predicate status, :success?

      File.write(File.join(directory, "parent.txt"), "hey")

      refute_nil(wait_for_event(watcher) { |event| event.path.end_with?("parent.txt") })
    ensure
      watcher.close
      FileUtils.rm_rf(directory)
    end
  end

  it "watches or raises in a forked process" do
    directory = Dir.mktmpdir("cruise-forked")

    pid = fork do
      Cruise::Watcher.new(directory).close
      exit!(RUBY_PLATFORM.include?("darwin") ? 1 : 0)
    rescue Cruise::ForkedProcessError
      exit!(RUBY_PLATFORM.include?("darwin") ? 0 : 1)
    end

    _, status = Process.wait2(pid)

    assert_predicate status, :success?
  ensure
    FileUtils.rm_rf(directory)
  end
end
