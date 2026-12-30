# frozen_string_literal: true

require 'spec_helper'
require 'support/adapter/structure'

RSpec.describe ChronoModel::Adapter do
  include ChronoTest::Adapter::Structure

  subject { adapter }

  it { is_expected.to be_a(described_class) }

  describe '.adapter_name' do
    subject { adapter.adapter_name }

    it { is_expected.to eq 'PostgreSQL' }
  end

  describe '.chrono_supported?' do
    subject { adapter.chrono_supported? }

    before { allow(adapter).to receive(:postgresql_version).and_return(postgres_version) }

    context 'with Postgres 9.3' do
      let(:postgres_version) { 90_300 }

      it { is_expected.to be true }
    end

    context 'with Postgres 9.0' do
      let(:postgres_version) { 90_000 }

      it { is_expected.to be false }
    end
  end

  describe '.on_schema' do
    subject(:on_schema) { adapter }

    before do
      adapter.execute 'BEGIN'
      5.times { |i| adapter.execute "CREATE SCHEMA test_#{i}" }
    end

    after do
      adapter.execute 'ROLLBACK'
    end

    context 'with default settings' do
      it 'saves the schema at each recursion' do
        expect(on_schema).to be_in_schema(:default)

        adapter.on_schema('test_1') do
          expect(on_schema).to be_in_schema('test_1')
          adapter.on_schema('test_2') do
            expect(on_schema).to be_in_schema('test_2')
            adapter.on_schema('test_3') do
              expect(on_schema).to be_in_schema('test_3')
            end
            expect(on_schema).to be_in_schema('test_2')
          end
          expect(on_schema).to be_in_schema('test_1')
        end

        expect(on_schema).to be_in_schema(:default)
      end

      context 'when errors occur' do
        subject(:on_schema) do
          adapter.on_schema('test_1') do
            adapter.on_schema('test_2') do
              adapter.execute 'ERRORING ON PURPOSE'
            end
          end
        end

        it 'does not cache a temporary schema' do
          original_schema = adapter.schema_search_path

          expect { on_schema }.to raise_error(ActiveRecord::StatementInvalid)

          cached_schema = adapter.instance_variable_get(:@schema_search_path)
          expect(cached_schema).to be_nil.or eq(original_schema)
        end
      end
    end

    context 'with recurse: :ignore' do
      it 'ignores recursive calls' do
        expect(on_schema).to be_in_schema(:default)

        adapter.on_schema('test_1', recurse: :ignore) do
          expect(on_schema).to be_in_schema('test_1')
          adapter.on_schema('test_2',
                            recurse: :ignore) do
            expect(on_schema).to be_in_schema('test_1')
            adapter.on_schema('test_3',
                              recurse: :ignore) do
              expect(on_schema).to be_in_schema('test_1')
            end
          end
        end

        expect(on_schema).to be_in_schema(:default)
      end
    end
  end

  describe '.on_temporal_schema' do
    let(:adapter) { ChronoTest::AR.connection_pool.checkout }

    after do
      adapter.disconnect!
      ChronoTest::AR.connection_pool.checkin(adapter)
    end

    it 'restores the schema after reconnecting a closed connection' do
      original_path = adapter.schema_search_path
      expect(adapter.on_temporal_schema { adapter.select_value('SELECT current_schema()') }).to eq('temporal')
      old_connection = adapter.raw_connection

      adapter.disconnect!
      expect(old_connection).to be_finished

      adapter.reconnect!

      # Rails 7.0 reopens the existing PG connection instead of replacing it.
      if ActiveRecord.gem_version >= Gem::Version.new('7.1')
        expect(adapter.raw_connection).not_to equal(old_connection)
      end
      expect(adapter.select_value('SELECT 1')).to eq(1)

      expect(adapter.on_temporal_schema { adapter.select_value('SELECT current_schema()') }).to eq('temporal')
      expect(adapter.select_value('SHOW search_path')).to eq(original_path)
    end
  end

  describe '.is_chrono?' do
    subject(:is_chrono?) { adapter.is_chrono?(table) }

    context 'with temporal tables' do
      include_context 'with temporal tables'

      it { is_expected.to be true }

      it 'accepts qualified names' do
        expect(adapter.is_chrono?("temporal.#{table}")).to be true
        expect(adapter.is_chrono?("history.#{table}")).to be true
        expect(adapter.is_chrono?('history.missing')).to be false
      end

      it 'runs a single query' do
        queries = []
        callback = ->(*, payload) { queries << payload[:sql] }

        ActiveSupport::Notifications.subscribed(callback, 'sql.active_record') { is_chrono? }

        expect(queries).to contain_exactly(start_with('SELECT'))
      end
    end

    context 'with plain tables' do
      include_context 'with plain tables'

      it { is_expected.to be false }
    end

    context 'with names that are not tables' do
      include_context 'with temporal tables'

      it 'returns false for names made of dots or quotes' do
        expect(adapter.is_chrono?('.')).to be false
        expect(adapter.is_chrono?('..')).to be false
        expect(adapter.is_chrono?('"')).to be false
      end

      it 'returns false for blank names' do
        expect(adapter.is_chrono?('')).to be false
        expect(adapter.is_chrono?(nil)).to be false
      end
    end

    context 'with tables named with a space' do
      before do
        adapter.execute 'BEGIN'
        adapter.execute 'CREATE TABLE temporal." " (id integer)'
        adapter.execute 'CREATE TABLE history." " (id integer)'
        adapter.execute 'CREATE VIEW " " AS SELECT * FROM temporal." "'
      end

      after do
        adapter.execute 'ROLLBACK'
      end

      it 'returns true only for the quoted name' do
        expect(adapter.is_chrono?(' ')).to be false
        expect(adapter.is_chrono?('" "')).to be true
      end
    end

    context 'without USAGE on the history schema' do
      include_context 'with temporal tables'

      before do
        adapter.execute 'BEGIN'
        adapter.execute 'CREATE ROLE chronomodel_no_usage'
        adapter.execute 'GRANT USAGE ON SCHEMA temporal TO chronomodel_no_usage'
        adapter.execute 'SET LOCAL ROLE chronomodel_no_usage'
      end

      after do
        adapter.execute 'ROLLBACK'
      end

      it { is_expected.to be false }
    end

    context 'when schemas are not there yet' do
      before do
        adapter.execute 'BEGIN'
        adapter.execute 'DROP SCHEMA temporal CASCADE'
        adapter.execute 'DROP SCHEMA history CASCADE'
        adapter.execute 'CREATE TABLE test_table (id integer)'
      end

      after do
        adapter.execute 'ROLLBACK'
      end

      it 'does not raise errors' do
        expect do
          is_chrono?
        end.not_to raise_error
      end

      it { is_expected.to be false }
    end
  end
end
