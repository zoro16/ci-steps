# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../../lib/ci_steps_fixture'

class AddTest < Minitest::Test
  def test_add = assert_equal(5, CiStepsFixture.add(2, 3))
end
