# frozen_string_literal: true

require_relative 'lib/mtik/version'

Gem::Specification.new do |spec|
  spec.name        = 'mtik'
  spec.version     = MTik::VERSION
  spec.authors     = ['Aaron D. Gifford', 'Tivia']
  spec.summary     = 'MikroTik RouterOS API client for Ruby (Fiber::Scheduler aware).'
  spec.description = 'MTik implements the MikroTik RouterOS API: multiplexed, fiber/thread safe ' \
                     'connections, deadlines, TLS, connection pool and circuit breaker. No runtime ' \
                     'dependencies; non-blocking automatically under Async/Falcon.'
  spec.homepage    = 'https://github.com/tivia/mtik'
  spec.license     = 'BSD-3-Clause'
  spec.required_ruby_version = '>= 3.3'

  spec.files = Dir['lib/**/*.rb', 'bin/*', 'examples/*.rb'] +
               %w[CHANGELOG.txt LICENSE.txt README.md VERSION.txt]
  spec.require_paths = ['lib']
  spec.bindir        = 'bin'
  spec.executables   = %w[tikcli tikcommand tikfetch]
  spec.metadata['rubygems_mfa_required'] = 'true'
end
