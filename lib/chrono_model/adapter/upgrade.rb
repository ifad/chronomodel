# frozen_string_literal: true

module ChronoModel
  class Adapter < ActiveRecord::ConnectionAdapters::PostgreSQLAdapter
    module Upgrade
      def chrono_upgrade!
        chrono_ensure_schemas

        chrono_upgrade_structure!
      end

      private

      # Locate tables needing a structure upgrade
      #
      def chrono_tables_needing_upgrade
        tables = {}

        chrono_tables_metadata.each do |table_name, comment|
          next if table_name.blank?

          metadata = chrono_readable_metadata(comment)
          version = metadata&.[]('chronomodel')

          if metadata.nil?
            tables[table_name] = { version: nil, priority: 'CRITICAL' }
          elsif version != VERSION
            tables[table_name] = { version: version, priority: 'LOW' }
          end
        end

        tables
      end

      # Returns the name of each temporal table with the COMMENT of its public
      # view. Same checks as +is_chrono?+ and +chrono_metadata_for+, but in one
      # query for all tables, because this runs on each new connection.
      #
      # Skips names with dots or quotes: the upgrade writes names unquoted in
      # its SQL, where these would not refer to the same table.
      #
      def chrono_tables_metadata
        select_rows(<<~SQL.squish, 'ChronoModel metadata for temporal tables')
          SELECT t.relname, obj_description(v.oid, 'pg_class')
          FROM pg_class t
          JOIN pg_namespace tn ON tn.oid = t.relnamespace
          JOIN pg_class h ON h.relname = t.relname
          JOIN pg_namespace hn ON hn.oid = h.relnamespace
          LEFT JOIN pg_class v ON v.relname = t.relname
            AND v.relkind IN ('r','v','m','p','f')
            AND pg_table_is_visible(v.oid)
          WHERE tn.nspname = #{quote(TEMPORAL_SCHEMA)}
            AND hn.nspname = #{quote(HISTORY_SCHEMA)}
            AND has_schema_privilege(tn.oid, 'USAGE')
            AND has_schema_privilege(hn.oid, 'USAGE')
            AND t.relkind IN ('r','p')
            AND h.relkind IN ('r','v','m','p','f')
            AND t.relname !~ '[".]'
        SQL
      end

      # Emit a warning about tables needing an upgrade
      #
      def chrono_upgrade_warning
        tables = chrono_tables_needing_upgrade
        upgrade = tables.map do |table, desc|
          "#{table} - priority: #{desc[:priority]}"
        end.join('; ')

        return if upgrade.empty?

        skipped = tables.select { |table_name, desc| chrono_unreadable_current_table?(table_name, desc) }

        if skipped.size < tables.size
          logger.warn 'ChronoModel: There are tables needing a structure upgrade, and ChronoModel structures need to be recreated.'
          logger.warn 'ChronoModel: Please run ChronoModel.upgrade! to attempt the upgrade. If you have dependent database objects'
          logger.warn 'ChronoModel: the upgrade will fail and you have to drop the dependent objects, run .upgrade! and create them'
          logger.warn 'ChronoModel: again. Sorry. Some features or the whole library may not work correctly until upgrade is complete.'
        end

        logger.warn "ChronoModel: Tables pending upgrade: #{upgrade}"

        skipped.each_key do |table_name|
          chrono_warn_unreadable_metadata(table_name)
        end
      end

      # Upgrades existing structure for each table, if required.
      #
      def chrono_upgrade_structure!
        transaction do
          chrono_tables_needing_upgrade.each do |table_name, desc|
            if desc[:priority] == 'CRITICAL'
              if chrono_history_has_validity?(table_name)
                chrono_warn_unreadable_metadata(table_name, skipped: true)
                next
              end

              logger.info "ChronoModel: Upgrading legacy PG 9.0 table #{table_name} to #{VERSION}"
              chrono_upgrade_from_postgres_v90(table_name)
              logger.info "ChronoModel: legacy #{table_name} upgrade complete"
            else
              from = desc[:version].presence || 'metadata without a version'
              logger.info "ChronoModel: upgrading #{table_name} from #{from} to #{VERSION}"
              chrono_public_view_ddl(table_name)
              logger.info "ChronoModel: #{table_name} upgrade complete"
            end
          end
        end
      rescue StandardError => e
        message = "ChronoModel structure upgrade failed: #{e.message}. Please drop dependent objects first and then run ChronoModel.upgrade! again."

        # Quite important, output it also to stderr.
        #
        logger.error message
        warn message
      end

      # A missing, blank or unreadable comment is not metadata. A JSON object
      # is readable even when it has journal options and no chronomodel version.
      #
      def chrono_readable_metadata(comment)
        return if comment.blank?

        metadata = MultiJson.load(comment)
        metadata if metadata.is_a?(Hash)
      rescue MultiJson::ParseError
        nil
      end

      # Current tables already have history.validity. Unreadable metadata on
      # such a table means the view comment was lost, not that the table is
      # legacy.
      #
      def chrono_unreadable_current_table?(table_name, desc)
        desc[:priority] == 'CRITICAL' && chrono_history_has_validity?(table_name)
      end

      def chrono_history_has_validity?(table_name)
        # squish would collapse repeated whitespace inside the quoted table name.
        select_value(<<~SQL, 'ChronoModel history validity').present? # rubocop:disable Rails/SquishedSQLHeredocs
          SELECT 1
          FROM pg_attribute a
          JOIN pg_class c ON c.oid = a.attrelid
          JOIN pg_namespace n ON n.oid = c.relnamespace
          WHERE n.nspname = #{quote(HISTORY_SCHEMA)}
            AND c.relname = #{quote(table_name)}
            AND a.attname = 'validity'
            AND a.attnum > 0
            AND NOT a.attisdropped
        SQL
      end

      def chrono_warn_unreadable_metadata(table_name, skipped: false)
        if skipped
          logger.warn "ChronoModel: #{table_name} has no readable metadata and was left unchanged."
        else
          logger.warn "ChronoModel: #{table_name} has no readable metadata. ChronoModel.upgrade! will skip this table."
        end

        logger.warn "ChronoModel: Restore it with #{chrono_change_table_fix(table_name)}."
      end

      def chrono_change_table_fix(table_name)
        receiver =
          if table_name.match?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)
            ":#{table_name}"
          else
            ":#{table_name.inspect}"
          end

        "change_table #{receiver}, temporal: true, journal: [...] using the original options"
      end

      def chrono_upgrade_from_postgres_v90(table_name)
        # roses are red
        # violets are blue
        # and this is the most boring piece of code ever
        history_table = "#{HISTORY_SCHEMA}.#{table_name}"
        p_pkey = primary_key(table_name)

        execute "ALTER TABLE #{history_table} ADD COLUMN validity tsrange;"
        execute <<~SQL.squish
          UPDATE #{history_table} SET validity = tsrange(valid_from,
              CASE WHEN extract(year from valid_to) = 9999 THEN NULL
                   ELSE valid_to
              END
          );
        SQL

        execute "DROP INDEX #{history_table}_temporal_on_valid_from;"
        execute "DROP INDEX #{history_table}_temporal_on_valid_from_and_valid_to;"
        execute "DROP INDEX #{history_table}_temporal_on_valid_to;"
        execute "DROP INDEX #{history_table}_inherit_pkey"
        execute "DROP INDEX #{history_table}_recorded_at"
        execute "DROP INDEX #{history_table}_instance_history"
        execute "ALTER TABLE #{history_table} DROP CONSTRAINT #{table_name}_valid_from_before_valid_to;"
        execute "ALTER TABLE #{history_table} DROP CONSTRAINT #{table_name}_timeline_consistency;"
        execute "DROP RULE #{table_name}_upd_first ON #{table_name};"
        execute "DROP RULE #{table_name}_upd_next ON #{table_name};"
        execute "DROP RULE #{table_name}_del ON #{table_name};"
        execute "DROP RULE #{table_name}_ins ON #{table_name};"
        execute "DROP TRIGGER history_ins ON #{TEMPORAL_SCHEMA}.#{table_name};"
        execute "DROP FUNCTION #{TEMPORAL_SCHEMA}.#{table_name}_ins();"
        execute "ALTER TABLE #{history_table} DROP COLUMN valid_from;"
        execute "ALTER TABLE #{history_table} DROP COLUMN valid_to;"

        execute 'CREATE EXTENSION IF NOT EXISTS btree_gist;'

        chrono_public_view_ddl(table_name)
        on_history_schema { add_history_validity_constraint(table_name, p_pkey) }
        on_history_schema { chrono_create_history_indexes_for(table_name, p_pkey) }
      end
    end
  end
end
