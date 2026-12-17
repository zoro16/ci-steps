# frozen_string_literal: true

require 'minitest/autorun'

class GemTest < Minitest::Test
  def test_gemspec_loads
    spec = Gem::Specification.load(File.expand_path('../../ci_steps_fixture.gemspec', __dir__))
    assert_equal 'ci_steps_fixture', spec.name
  end
end
