# frozen_string_literal: true

require "test_helper"
require "cruise/evented_file_update_checker"
require "fileutils"
require "tmpdir"

# Covers the contract Rails tests in file_update_checker_shared_tests.rb and
# evented_file_update_checker_test.rb.
#
class EventedFileUpdateCheckerTest < Minitest::Spec
  class ForkedChecker < Cruise::EventedFileUpdateChecker
    private

    def create_watcher(_paths) = raise(Cruise::ForkedProcessError)
  end

  class FailingChecker < Cruise::EventedFileUpdateChecker
    private

    def create_watcher(_paths) = raise("Failed to watch path: OS file watch limit reached.")
  end

  class LimitedChecker < Cruise::EventedFileUpdateChecker
    private

    def create_watcher(paths) = Cruise::Watcher.new(*paths, debounce: 0, limit: 5)
  end

  before do
    @directory = File.realpath(Dir.mktmpdir("cruise-checker"))
    @calls = 0
    @checker_class = Cruise::EventedFileUpdateChecker
  end

  after do
    FileUtils.rm_rf(@directory)
  end

  def path(*names)
    File.join(@directory, *names)
  end

  def files
    ["foo.rb", "bar.rb", "baz.rb"].map { |name| path(name) }
  end

  # FSEvents can still deliver changes made right before a watcher started.
  def settle
    sleep 0.25
  end

  def new_checker(files = [], dirs = {}, &block)
    settle
    @checker_class.new(files, dirs, &block || -> { @calls += 1 })
  end

  def eventually(timeout = 4)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout

    until (result = yield)
      return result if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.01
    end

    result
  end

  def assert_updated(checker)
    assert eventually { checker.updated? }, "expected the checker to be updated"
  end

  def refute_updated(checker)
    settle
    refute_predicate checker, :updated?
  end

  # Waits for the other events of a change before executing, so that they don't
  # count as the next one.
  def assert_executes(checker)
    calls = @calls

    assert_updated(checker)
    settle
    assert_equal true, checker.execute_if_updated
    assert_equal calls + 1, @calls
    assert_nil checker.execute_if_updated
  end

  def watcher_of(checker)
    checker.instance_variable_get(:@watcher)
  end

  def in_child
    reader, writer = IO.pipe

    pid = fork do
      reader.close
      writer.write(yield.inspect)
    rescue Exception => e # rubocop:disable Lint/RescueException
      writer.write("#{e.class}: #{e.message}")
    ensure
      writer.close
      exit!(0)
    end

    writer.close
    result = reader.read
    _, status = Process.wait2(pid)

    assert_predicate status, :success?, "the child crashed"
    result
  end

  # Modification times are the fallback, so everything has to hold for them too.
  [:events, :modification_times].each do |mode|
    describe "with #{mode}" do
      parallelize_me!

      before do
        @checker_class = ForkedChecker if mode == :modification_times
      end

      it "uses the expected mode" do
        assert_equal mode == :events, !watcher_of(new_checker([], @directory => [])).nil?
      end

      it "requires a block" do
        assert_raises(ArgumentError) { Cruise::EventedFileUpdateChecker.new([]) }
      end

      it "does not execute without paths" do
        checker = new_checker

        assert_nil checker.execute_if_updated
        assert_equal 0, @calls
      end

      it "does not execute when nothing changed" do
        FileUtils.touch(files)
        checker = new_checker(files)

        refute_updated checker
        assert_nil checker.execute_if_updated
        assert_equal 0, @calls
      end

      it "executes once when files are created" do
        checker = new_checker(files)
        FileUtils.touch(files)

        assert_executes checker
      end

      it "executes once when files are modified" do
        FileUtils.touch(files)
        checker = new_checker(files)
        File.write(files.first, "changed")

        assert_executes checker
      end

      it "executes once when files are deleted" do
        FileUtils.touch(files)
        checker = new_checker(files)
        FileUtils.rm_f(files)

        assert_executes checker
      end

      it "handles files with a modification time in the future or at 0" do
        FileUtils.touch(files)
        File.utime(Time.now + 31_536_000, Time.now + 31_536_000, files[0])
        File.utime(Time.at(0), Time.at(0), files[1])
        checker = new_checker(files)
        FileUtils.touch(files[2])

        assert_executes checker
      end

      it "stays updated until it is executed" do
        checker = new_checker(files)
        FileUtils.touch(files)

        assert_updated checker
        settle
        assert_predicate checker, :updated?
        checker.execute

        refute_updated checker
      end

      it "returns what the block returns from execute" do
        assert_equal :result, new_checker { :result }.execute
      end

      it "yields before it executes" do
        order = []
        checker = new_checker(files) { order << :execute }
        FileUtils.touch(files)

        assert_updated checker
        checker.execute_if_updated { order << :yield }

        assert_equal [:yield, :execute], order
      end

      it "clears changes that execute already covers" do
        checker = new_checker(files)
        FileUtils.touch(files)
        settle
        checker.execute

        refute_updated checker
      end

      [:rb, "rb", ".rb", [:rb], [".txt", "rb"], [], nil].each do |extensions|
        it "watches a directory for #{extensions.inspect}" do
          checker = new_checker([], @directory => extensions)
          FileUtils.touch(path("foo.rb"))

          assert_executes checker
        end
      end

      it "ignores other extensions" do
        checker = new_checker([], @directory => :txt)
        FileUtils.touch(path("foo.rb"))

        refute_updated checker
      end

      it "ignores other files next to a watched file" do
        checker = new_checker([path("foo.rb")])
        FileUtils.touch(path("bar.rb"))

        refute_updated checker
      end

      it "accepts Pathname objects" do
        checker = new_checker([Pathname(path("foo.txt"))], Pathname(@directory) => :rb)
        FileUtils.touch(path("foo.rb"))

        assert_executes checker
      end

      it "handles glob characters in directory names" do
        FileUtils.mkdir(path("[a]{b}"))
        checker = new_checker([], path("[a]{b}") => :rb)
        FileUtils.touch(path("[a]{b}", "foo.rb"))

        assert_executes checker
      end

      it "ignores a new empty directory but detects files in it" do
        checker = new_checker([], @directory => :rb)
        FileUtils.mkdir(path("nested"))

        refute_updated checker
        FileUtils.touch(path("nested", "foo.rb"))

        assert_executes checker
      end

      it "detects files written together with their directory" do
        checker = new_checker([], @directory => :rb)
        FileUtils.mkdir_p(path("a", "b", "c"))
        FileUtils.touch(path("a", "b", "c", "foo.rb"))

        assert_executes checker
      end

      it "detects directories that are moved in, within and out" do
        outside = Dir.mktmpdir("cruise-outside")
        FileUtils.mkdir(path("watched"))
        FileUtils.mkdir(File.join(outside, "models"))
        FileUtils.touch(File.join(outside, "models", "foo.rb"))
        checker = new_checker([], path("watched") => :rb)

        File.rename(File.join(outside, "models"), path("watched", "models"))
        assert_executes checker

        File.rename(path("watched", "models"), path("watched", "renamed"))
        assert_executes checker

        File.rename(path("watched", "renamed"), File.join(outside, "models"))
        assert_executes checker
      ensure
        FileUtils.rm_rf(outside)
      end

      it "applies the extensions of a parent to a nested directory" do
        FileUtils.mkdir(path("nested"))
        checker = new_checker([], @directory => :rb, path("nested") => :txt)

        FileUtils.touch(path("foo.txt"))
        refute_updated checker

        FileUtils.touch(path("nested", "foo.rb"))
        assert_executes checker

        FileUtils.touch(path("nested", "foo.txt"))
        assert_executes checker
      end

      it "detects changes through a symlinked directory" do
        FileUtils.mkdir(path("actual"))
        FileUtils.ln_s(path("actual"), path("linked"))
        checker = new_checker([], path("linked") => :rb)
        FileUtils.touch(path("actual", "foo.rb"))

        assert_executes checker
      end

      it "detects changes to the target of a symlinked file" do
        FileUtils.mkdir([path("actual"), path("config")])
        FileUtils.touch(path("actual", "routes.rb"))
        FileUtils.ln_s(path("actual", "routes.rb"), path("config", "routes.rb"))
        checker = new_checker([path("config", "routes.rb")])
        File.write(path("actual", "routes.rb"), "changed")

        assert_executes checker
      end

      it "is updated when a missing directory appears" do
        FileUtils.mkdir([path("app"), path("node_modules")])
        checker = new_checker([], path("app") => :rb, path("test") => :rb)

        FileUtils.touch(path("app", "foo.rb"))
        assert_executes checker

        FileUtils.mkdir(path("test"))
        assert_executes checker

        FileUtils.touch(path("test", "foo.rb"))
        assert_executes checker

        FileUtils.touch(path("node_modules", "foo.rb"))
        refute_updated checker
      end

      it "keeps watching a directory that is deleted and created again" do
        FileUtils.mkdir(path("app"))
        FileUtils.touch(path("app", "foo.rb"))
        checker = new_checker([], path("app") => :rb)

        FileUtils.rm_rf(path("app"))
        assert_executes checker

        FileUtils.mkdir(path("app"))
        assert_executes checker

        FileUtils.touch(path("app", "foo.rb"))
        assert_executes checker
      end

      it "does not affect other checkers when a missing directory appears" do
        FileUtils.mkdir(path("test"))
        first = new_checker([], path("app") => :rb)
        second = new_checker([], path("test") => :rb)

        FileUtils.mkdir(path("app"))
        FileUtils.touch(path("app", "foo.rb"))
        assert_updated first
        refute_updated second

        FileUtils.touch(path("test", "foo.rb"))
        assert_updated second
      end
    end
  end

  def with_gem_path(directory)
    original = Gem.path
    Gem.singleton_class.send(:alias_method, :original_path, :path)
    Gem.singleton_class.send(:remove_method, :path)
    Gem.singleton_class.send(:define_method, :path) { [directory] }
    yield
  ensure
    Gem.singleton_class.send(:remove_method, :path)
    Gem.singleton_class.send(:alias_method, :path, :original_path)
    Gem.singleton_class.send(:remove_method, :original_path)
    assert_equal original, Gem.path
  end

  it "ignores files and directories inside Gem.path" do
    FileUtils.mkdir([path("gems"), path("gems-local")])

    checker = with_gem_path(path("gems")) do
      new_checker([path("gems", "foo.rb")], path("gems") => [], path("gems-local") => [])
    end

    FileUtils.touch(path("gems", "foo.rb"))
    refute_updated checker

    FileUtils.touch(path("gems-local", "foo.rb"))
    assert_executes checker
  end

  it "does not watch nested directories twice" do
    FileUtils.mkdir_p(path("app", "models"))
    checker = new_checker([path("app", "foo.rb")], path("app") => :rb, path("app", "models") => :rb, path("app2") => :rb)

    assert_equal [path("app"), path("app2")], checker.instance_variable_get(:@roots)
  end

  it "starts no Ruby threads" do
    threads = Thread.list
    checker = new_checker([], @directory => :rb)

    assert_empty Thread.list - threads
    refute_predicate checker, :updated?
  end

  it "is updated instead of growing without bound when nobody asks" do
    FileUtils.mkdir(path("log"))
    @checker_class = LimitedChecker
    checker = new_checker([], @directory => :rb)
    watcher = watcher_of(checker)

    20.times { |index| FileUtils.touch(path("log", "#{index}.log")) }
    settle

    assert_executes checker
    refute_same watcher, watcher_of(checker)
  end

  it "warns and compares modification times when watching fails" do
    checker = nil
    @checker_class = FailingChecker

    _, error = capture_io { checker = new_checker([], @directory => :rb) }

    assert_match(/OS file watch limit reached.*Comparing modification times instead/, error)
    FileUtils.touch(path("foo.rb"))
    assert_executes checker
  end

  it "compares modification times when a subdirectory is unreadable" do
    skip "only inotify needs to read every directory" unless RUBY_PLATFORM.include?("linux")
    skip "root can read every directory" if Process.uid.zero?

    checker = nil
    FileUtils.mkdir(path("secret"), mode: 0o000)

    _, error = capture_io { checker = new_checker([], @directory => :rb) }

    assert_match(/Permission denied.*Comparing modification times instead/, error)
    assert_nil watcher_of(checker)

    FileUtils.touch(path("foo.rb"))
    assert_executes checker
  ensure
    FileUtils.chmod(0o700, path("secret")) if File.exist?(path("secret"))
  end

  it "can be garbage collected" do
    reference = ObjectSpace::WeakMap.new

    Thread.new {
      checker = new_checker([], @directory => :rb)
      reference[:checker] = checker
      reference[:watcher] = watcher_of(checker)
    }.join

    collected = eventually do
      GC.start
      !reference.key?(:checker) && !reference.key?(:watcher)
    end

    assert collected, "expected the checker and its watcher to be garbage collected"
  end

  it "can be called from several threads" do
    executions = Queue.new
    checker = new_checker([], @directory => :rb) { executions << true }
    done = false

    threads = Array.new(8) { Thread.new { checker.execute_if_updated until done } }
    50.times { |index| File.write(path("#{index % 5}.rb"), index.to_s) }
    settle
    done = true
    threads.each(&:join)

    refute_empty executions
    refute_updated checker
  end

  describe "in a forked process" do
    it "notices changes in the parent and the child" do
      FileUtils.touch(files)
      checker = new_checker(files)
      booted_reader, booted_writer = IO.pipe
      touched_reader, touched_writer = IO.pipe

      writer = Thread.new do
        booted_reader.read(1)
        FileUtils.touch(files)
        touched_writer.write("1")
      end

      result = in_child do
        checker.after_fork
        before = checker.updated?
        booted_writer.write("1")
        touched_reader.read(1)
        [before, eventually { checker.updated? }]
      end

      writer.join

      assert_equal "[false, true]", result
      assert_updated checker
    end

    it "keeps changes the parent had not read yet" do
      checker = new_checker(files)
      FileUtils.touch(files)
      settle

      result = in_child do
        checker.after_fork
        checker.updated?
      end

      assert_equal "true", result
    end

    it "is updated once when nothing announced the fork" do
      checker = new_checker(files)

      result = in_child do
        before = checker.updated?
        checker.execute
        settle
        [before, checker.updated?]
      end

      assert_equal "[true, false]", result
    end

    it "can be created in the child" do
      result = in_child do
        checker = new_checker([], @directory => :rb)
        FileUtils.touch(path("foo.rb"))
        eventually { checker.updated? }
      end

      assert_equal "true", result
    end

    it "is told about forks by ActiveSupport::ForkTracker" do
      script = <<~RUBY
        require "cruise/evented_file_update_checker"

        module ActiveSupport
          module ForkTracker
            CALLBACKS = []

            def self.after_fork(&block) = CALLBACKS << block
          end
        end

        checkers = Array.new(3) { Cruise::EventedFileUpdateChecker.new([], ARGV[0] => :rb) {} }
        callbacks = ActiveSupport::ForkTracker::CALLBACKS

        _, status = Process.wait2(fork {
          callbacks.each(&:call)
          exit!(checkers.none?(&:updated?))
        })

        print [callbacks.size, status.success?].inspect
      RUBY

      settle
      output = IO.popen([RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", script, @directory], &:read)

      assert_equal "[1, true]", output
    end
  end
end
