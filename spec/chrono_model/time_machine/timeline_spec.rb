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

class Employee < ActiveRecord::Base
  include ChronoModel::TimeMachine

  has_many :reports, class_name: 'Employee', foreign_key: :manager_id
  has_many :led_projects, class_name: 'Project', foreign_key: :leader_id
  has_many :reviewed_projects, class_name: 'Project', foreign_key: :reviewer_id
end

class Project < ActiveRecord::Base
  include ChronoModel::TimeMachine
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

    context 'when the association changes after the last change of the record' do
      let(:foo) { Foo.create!(name: 'foo') }
      let(:bar) { Bar.create!(name: 'bar', foo: foo) }

      # Do not leak records into the specs relying on the shared $t fixtures
      after { [bar, foo].each { |record| record.destroy.history.delete_all } }

      it 'includes the change of the association' do
        bar.update!(name: 'new bar')
        foo.update!(name: 'new foo')

        # Every timestamp but the creation of foo, which precedes bar
        expect(split.call(bar.timeline)).to eq timestamps_from.call(foo, bar).drop(1)
      end

      it 'excludes the change of the association made after the record is deleted' do
        bar.destroy
        foo.update!(name: 'new foo')

        expect(split.call(bar.timeline)).to eq timestamps_from.call(bar)
      end
    end

    context 'when the record switches to another associated record' do
      let!(:former_foo) { Foo.create!(name: 'former foo') }
      let!(:new_foo) { Foo.create!(name: 'new foo') }
      let!(:bar) { Bar.create!(name: 'bar', foo: former_foo) }

      # Do not leak records into the specs relying on the shared $t fixtures
      after { [bar, former_foo, new_foo].each { |record| record.destroy.history.delete_all } }

      it 'excludes the changes of the former record made after the switch' do
        bar.update!(foo: new_foo)
        former_foo.update!(name: 'renamed former foo')
        new_foo.update!(name: 'renamed new foo')

        # The creation of bar and the switch, then the rename of the new record
        expected = timestamps_from.call(bar) + split.call([new_foo.history.last.valid_from])

        expect(split.call(bar.timeline)).to eq expected
      end

      it 'excludes the changes of the new record made before the switch' do
        new_foo.update!(name: 'renamed new foo')
        bar.update!(foo: new_foo)

        expect(split.call(bar.timeline)).to eq timestamps_from.call(bar)
      end

      it 'lists only the changes of the referenced record after switching back' do
        bar.update!(foo: new_foo)
        former_foo.update!(name: 'renamed while not referenced')
        bar.update!(foo: former_foo)
        former_foo.update!(name: 'renamed again')
        new_foo.update!(name: 'renamed new foo')

        # The creation of bar and both switches, then the last rename
        expected = timestamps_from.call(bar) + split.call([former_foo.history.last.valid_from])

        expect(split.call(bar.timeline)).to eq expected
      end

      it 'follows the same rule on the history timeline without a record' do
        bar.update!(foo: new_foo)
        former_foo.update!(name: 'renamed former foo')
        new_foo.update!(name: 'renamed new foo')

        timeline = split.call(Bar.history.timeline)

        expect(timeline).to include(split.call([new_foo.history.last.valid_from]).first)
        expect(timeline).not_to include(split.call([former_foo.history.last.valid_from]).first)
      end

      it 'includes the changes of the former record made before the switch' do
        former_foo.update!(name: 'renamed former foo')
        bar.update!(foo: new_foo)

        # Every timestamp but the creation of former_foo, which precedes bar
        expect(split.call(bar.timeline)).to eq timestamps_from.call(former_foo, bar).drop(1)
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

      it 'excludes the changes made before the record existed also when the association is requested in options' do
        expect(split.call($t.bar.timeline(with: :foo))).to eq expected
      end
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

    context 'with associations to the same table' do
      adapter.create_table 'employees', temporal: true do |t|
        t.string     :name
        t.references :manager
      end

      adapter.create_table 'projects', temporal: true do |t|
        t.string     :name
        t.references :leader
        t.references :reviewer
      end

      it 'reads each of two associations to one table' do
        employee = Employee.create!(name: 'employee')
        led_project = employee.led_projects.create!(name: 'led project')
        reviewed_project = employee.reviewed_projects.create!(name: 'reviewed project')

        expect(split.call(employee.timeline(with: %i[led_projects reviewed_projects])))
          .to eq timestamps_from.call(employee, led_project, reviewed_project)
      end

      it 'reads an association to the table of the model itself' do
        manager = Employee.create!(name: 'manager')
        report = manager.reports.create!(name: 'report')

        expect(split.call(manager.timeline(with: :reports))).to eq timestamps_from.call(manager, report)
      end
    end
  end
end
