# frozen_string_literal: true

require "rake/testtask"

Rake::TestTask.new(:test) do |t|
  t.libs << "test" << "lib"
  t.test_files = FileList["test/**/*_test.rb"]
  t.warning = false
end

task default: :test

desc "Roda a demonstração (delegação, crash de subagente, retomada pelo contexto em SQLite)"
task :demo do
  ruby "-Ilib", "bin/supervised-agents", "demo"
end
