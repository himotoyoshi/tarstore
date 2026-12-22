require "rake/testtask"

Rake::TestTask.new(:test) do |task|
  task.libs << "lib"
  task.pattern = "test/**/test_*.rb"
  # Ruby 2.x warns about every "def name (args)", which is the style of this code
  task.warning = ( RUBY_VERSION >= "3.0" )
end

task :default => :test
