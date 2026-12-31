# frozen_string_literal: true

require 'spec_helper'
require 'support/time_machine/structure'

# Uses the table of Foo, whose own timeline has no associations
class FooWithBarsTimeline < Foo
  has_timeline with: :bars
end

RSpec.describe ChronoModel::TimeMachine do
  include ChronoTest::TimeMachine::Helpers

  describe 'navigation inside .find_each on a filtered history' do
    # Selects only the second of the three versions of the record
    let(:filtered_history) { $t.foo.history.where(name: 'foo bar') }
    let(:version) { $t.foo.history.second }

    it 'returns the same #pred as outside the batch' do
      expected = version.pred

      expect(filtered_history.find_each.map(&:pred)).to eq [expected]
    end

    it 'returns the same #succ as outside the batch' do
      expected = version.succ

      expect(filtered_history.find_each.map(&:succ)).to eq [expected]
    end

    it 'returns the same #first as outside the batch' do
      expected = version.first

      expect(filtered_history.find_each.map(&:first)).to eq [expected]
    end

    it 'returns the same #last as outside the batch' do
      expected = version.last

      expect(filtered_history.find_each.map(&:last)).to eq [expected]
    end
  end

  describe 'navigation inside .find_each with a :has_many timeline' do
    let(:history) { FooWithBarsTimeline.find($t.foo.id).history }

    # The bar changes between the last two versions of the record. Compares
    # the times, as two states of one record are equal for Active Record.
    it 'returns the same #pred of the latest version as outside the batch' do
      expected = history.last.pred.as_of_time

      expect(history.find_each.map(&:pred).last.as_of_time).to eq expected
    end
  end
end
