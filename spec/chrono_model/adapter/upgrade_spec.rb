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

    context 'when the view comment is not valid JSON' do
      before { adapter.execute "COMMENT ON VIEW #{table} IS 'not json'" }

      it { is_expected.to include(table => { version: nil, priority: 'CRITICAL' }) }
    end

    context 'when the view comment is JSON but not an object' do
      before { adapter.execute "COMMENT ON VIEW #{table} IS 'null'" }

      it { is_expected.to include(table => { version: nil, priority: 'CRITICAL' }) }
    end

    context 'when the view comment is a JSON number' do
      before { adapter.execute "COMMENT ON VIEW #{table} IS '5'" }

      it { is_expected.to include(table => { version: nil, priority: 'CRITICAL' }) }
    end

    context 'when the view comment is empty' do
      before { adapter.execute "COMMENT ON VIEW #{table} IS ''" }

      it { is_expected.to include(table => { version: nil, priority: 'CRITICAL' }) }
    end

    context 'when the view comment is whitespace' do
      before { adapter.execute "COMMENT ON VIEW #{table} IS '   '" }

      it { is_expected.to include(table => { version: nil, priority: 'CRITICAL' }) }
    end

    context 'when the view comment has journal options but no version' do
      before { adapter.execute %(COMMENT ON VIEW #{table} IS '{"journal":["foo"]}') }

      it { is_expected.to include(table => { version: nil, priority: 'LOW' }) }
    end
  end

  describe '.chrono_upgrade_warning' do
    include_context 'with temporal tables'

    def warning_output
      log = StringIO.new
      logger = Logger.new(log)
      allow(adapter).to receive(:logger).and_return(logger)
      adapter.send(:chrono_upgrade_warning)
      log.string
    end

    context 'when a current table has no readable metadata' do
      before { adapter.execute "COMMENT ON VIEW #{table} IS NULL" }

      it 'names the table and the change_table fix' do
        output = warning_output

        expect(output).to include(table)
        expect(output).to include("change_table :#{table}, temporal: true")
        expect(output).to include('ChronoModel.upgrade! will skip this table')
        expect(output).not_to include('was left unchanged')
        expect(output).not_to include('Please run ChronoModel.upgrade! to attempt the upgrade')
      end
    end

    context 'when the table name is not a valid Ruby symbol' do
      let(:hyphen_table) { 'order-items' }

      before do
        quoted = adapter.quote_table_name(hyphen_table)
        adapter.execute "CREATE TABLE temporal.#{quoted} (id integer)"
        adapter.execute "CREATE TABLE history.#{quoted} (id integer, validity tsrange)"
        adapter.execute "CREATE VIEW #{quoted} AS SELECT * FROM temporal.#{quoted}"
        adapter.execute "COMMENT ON VIEW #{quoted} IS NULL"
      end

      after do
        quoted = adapter.quote_table_name(hyphen_table)
        adapter.execute "DROP VIEW IF EXISTS #{quoted}"
        adapter.execute "DROP TABLE IF EXISTS history.#{quoted}"
        adapter.execute "DROP TABLE IF EXISTS temporal.#{quoted}"
      end

      it 'quotes the name in the suggested change_table call' do
        expect(warning_output).to include('change_table :"order-items", temporal: true')
      end
    end
  end

  describe '.chrono_upgrade!' do
    include_context 'with temporal tables'

    let(:other_table) { 'other_table' }

    def view_comment(name)
      adapter.select_value("SELECT obj_description(#{adapter.quote(name)}::regclass, 'pg_class')")
    end

    def history_has_validity?(name)
      adapter.select_value(<<~SQL.squish).present?
        SELECT 1
        FROM pg_attribute a
        JOIN pg_class c ON c.oid = a.attrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'history'
          AND c.relname = #{adapter.quote(name)}
          AND a.attname = 'validity'
          AND a.attnum > 0
          AND NOT a.attisdropped
      SQL
    end

    def view_definition(name)
      adapter.select_value("SELECT pg_get_viewdef(#{adapter.quote(name)}::regclass, true)")
    end

    def trigger_function_defs(name)
      %w[insert update delete].map do |kind|
        adapter.select_value("SELECT pg_get_functiondef('chronomodel_#{name}_#{kind}'::regproc)")
      end
    end

    before do
      adapter.create_table(other_table, temporal: true, &columns)
      adapter.chrono_metadata_set(other_table, chronomodel: '0.0.1')
    end

    after { adapter.drop_table other_table }

    shared_examples 'skips the unreadable table and upgrades the others' do
      it 'upgrades the readable table and leaves the unreadable one unchanged' do
        comment_before = view_comment(table)
        view_before = view_definition(table)
        triggers_before = trigger_function_defs(table)

        adapter.chrono_upgrade!

        expect(MultiJson.load(view_comment(other_table))['chronomodel']).to eq(ChronoModel::VERSION)
        expect(view_comment(table)).to eq(comment_before)
        expect(view_definition(table)).to eq(view_before)
        expect(trigger_function_defs(table)).to eq(triggers_before)
        expect(table).to have_public_interface
        expect(history_has_validity?(table)).to be(true)
      end
    end

    context 'when a current table has no view comment' do
      before { adapter.execute "COMMENT ON VIEW #{table} IS NULL" }

      it_behaves_like 'skips the unreadable table and upgrades the others'
    end

    context 'when a current table view was dropped' do
      before { adapter.execute "DROP VIEW #{table}" }

      it 'upgrades the readable table and leaves the unreadable one unchanged' do
        adapter.chrono_upgrade!

        expect(MultiJson.load(view_comment(other_table))['chronomodel']).to eq(ChronoModel::VERSION)
        expect(adapter.data_source_exists?(table)).to be(false)
        expect(history_has_validity?(table)).to be(true)
      end
    end

    context 'when a current table view comment is not valid JSON' do
      before { adapter.execute "COMMENT ON VIEW #{table} IS 'not json'" }

      it_behaves_like 'skips the unreadable table and upgrades the others'
    end

    context 'when a current table view comment is empty' do
      before { adapter.execute "COMMENT ON VIEW #{table} IS ''" }

      it_behaves_like 'skips the unreadable table and upgrades the others'
    end

    context 'when a current table view comment is whitespace' do
      before { adapter.execute "COMMENT ON VIEW #{table} IS '   '" }

      it_behaves_like 'skips the unreadable table and upgrades the others'
    end

    context 'when a current table comment has journal options but no version' do
      before do
        adapter.execute %(COMMENT ON VIEW #{table} IS '{"journal":["foo"]}')
      end

      it 'upgrades the table from the readable metadata and keeps the journal options' do
        adapter.chrono_upgrade!

        metadata = MultiJson.load(view_comment(table))
        expect(metadata['chronomodel']).to eq(ChronoModel::VERSION)
        expect(metadata['journal']).to eq(['foo'])
        expect(MultiJson.load(view_comment(other_table))['chronomodel']).to eq(ChronoModel::VERSION)
      end
    end

    context 'when a table name contains repeated spaces' do
      let(:spaced_table) { 'foo  bar' }

      before do
        adapter.execute "CREATE TABLE temporal.#{adapter.quote_table_name(spaced_table)} (id integer)"
        adapter.execute "CREATE TABLE history.#{adapter.quote_table_name(spaced_table)} (id integer, validity tsrange)"
        adapter.execute "CREATE VIEW #{adapter.quote_table_name(spaced_table)} AS SELECT * FROM temporal.#{adapter.quote_table_name(spaced_table)}"
        adapter.execute "COMMENT ON VIEW #{adapter.quote_table_name(spaced_table)} IS NULL"
      end

      after do
        adapter.execute "DROP VIEW IF EXISTS #{adapter.quote_table_name(spaced_table)}"
        adapter.execute "DROP TABLE IF EXISTS history.#{adapter.quote_table_name(spaced_table)}"
        adapter.execute "DROP TABLE IF EXISTS temporal.#{adapter.quote_table_name(spaced_table)}"
      end

      it 'still sees the history validity column' do
        expect(adapter.send(:chrono_history_has_validity?, spaced_table)).to be(true)
      end
    end

    # This is not a full PostgreSQL 9.0 fixture. Dropping validity from a
    # current table makes the legacy path start, then fail on valid_from.
    # The swallowed error is the evidence that the v90 rewrite ran; a skip
    # would leave no such error.
    context 'when a legacy table has no validity column and no comment' do
      before do
        adapter.execute "ALTER TABLE history.#{table} DROP COLUMN validity"
        adapter.execute "COMMENT ON VIEW #{table} IS NULL"
      end

      it 'still runs the legacy upgrade path' do
        log = StringIO.new
        allow(adapter).to receive(:logger).and_return(Logger.new(log))

        adapter.chrono_upgrade!

        expect(log.string).to include("Upgrading legacy PG 9.0 table #{table}")
        expect(log.string).to include('column "valid_from" does not exist')
        expect(log.string).not_to include('was left unchanged')
      end
    end
  end
end
