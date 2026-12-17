# frozen_string_literal: true

require_relative 'lib/ci_steps_fixture/version'

Gem::Specification.new do |s|
  s.name = 'ci_steps_fixture'
  s.version = CiStepsFixture::VERSION
  s.summary = 'ci-steps Ruby test fixture'
  s.authors = ['ci-steps']
  s.license = 'MIT'
  s.files = Dir['lib/**/*.rb']
  s.required_ruby_version = '>= 3.3'
  s.metadata['rubygems_mfa_required'] = 'true'
end
