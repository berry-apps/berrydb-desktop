import BerryDriverKit

/// The words `ValueMask` knows beside the names of the schema. A word that is
/// missing here is left out: the reader then gets `NAME_1` for it, which
/// costs some meaning and gives nothing away.
enum ValueMaskWords {
    private static func set(_ words: String) -> Set<String> { Set(words.split(whereSeparator: \.isWhitespace).map(String.init)) }

    /// Keywords, operators and types of SQL.
    private static let sql = set("""
        abort action add after all alter always analyze and any apply array as asc asof attach auto_increment autoincrement
        backup base before begin between bigint bigserial binary bit blob bool boolean both buffers by bytea cache call
        cascade case cast change char character charset check cidr clob clustered collate column columns comment commit
        concurrently conflict constraint constraints copy costs create cross csv cube current current_date current_time
        current_timestamp current_user cursor cycle data database databases date datetime datetime2 datetimeoffset dec decimal
        declare default deferrable deferred delayed delete delimiter desc describe detach deterministic disable distinct
        distribute do double drop duplicate each else enable enclosed end engine enum escape escaped except exclude exec
        execute exists explain extension extract false fetch fields filter first float float4 float8 following for force
        foreign format from full function generated geography geometry glob global go grant group grouping having header
        high_priority hstore identified identity if ignore ilike image immediate in include increment index indexes inet
        infile information_schema initially inner inout insert instead int int2 int4 int8 integer intersect interval into
        invoker is isnull join json jsonb key keys keyword kill language last lateral leading left level like limit lines
        listen load local lock locked logged login long longblob longtext low_priority match matched materialized maxvalue
        mediumblob mediumint mediumtext merge minus minvalue modify money natural nchar next no nocheck nolock nonclustered
        not nothing notify notnull nowait ntext null nulls numeric nvarchar object of offset on only open option options or
        order ordinality out outer output over overlaps overwrite owner partition password percent pivot plpgsql pragma
        preceding precision prepare primary privileges procedure qualify range read real record recursive references refresh
        regexp reindex release rename repeatable replace replica reset restore restrict return returning returns revoke right
        rlike role rollback rollup row rowid rows rowversion sample savepoint schema schemas select separator sequence serial
        serializable session set share show similar skip smalldatetime smallint smallmoney smallserial some start statement
        stdin stdout stored straight_join strict string table tables tablesample temp temporary terminated text then ties time
        timestamp timestamptz timetz tinyblob tinyint tinytext to top trailing transaction trigger true truncate try_cast
        tsquery tsvector type types unbounded uncommitted union unique uniqueidentifier unknown unlogged unpivot unsigned
        update use user using uuid vacuum validate value values varbinary varchar variadic varying vector verbose view virtual
        volatile when where window with within without work write xml xor year zone
        """)
    /// Beside `SQLBuiltins`.
    private static let functions = set("""
        avg bit_and bit_or bool_and bool_or ceil ceiling char_length charindex choose convert count count_big cume_dist
        datalength dateadd datediff datename datepart day dayofweek eomonth every exp floor getdate getutcdate hour iif
        isjson json_agg json_array_elements json_table json_value len ln localtime localtimestamp log max min minute mod
        month newid now nth_value ntile object_id octet_length openjson patindex percent_rank percentile_cont percentile_disc
        power quotename regexp_like regexp_split_to_table replicate reverse second sign sqrt stddev string_split stuff
        substring sum sysdate sysdatetime to_json to_jsonb translate trunc try_convert variance week
        """)
    /// The shell of MongoDB beside `MongoShellBuiltins`, and what queries of
    /// Elasticsearch and Qdrant are made of, in their exact spelling.
    private static let script = set("""
        add addFields aggs all analyzer any asc avg BinData bool boost boosting bucket bucketAuto cardinality collection
        collections comment concat cond count createIndex date Date date_histogram dayOfMonth db delete delete_by_query deleteMany
        deleteOne desc divide doc document dropIndex elemMatch eq except exists expr facet false fields filter find findOne
        first from function_score fuzzy geo_bounding_box geo_distance geo_radius geoWithin getCollection gt gte has_id
        highlight hint histogram hits id ids ifNull in inc index insertMany insertOne intervals is_empty is_null
        ISODate
        jsonSchema key knn last limit literal lookup lt lte match match_all match_phrase match_phrase_prefix max MaxKey merge
        min min_should_match minimum_should_match MinKey missing mod month multi_match multiply must must_not natural ne near
        nested nested_path new nin null num_candidates NumberDecimal NumberInt NumberLong ObjectId offset op operator options
        order order_by out path payload point points prefix pretty project pull push query query_string query_vector range
        regex regexp replaceOne replaceRoot runCommand sample score_threshold script_score scroll search search_after set
        should show similarity simple_query_string size skip slice sort sortByCount source subtract sum switch term terms
        terms_set text timestamp Timestamp toDate toInt toArray top top_hits topk toString track_total_hits true type undefined unset
        unwind update updateMany updateOne upsert use uuid UUID value values values_count vector vectors where wildcard
        with_payload with_vector with_vectors year
        """)

