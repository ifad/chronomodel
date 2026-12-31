# frozen_string_literal: true

require 'spec_helper'
require 'support/adapter/structure'

RSpec.describe ChronoModel::Adapter do
  include ChronoTest::Adapter::Structure

  describe '.chrono_tables_needing_upgrade' do
    subject(:needing_upgrade) { adapter.send(:chrono_tables_needing_upgrade) }

    include_context 'with temporal tables'

    before { adapter.execute 'BEGIN' }
    after  { adapter.execute 'ROLLBACK' }

    it { is_expected.not_to have_key(table) }

    it 'runs a single query' do
      queries = 0
      counter = ->(*) { queries += 1 }

      ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') { needing_upgrade }

      expect(queries).to eq(1)
    end

    context 'when the view was created by another version' do
      before { adapter.chrono_metadata_set(table, chronomodel: '0.0.1') }

      it { is_expected.to include(table => { version: '0.0.1', priority: 'LOW' }) }
    end

    context 'when the view was dropped' do
      before { adapter.execute "DROP VIEW #{table}" }

      it { is_expected.to include(table => { version: nil, priority: 'CRITICAL' }) }
    end

    context 'when the view has no comment' do
      before { adapter.execute "COMMENT ON VIEW #{table} IS NULL" }

      it { is_expected.to include(table => { version: nil, priority: 'CRITICAL' }) }

      context 'without a history table' do
        before { adapter.execute "DROP TABLE history.#{table}" }

        it { is_expected.not_to have_key(table) }
      end

      # Needs CREATE ROLE and SET ROLE privileges, as a superuser has.
      context 'without USAGE on the temporal schema' do
        before do
          adapter.execute 'CREATE ROLE chronomodel_no_usage'
          adapter.execute 'GRANT USAGE ON SCHEMA history TO chronomodel_no_usage'
          adapter.execute 'SET LOCAL ROLE chronomodel_no_usage'
        end

        it { is_expected.not_to have_key(table) }
      end

      # Needs CREATE ROLE and SET ROLE privileges, as a superuser has.
      context 'without USAGE on the history schema' do
        before do
          adapter.execute 'CREATE ROLE chronomodel_no_usage'
          adapter.execute 'GRANT USAGE ON SCHEMA temporal TO chronomodel_no_usage'
          adapter.execute 'SET LOCAL ROLE chronomodel_no_usage'
        end

        it { is_expected.not_to have_key(table) }
      end
    end

    ['not json', '"chronomodel"', 'null', '', '   ', '5'].each do |comment|
      context "when the view comment is #{comment}" do
        before { adapter.execute "COMMENT ON VIEW #{table} IS '#{comment}'" }

        it { is_expected.to include(table => { version: nil, priority: 'CRITICAL' }) }
      end
    end

    context 'when a table name has a dot' do
      before do
        adapter.execute 'CREATE TABLE temporal."test.table" (id integer)'
        adapter.execute 'CREATE TABLE history."test.table" (id integer)'
      end

      it { is_expected.not_to have_key('test.table') }
    end

    context 'when a table name is blank and its view has an invalid comment' do
      before do
        adapter.execute 'CREATE TABLE temporal." " (id integer)'
        adapter.execute 'CREATE TABLE history." " (id integer)'
        adapter.execute 'CREATE VIEW " " AS SELECT * FROM temporal." "'
        adapter.execute %q(COMMENT ON VIEW " " IS 'not json')
      end

      it { is_expected.not_to have_key(' ') }
    end
  end

  describe '.chrono_upgrade!' do
    let(:outdated_table) { 'outdated_table' }

    before do
      adapter.create_table(table, temporal: true, journal: %w[foo], &columns)
      adapter.create_table(outdated_table, temporal: true, &columns)
      adapter.chrono_metadata_set(outdated_table, chronomodel: '0.0.1')
      allow(adapter.logger).to receive(:warn)
    end

    after do
      adapter.drop_table table
      adapter.drop_table outdated_table
    end

    ['NULL', "'not json'"].each do |comment|
      context "when the view comment of a current table is #{comment}" do
        before { adapter.execute "COMMENT ON VIEW #{table} IS #{comment}" }

        it 'skips the table with a warning and upgrades the others' do
          adapter.chrono_upgrade!

          expect(adapter.chrono_metadata_for(outdated_table)).to include('chronomodel' => ChronoModel::VERSION)
          expect(table).to have_function_source("chronomodel_#{table}_update", /_old := row\(OLD\."foo"\);/)
          expect(adapter.logger).to have_received(:warn).with(include("change_table :#{table}, temporal: true"))
        end
      end
    end

    context 'when the view of a current table has no comment' do
      before { adapter.execute "COMMENT ON VIEW #{table} IS NULL" }

      it 'prints the skip to stderr' do
        expect { adapter.chrono_upgrade! }.to output(/Skipping #{table}/).to_stderr
      end
    end

    context 'when the view of a current table was dropped' do
      before { adapter.execute "DROP VIEW #{table}" }

      it 'names the CREATE VIEW fix' do
        adapter.chrono_upgrade!

        expect(adapter.logger).to have_received(:warn).with(include("CREATE VIEW #{table} AS SELECT * FROM ONLY temporal.#{table}"))
      end

      it 'upgrades the other tables and leaves the view absent' do
        adapter.chrono_upgrade!

        expect(adapter.chrono_metadata_for(outdated_table)).to include('chronomodel' => ChronoModel::VERSION)
        expect(adapter.data_source_exists?(table)).to be(false)
      end
    end

    context 'when a table has no metadata and no validity column' do
      before do
        adapter.execute "COMMENT ON VIEW #{table} IS NULL"
        adapter.execute "ALTER TABLE history.#{table} DROP COLUMN validity"
        allow(adapter).to receive(:chrono_upgrade_from_postgres_v90)
      end

      it 'upgrades it as a legacy table' do
        adapter.chrono_upgrade!

        expect(adapter).to have_received(:chrono_upgrade_from_postgres_v90).with(table)
      end
    end
  end
end
