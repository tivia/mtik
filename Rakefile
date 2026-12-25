require 'rubygems'
require 'rubygems/package_task'
require 'rake/testtask'
require 'rdoc/task'

task :build do
  puts `gem build mtik.gemspec`
end

task :install do
  puts `gem build mtik.gemspec`
  puts `gem install ./mtik-#{File.open('VERSION.txt','r').to_a.join.strip}.gem`
end

## The tests need Linux: they rely on how it treats a full accept queue
Rake::TestTask.new do |t|
  t.pattern = 'test/**/*_test.rb'
  t.warning = false
end

RDoc::Task.new do |rdoc|
  rdoc.name     = 'rdoc'
  rdoc.main     = 'README.txt'
  rdoc.rdoc_dir = 'doc'
  rdoc.rdoc_files.include('README.txt', 'LICENSE.txt', 'CHANGELOG.txt', 'lib/**/*.rb')
end

task :default => [
  :build,
  :rdoc
]
