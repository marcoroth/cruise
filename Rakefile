# frozen_string_literal: true

require "bundler/gem_tasks"
require "rake/testtask"

Rake::TestTask.new(:test) do |t|
  t.libs << "test"
  t.libs << "lib"
  t.libs << "ext"
  t.test_files = FileList["test/**/*_test.rb"]
end

begin
  require "rake/extensiontask"

  PLATFORMS = [
    "aarch64-linux-gnu",
    "aarch64-linux-musl",
    "arm-linux-gnu",
    "arm64-darwin",
    "x86_64-darwin",
    "x86_64-linux-gnu",
    "x86_64-linux-musl"
  ].freeze

  RCD_NATIVE_RUBY = "4.1.0-preview2"

  RUSTUP_SETUP = "export RUSTUP_HOME=/tmp/rustup CARGO_HOME=/tmp/cargo PATH=/tmp/cargo/bin:$PATH && " \
                 "(command -v cargo > /dev/null || " \
                 "curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | " \
                 "sh -s -- -y --profile minimal --no-modify-path)"

  Rake::ExtensionTask.new do |ext|
    ext.name = "cruise"
    ext.source_pattern = "*.{c,h}"
    ext.ext_dir = "ext/cruise"
    ext.lib_dir = "lib/cruise"
    ext.gem_spec = Gem::Specification.load("cruise.gemspec")
    ext.cross_compile = true
    ext.cross_platform = PLATFORMS
  end

  namespace "gem" do
    task "prepare" do
      require "rake_compiler_dock"

      gemspec_path = File.expand_path("./cruise.gemspec", __dir__)
      spec = eval(File.read(gemspec_path), binding, gemspec_path)

      RakeCompilerDock.set_ruby_cc_version(spec.required_ruby_version.as_list)
    rescue LoadError
      abort "rake_compiler_dock is required for this task"
    end

    PLATFORMS.each do |platform|
      desc "Build all native binary gems in parallel"
      multitask "native" => platform

      desc "Build the native gem for #{platform}"
      task platform => "prepare" do
        RakeCompilerDock.sh(
          "#{RUSTUP_SETUP} && export RCD_PLATFORM=#{platform} && " \
          "rake native:#{platform} gem RUBY_CC_VERSION='#{ENV.fetch("RUBY_CC_VERSION", nil)}'",
          platform: platform,
          ruby: RCD_NATIVE_RUBY
        )
      end
    end
  end
rescue LoadError => e
  warn "WARNING: Failed to load extension tasks: #{e.message}"

  desc "Compile task not available (rake-compiler not installed)"
  task :compile do
    abort "rake-compiler is required: #{e.message}\n\nRun: bundle install"
  end
end

desc "Generate RBS signatures from the inline annotations"
task :rbs do
  sh "bundle exec rbs-inline --opt-out --output=sig/ lib/"
end

desc "Type check with Steep"
task :steep do
  sh "bundle exec steep check"
end

task test: :compile
task default: [:compile, :test, :steep]
