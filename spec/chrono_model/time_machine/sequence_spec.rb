# frozen_string_literal: true

require 'spec_helper'
require 'support/time_machine/structure'

RSpec.describe ChronoModel::TimeMachine do
  include ChronoTest::TimeMachine::Helpers

  describe '#pred_timestamp' do
    it 'leaves the options of the caller alone' do
      options = {}
      $t.bar.history.second.pred_timestamp(options)

      expect(options).to eq({})
    end

    it 'returns the latest timestamp on the latest history entry' do
      expect($t.bar.history.last.pred_timestamp).to eq $t.bar.timeline(reverse: true, limit: 1).first
    end
  end

  describe '#pred' do
    context 'with the first history entry' do
      subject { $t.foo.history.first.pred }

      it { is_expected.to be_nil }
    end

    context 'with the second history entry' do
      subject { $t.foo.history.second.pred }

      it { is_expected.to eq $t.foo.history.first }
    end

    context 'with the last history entry' do
      subject { $t.foo.history.last.pred }

      it { is_expected.to eq $t.foo.history[$t.foo.history.size - 2] }
    end

    context 'with current records without an associated timeline' do
      subject { $t.noo.pred }

      it { is_expected.to eq $t.noo.history.first }
    end

    context 'with records having history' do
      subject(:pred) { $t.bar.pred }

      it { expect(pred.name).to eq 'bar bar' }
    end

    context 'when there is enough history' do
      subject(:pred) { $t.bar.pred.pred.pred.pred }

      it { expect(pred.name).to eq 'bar' }
    end

    context 'with records loaded with as_of, without an associated timeline' do
      it 'returns the entry before the one valid at that time' do
        expect($t.foo.as_of($t.foo.ts.second).pred).to eq $t.foo.history.first
      end

      it 'returns the entry before the one that starts at that time' do
        expect($t.foo.as_of($t.foo.history.second.valid_from).pred).to eq $t.foo.history.first
      end

      it 'returns nil at the time of the first entry' do
        expect($t.foo.as_of($t.foo.ts.first).pred).to be_nil
      end
    end

    context 'with records loaded with as_of, with an associated timeline' do
      it 'returns the previous state' do
        expect($t.bar.as_of($t.bar.ts.second).pred.name).to eq 'bar'
      end

      it 'returns the previous state when only an association in has_timeline changed' do
        pred = $t.bar.as_of($t.foo.ts.third).pred

        expect(pred.name).to eq 'foo bar'
        expect(pred.foo.name).to eq 'foo bar'
      end

      # Three updates of bar and one of foo
      it 'moves backward at each call' do
        expect($t.bar.as_of($t.bar.ts.last).pred.pred.pred.pred.name).to eq 'bar'
      end

      it 'returns nil at the time of the first state' do
        expect($t.bar.as_of($t.bar.ts.first).pred).to be_nil
      end
    end

    context 'when no history is recorded' do
      subject { record.pred }

      let(:record) { Bar.create!(name: 'quuuux') }

      after { record.destroy.history.delete_all }

      it { is_expected.to be_nil }
    end

    context 'when the former associated record changes after a switch to another one' do
      subject(:pred) { bar.pred }

      let!(:former_foo) { Foo.create!(name: 'former foo') }
      let!(:new_foo) { Foo.create!(name: 'new foo') }
      let!(:bar) { Bar.create!(name: 'bar', foo: former_foo) }

      before do
        bar.update!(foo: new_foo)
        former_foo.update!(name: 'renamed former foo')
      end

      # Do not leak records into the specs relying on the shared $t fixtures
      after { [bar, former_foo, new_foo].each { |record| record.destroy.history.delete_all } }

      it { expect(pred.foo_id).to eq former_foo.id }
    end

    context 'when the associated record is renamed after the last update of the record' do
      subject(:pred) { bar.pred }

      let(:foo) { Foo.create!(name: 'foo') }
      let(:bar) { Bar.create!(name: 'bar', foo: foo) }

      before do
        bar.update!(name: 'new bar')
        foo.update!(name: 'new foo')
      end

      # Do not leak records into the specs relying on the shared $t fixtures
      after { [bar, foo].each { |record| record.destroy.history.delete_all } }

      it { expect([pred.name, pred.foo.name]).to eq ['new bar', 'foo'] }
    end
  end

  describe '#succ' do
    context 'with current records' do
      it { expect($t.bar.succ).to be_nil }
      it { expect($t.noo.succ).to be_nil }
    end

    context 'with records loaded with as_of' do
      it 'returns the next state' do
        expect($t.bar.as_of($t.bar.ts.first).succ.name).to eq 'foo bar'
      end

      it 'returns the next state when only an association in has_timeline changed' do
        succ = $t.bar.as_of($t.bar.ts.second).succ

        expect(succ.name).to eq 'foo bar'
        expect(succ.foo.name).to eq 'new foo'
      end

      # Three updates of bar and one of foo
      it 'moves forward at each call' do
        expect($t.bar.as_of($t.bar.ts.first).succ.succ.succ.succ.name).to eq 'new bar'
      end

      it 'returns nil without an associated timeline' do
        expect($t.noo.as_of($t.noo.ts.first).succ).to be_nil
      end

      it 'returns nil when nothing changed afterwards' do
        expect($t.bar.as_of($t.bar.ts.last).succ).to be_nil
      end
    end

    context 'with the last state of a deleted record' do
      subject { record.as_of!(record.history.last.valid_from).succ }

      let(:record) { Bar.create!(name: 'quuuux').destroy }

      after { record.history.delete_all }

      it { is_expected.to be_nil }
    end

    context 'with the first history entry' do
      subject { $t.foo.history.first.succ }

      it { is_expected.to eq $t.foo.history.second }
    end

    context 'with the second history entry' do
      subject { $t.foo.history.second.succ }

      it { is_expected.to eq $t.foo.history.third }
    end

    context 'with the last history entry' do
      subject { $t.foo.history.last.succ }

      it { is_expected.to be_nil }
    end

    context 'with the history entries of a model using has_timeline' do
      subject { $t.bar.history.map(&:succ) }

      # foo changes while the second entry of bar is valid
      it { is_expected.to eq [*$t.bar.history.drop(1), nil] }
    end

    context 'with the last history entry of a deleted record using has_timeline' do
      subject { record.history.last.succ }

      let(:record) { Bar.create!(name: 'quuuux').destroy }

      after { record.history.delete_all }

      it { is_expected.to be_nil }
    end
  end

  describe '#next' do
    let(:record) { $t.foo.history.first }

    it 'is an alias of succ' do
      expect(record.method(:next).original_name).to eq(:succ)
    end
  end

  describe '#first' do
    subject { $t.foo.history.sample.first }

    it { is_expected.to eq $t.foo.history.first }
  end

  describe '#last' do
    subject { $t.foo.history.sample.last }

    it { is_expected.to eq $t.foo.history.last }
  end
end
