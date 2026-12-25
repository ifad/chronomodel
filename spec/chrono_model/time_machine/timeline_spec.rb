# frozen_string_literal: true

require 'spec_helper'
require 'support/time_machine/structure'

class Writer < ActiveRecord::Base
  include ChronoModel::TimeMachine
end

class Book < ActiveRecord::Base
  include ChronoModel::TimeMachine

  belongs_to :author, class_name: 'Writer'

  has_timeline with: :author
end

RSpec.describe ChronoModel::TimeMachine do
  include ChronoTest::TimeMachine::Helpers

  describe '#timeline' do
    split = ->(ts) { ts.map! { |t| [t.to_i, t.usec] } }

    timestamps_from = lambda { |*records|
      records.map(&:history).flatten!.each_with_object([]) do |rec, ret|
        ret.push [rec.valid_from.to_i, rec.valid_from.usec] if rec.try(:valid_from)
        ret.push [rec.valid_to.to_i, rec.valid_to.usec] if rec.try(:valid_to)
      end.sort.uniq
    }

    context 'with records having an :has_many relationship' do
      context 'with default settings' do
        subject(:timeline) { split.call($t.foo.timeline) }

        it { expect(timeline.size).to eq $t.foo.ts.size }
        it { is_expected.to eq timestamps_from.call($t.foo) }
      end

      context 'when association is requested in options' do
        subject(:timeline) { split.call($t.foo.timeline(with: :bars)) }

        it { expect(timeline.size).to eq($t.foo.ts.size + $t.bar.ts.size) }
        it { is_expected.to eq(timestamps_from.call($t.foo, *$t.foo.bars)) }
      end
    end

    context 'with records using has_timeline :with' do
      subject(:timeline) { split.call($t.bar.timeline) }

      let!(:expected) do
        creat = $t.bar.history.first.valid_from
        c_sec = creat.to_i
        c_usec = creat.usec

        timestamps_from.call($t.foo, $t.bar).reject do |sec, usec|
          sec < c_sec || (sec == c_sec && usec < c_usec)
        end
      end

      it { expect(timeline.size).to eq expected.size }
      it { is_expected.to eq expected }
    end

    context 'with a belongs_to whose foreign key is not named after its class' do
      # Two data columns: updates on single-column temporal tables fail.
      adapter.create_table 'writers', temporal: true do |t|
        t.string :name
        t.string :email
      end

      adapter.create_table 'books', temporal: true do |t|
        t.string     :title
        t.references :author
      end

      # Created first, so that its id is the id of the book: a join on the
      # wrong column would pick up its history.
      let!(:other) { Writer.create!(name: 'other') }
      let!(:writer) { Writer.create!(name: 'writer') }
      let!(:book) { Book.create!(title: 'book', author: writer) }

      before do
        writer.update!(name: 'renamed writer')
        other.update!(name: 'renamed other')
      end

      it 'joins the association on its foreign key' do
        # The book's creation and the author's rename, which follows it.
        expected = split.call([book.history.first.valid_from, writer.history.last.valid_from])

        expect(split.call(book.timeline)).to eq expected
      end
    end

    context 'with non-temporal records using has_timeline :with' do
      subject(:timeline) { split.call($t.baz.timeline) }

      it { expect(timeline.size).to eq $t.bar.ts.size }
      it { is_expected.to eq timestamps_from.call($t.bar) }
    end
  end
end