    /// What the language itself has.
    static func words(of language: ValueMask.Language) -> Set<String> {
        switch language {
        case .sql(let driver):
            sql.union(functions).union((driver.map(SQLBuiltins.functions) ?? []).map { $0.lowercased() })
        case .script:
            script.union(MongoShellBuiltins.methods.map(\.name) + MongoShellBuiltins.allOperators)
        }
    }

    /// What servers and drivers write around names and values. Not in here:
    /// words that are also names of people, such as "will" and "mark", apart
    /// from the "long" of data that is too long.
    static let messages = set("""
        a aborted access add after aggregate aggregates aggregation ago alias aliases allow allowed already ambiguous an another api
        appear are argument arguments array as assign assigned associated at attempt attempted attribute authorized available
        b be because been begins belongs binding body bound built but by bytes call called can cannot cant casts changed
        characters child class clause clauses clustered code collation collection collections column columns comma command compatible compile
        compiled composite conflict conflicted conflicting conflicts connection consider constraint contain contained contains context conversion convert
        converted converting copy correct corresponds could count create created currently cursor cyclic data database deadlock
        deadlocked defined definition delete denied dependent depends detail did different dimension dimensions directly
        directory disk divide division document documents does doesn dup duplicate duplicated e11000 either element elements
        empty encoding encountered enough entry equal err error errors evaluating exact exceeded exceeds exception exist
        existing exists expect expected expecting expects explicit expression expressions fail failed failing fails failure
        field fields file filter find finished follow for foreign format found function functionally functions given got grouped has
        have hint http id identifier if illegal immediately implicit implicitly import in incompatible incorrect index
        index_not_found_exception input insert inside instead insufficient integrity interrupted invalid is isn it items its
        json_parse_exception key kind large latin1 length less like limit line list location lock long longer lossy malformed manual
        many map mapper_parsing_exception mapping mariadb match matches matching maximum maybe mean meant method might
        mismatch mismatched missing more most multiple must mysql name named names near need needs neither nested no nonaggregated
        nonexistent nor not null nullable number numbers numeric object occurred of old on once one only operand operands
        operation operator operators or other out outside overflow own packet parameter parameters parent parse parser parsing
        parsing_exception part path pattern perform perhaps permission permitted plan please point position possible present
        postgresql prevented preview previous privilege problem procedure process properties property provided pushed query
        query_shard_exception quoted reached read reading reason received recognized reference referenced references
        referencing regular related relation request requested require required requires reserved resolved resource result
        results return returned returning returns right root row rows rule running s same scalar schema search see separate
        server set shape should side single size some something specified specify sql sqlite sqlstate stage start starts state
        statement still stopped string strings subquery such supplied support supported symbol syntax system t table tables target
        terminated than that the there these they this timeout times to token too transaction transition trigger truncated try
        type types unable unclosed undeclared undefined unexpected unique unit unknown unquoted unrecognized unresolved
        unsupported unterminated update updated updating upstream use used using utf8 utf8mb4 utf8mb4_0900_ai_ci valid value
        values variable variables vector version view violated violates violation was were which while with within would write
        wrong x_content_parse_exception you your zero
        """)
}
