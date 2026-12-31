# frozen_string_literal: true

module ChronoModel
  module TimeMachine
    module Timeline
      # Returns an Array of unique UTC timestamps for which at least an
      # history record exists. Takes temporal associations into account.
      #
      def timeline(record = nil, options = {})
        rid =
          if record
            if record.respond_to?(:rid)
              record.rid
            else
              record.id
            end
          end

        assocs =
          if options.key?(:with)
            timeline_associations_from(options[:with])
          else
            timeline_associations
          end

        # Each association is joined under its own alias, as two of them can
        # use the same table, or the table of this model
        join_aliases = Array.new(assocs.size) { |index| connection.quote_table_name("timeline_#{index}") }
        fields = timeline_fields(join_aliases)

        return [] if fields.empty?

        relation = except(:order)
                   .select("DISTINCT UNNEST(ARRAY[#{fields.join(',')}]) AS ts")

        if assocs.present?
          assocs.zip(join_aliases).each do |ass, join_alias|
            association_quoted_table_name = connection.quote_table_name(ass.table_name)
            # `join` first, then use `where`s
            relation =
              if ass.belongs_to?
                relation.joins("LEFT JOIN #{association_quoted_table_name} AS #{join_alias} ON #{join_alias}.#{ass.association_primary_key} = #{quoted_table_name}.#{ass.foreign_key}")
              else
                relation.joins("LEFT JOIN #{association_quoted_table_name} AS #{join_alias} ON #{join_alias}.#{ass.foreign_key} = #{quoted_table_name}.#{timeline_primary_key}")
              end
          end
        end

        relation_order =
          if options[:reverse]
            'DESC'
          else
            'ASC'
          end

        relation = relation.order("ts #{relation_order}")

        relation = relation.from("public.#{quoted_table_name}") unless chrono?
        relation = relation.where(id: rid) if rid

        sql = "SELECT ts FROM (#{relation.to_sql}) AS foo WHERE ts IS NOT NULL"

        if options.key?(:before)
          sql << " AND ts < '#{Conversions.time_to_utc_string(options[:before])}'"
        end

        if options.key?(:after)
          sql << " AND ts > '#{Conversions.time_to_utc_string(options[:after])}'"
        end

        # Only a non-temporal model needs this limit: the timestamps of a temporal
        # one never fall outside its versions
        sql << ' AND ts < NOW()' if rid && !options[:with] && !chrono?

        sql << " LIMIT #{options[:limit].to_i}" if options.key?(:limit)

        connection.on_schema(Adapter::HISTORY_SCHEMA) do
          connection.select_values(sql, "#{name} periods")
        end
      end

      def has_timeline(options)
        options.assert_valid_keys(:with)

        timeline_associations_from(options[:with]).tap do |assocs|
          timeline_associations.concat assocs
        end
      end

      def timeline_associations
        @timeline_associations ||= []
      end

      def timeline_associations_from(names)
        Array.wrap(names).map do |name|
          reflect_on_association(name) or raise ArgumentError,
                                                "No association found for name `#{name}'"
        end
      end

      def quoted_history_fields
        @quoted_history_fields ||= begin
          validity = "#{quoted_table_name}.#{connection.quote_column_name('validity')}"

          %w[lower upper].map! { |func| "#{func}(#{validity})" }
        end
      end

      private

      # The primary key of a history model is `hid` inside +with_hid_pkey+
      def timeline_primary_key
        try(:history?) ? superclass.primary_key : primary_key
      end

      # The bounds of the validity of this model, when temporal, and of each
      # joined association, read from its alias. When this model is temporal, an
      # association counts only during the validity of the version it is joined to
      def timeline_fields(join_aliases)
        temporal = chrono?
        fields = []
        fields.concat(quoted_history_fields) if temporal

        join_aliases.each do |join_alias|
          validity = "#{join_alias}.validity"
          validity += " * #{quoted_table_name}.validity" if temporal

          fields.push("lower(#{validity})", "upper(#{validity})")
        end

        fields
      end
    end
  end
end
