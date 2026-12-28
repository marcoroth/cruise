# frozen_string_literal: true

require "cruise"

module Cruise
  # Drop-in replacement for ActiveSupport::EventedFileUpdateChecker, without the
  # listen gem:
  #
  #   # config/environments/development.rb
  #   require "cruise/evented_file_update_checker"
  #
  #   config.file_watcher = Cruise::EventedFileUpdateChecker
  #
  # It takes a list of files, a hash of directories to the extensions to watch
  # in them, and the block to run when something changed. No extensions means
  # every file.
  #
  # There is no Ruby thread behind it, #updated? reads the events Cruise queued
  # since the last call. Where Cruise can't watch, like in a forked process on
  # macOS, it compares modification times on every call instead.
  #
  class EventedFileUpdateChecker
    KINDS = ["created", "modified", "renamed", "removed"].freeze #: Array[String]
    MAX_UNREAD_EVENTS = 10_000 #: Integer

    @checkers = ObjectSpace::WeakMap.new #: ObjectSpace::WeakMap[EventedFileUpdateChecker, bool]
    @mutex = Mutex.new #: Mutex
    @tracking_forks = false #: bool

    #: (EventedFileUpdateChecker checker) -> void
    def self.register(checker)
      @mutex.synchronize do
        @checkers[checker] = true

        next if @tracking_forks || !defined?(::ActiveSupport::ForkTracker)

        Object.const_get("ActiveSupport::ForkTracker").after_fork { @checkers.each_key(&:after_fork) }
        @tracking_forks = true
      end
    end

    #: (Array[path] files, ?Hash[path, extensions] dirs) { () -> untyped } -> void
    def initialize(files, dirs = {}, &block)
      raise ArgumentError, "A block is required to initialize a Cruise::EventedFileUpdateChecker" unless block

      gem_paths = Gem.path.map { |path| File.expand_path(path) }

      @block = block #: ^() -> untyped
      @given_files = files.map { |file| File.expand_path(file) }.reject { |file| inside_any?(file, gem_paths) } #: Array[String]
      @given_dirs = dirs.to_h { |dir, extensions| [File.expand_path(dir), normalize_extensions(extensions)] } #: Hash[String, Array[String]]
      @given_dirs.reject! { |dir, _| inside_any?(dir, gem_paths) }

      @mutex = Mutex.new #: Mutex
      @updated = false #: bool

      start
      EventedFileUpdateChecker.register(self)
    end

    #: () -> bool
    def updated?
      @mutex.synchronize do
        refresh
        @updated
      end
    end

    #: () -> untyped
    def execute
      @mutex.synchronize do
        refresh
        @updated = false
      end

      @block.call
    end

    #: () ?{ () -> void } -> true?
    def execute_if_updated
      return unless updated?

      yield if block_given?
      execute
      true
    end

    #: () -> void
    def after_fork
      @mutex.synchronize do
        read_events
        start
      end
    end

    #: () -> String
    def inspect
      "#<#{self.class} files=#{@given_files.inspect} dirs=#{@given_dirs.inspect}>"
    end

    private

    #: () -> void
    def refresh
      if @pid != Process.pid
        read_events
        restart
      elsif @snapshot
        compare_snapshot
      else
        read_events
        restart if @stale || @missing.any? { |path| File.exist?(path) }
      end
    end

    #: () -> void
    def restart
      start
      @updated = true
    end

    #: () -> void
    def start
      @watcher&.close
      @watcher = nil #: Watcher?
      @snapshot = nil #: Hash[String, untyped]?
      @stale = false #: bool
      @pid = Process.pid #: Integer

      resolve_paths
      open_watcher
    end

    #: () -> void
    def open_watcher
      existing, @missing = @roots.partition { |path| File.exist?(path) }
      return if existing.empty?

      @watcher = create_watcher(existing)
    rescue ForkedProcessError
      @snapshot = take_snapshot
    rescue ArgumentError, RuntimeError => e
      warn "Cruise::EventedFileUpdateChecker: #{e.message}. Comparing modification times instead."
      @snapshot = take_snapshot
    end

    #: (Array[String] paths) -> Watcher
    def create_watcher(paths)
      Watcher.new(*paths, debounce: 0, only: KINDS, limit: MAX_UNREAD_EVENTS)
    end

    #: () -> void
    def resolve_paths
      @files = @given_files.flat_map { |file|
        [File.join(real_path(File.dirname(file)), File.basename(file)), real_path(file)]
      }.to_set #: Set[String]

      @dirs = {} #: Hash[String, Array[String]]

      @given_dirs.each do |dir, extensions|
        @dirs.merge!(real_path(dir) => extensions) do |_, first, second|
          first.empty? || second.empty? ? first & second : first | second
        end
      end

      paths = @dirs.keys | @files.map { |file| File.dirname(file) }
      @roots = paths.reject { |path| inside_any?(path, paths - [path]) } #: Array[String]
      @missing = [] #: Array[String]
    end

    #: (String path) -> String
    def real_path(path)
      File.realpath(path)
    rescue SystemCallError
      parent = File.dirname(path)
      parent == path ? path : File.join(real_path(parent), File.basename(path))
    end

    #: () -> void
    def read_events
      watcher = @watcher
      return unless watcher

      while (event = watcher.poll)
        @stale = true if @roots.include?(event.path) && ["removed", "renamed"].include?(event.kind)
        @updated ||= relevant?(event)
      end

      @stale = true while watcher.poll_error
    end

    #: (Event event) -> bool
    def relevant?(event)
      path = event.path

      return true if @files.include?(path)
      return moved?(event) && watched_files_in?(path) if File.directory?(path)

      watched?(path) || (event.kind == "renamed" && maybe_watched_directory?(path))
    end

    #: (Event event) -> bool
    def moved?(event)
      ["created", "renamed"].include?(event.kind)
    end

    #: (String path) -> bool
    def watched?(path)
      extension = File.extname(path)

      @dirs.any? do |dir, extensions|
        (extensions.empty? || extensions.include?(extension)) && inside?(path, dir)
      end
    end

    #: (String directory) -> bool
    def watched_files_in?(directory)
      Dir.glob("**/*", File::FNM_DOTMATCH, base: directory).any? do |name|
        path = File.join(directory, name)

        (@files.include?(path) || watched?(path)) && File.file?(path)
      end
    end

    #: (String path) -> bool
    def maybe_watched_directory?(path)
      return false if File.exist?(path)
      return true if @files.any? { |file| inside?(file, path) }

      File.extname(path).empty? && @dirs.any? { |dir, _| inside?(path, dir) }
    end

    #: () -> void
    def compare_snapshot
      snapshot = take_snapshot

      @updated = true if snapshot != @snapshot
      @snapshot = snapshot
    end

    #: () -> Hash[String, untyped]
    def take_snapshot
      snapshot = {} #: Hash[String, untyped]

      @roots.each { |root| snapshot[root] = File.exist?(root) }
      @files.each { |file| snapshot[file] = signature(file) }

      @dirs.each do |dir, extensions|
        Dir.glob("**/*", File::FNM_DOTMATCH, base: dir) do |name|
          next unless extensions.empty? || extensions.include?(File.extname(name))

          path = File.join(dir, name)
          snapshot[path] ||= signature(path)
        end
      end

      snapshot
    end

    #: (String path) -> untyped
    def signature(path)
      stat = File.stat(path)
      [stat.mtime, stat.size, stat.ino] unless stat.directory?
    rescue SystemCallError
      nil
    end

    #: (extensions extensions) -> Array[String]
    def normalize_extensions(extensions)
      [extensions].flatten.compact.map { |extension| extension.to_s.sub(/\A\.?/, ".") }
    end

    #: (String path, Array[String] directories) -> bool
    def inside_any?(path, directories)
      directories.any? { |directory| path == directory || inside?(path, directory) }
    end

    #: (String path, String directory) -> bool
    def inside?(path, directory)
      path.start_with?(directory.end_with?("/") ? directory : "#{directory}/")
    end
  end
end
