import BerryDriverKit

/// The words `ValueMask` leaves in a text wherever they stand. A word that is
/// missing here is taken for a value: the reader then gets `VALUE_1` for it,
/// which costs some meaning and gives nothing away.
enum ValueMaskWords {
    private static func set(_ words: String) -> Set<String> { Set(words.split(whereSeparator: \.isWhitespace).map(String.init)) }

    /// Kept also where a value belongs, as after `=`: nobody means a value by
    /// them.
    static let reserved = set("""
        all and any array as asc between by case cast current_date current_time current_timestamp current_user default delete desc
        distinct else end escape except exists false fetch for from full group having in inner insert intersect interval into is
        join left like limit not null offset on or order outer over partition returning right row select set some then to true union
        unknown update using values when where with
        """)
    /// What else a statement is made of. Not kept as an operand, where
    /// `Grant` can be a name of somebody.
    private static let others = set("""
        abort action add after alter always analyze apply asof auto_increment autoincrement base before begin both buffers cache
        call cascade change character charset check clustered collate column columns comment commit concurrently conflict constraint
        constraints costs create cross cube current cursor cycle data database databases declare deferrable deferred delayed
        describe deterministic disable distribute do drop duplicate each enable engine exclude exec execute explain extension
        extract filter first following force foreign format function generated glob global go grant grouping high_priority identified
        identity if ignore ilike immediate include increment index indexes initially inout instead invoker isnull key keys language last
        lateral leading level listen local lock locked logged login low_priority match matched materialized maxvalue merge minus
        minvalue modify natural next no nocheck nolock nonclustered nothing notify notnull nowait nulls of only open option options
        ordinality out output overlaps overwrite owner password percent pivot plpgsql pragma preceding prepare primary privileges
        procedure qualify range read recursive references refresh regexp reindex release rename repeatable replace replica reset
        restrict return returns revoke rlike role rollback rollup rowid rows sample savepoint schema schemas separator sequence
        serializable session share show similar skip start statement stored straight_join strict table tables tablesample temp
        temporary ties top trailing transaction trigger truncate try_cast unbounded uncommitted unique unlogged unpivot use user
        vacuum validate variadic verbose view virtual volatile window within without work write xor zone
        """)
    /// Names of types. With a number in brackets behind them that is a length.
    static let types = set("""
        bigint bigserial binary bit blob bool boolean bytea char character cidr clob date datetime datetime2 datetimeoffset dec
        decimal double enum float float4 float8 geography geometry hstore image inet int int2 int4 int8 integer json jsonb keyword
        long longblob longtext mediumblob mediumint mediumtext money nchar ntext numeric nvarchar object precision real record
        rowversion serial smalldatetime smallint smallmoney smallserial string text time timestamp timestamptz timetz tinyblob
        tinyint tinytext tsquery tsvector uniqueidentifier unsigned uuid varbinary varchar varying vector xml year
        """)
    /// Kept with a bracket behind them, beside `SQLBuiltins`.
    private static let functions = set("""
        avg bit_and bit_or bool_and bool_or ceil ceiling char_length charindex choose convert count count_big cume_dist datalength
        dateadd datediff datename datepart day dayofweek eomonth every exp floor getdate getutcdate hour iif index isjson isnull
        json_agg json_array_elements json_table json_value len ln localtime localtimestamp log max min minute mod month newid now
        nth_value ntile object_id octet_length openjson patindex percent_rank percentile_cont percentile_disc power quotename
        regexp_like regexp_split_to_table replicate reverse second sign sqrt stddev string_split stuff substring sum sysdate
        sysdatetime to_json to_jsonb translate trunc try_convert variance week year
        """)

    static let keywords = reserved.union(others).union(types)

    /// What can stand between a word that announces a name and the name.
    static let beforeNames = set("""
        check column concurrently constraint foreign if index key lateral only primary recursive table top unique
        """)

    static func functions(for driver: DriverID?) -> Set<String> {
        functions.union((driver.map(SQLBuiltins.functions) ?? []).map { $0.lowercased() })
    }

    /// The shell of MongoDB, with the constructors of its values.
    static let script = set("""
        bindata date db false isodate maxkey minkey new null numberdecimal numberint numberlong objectid regexp timestamp true
        undefined uuid
        """)

    /// What servers and drivers write around names and values. Not in here:
    /// words that are also names of people, such as "will" and "mark".
    static let messages = set("""
        a aborted access aggregate aggregates aggregation ago alias aliases allowed already ambiguous an another api are argument
        arguments array assign assigned associated at attempt attempted attribute authorized available b be because been belongs
        binding body bound but bytes call called can cannot cant changed characters child class clause clustered code collation
        collection collections comma command compatible composite conflicting conflicts connection contain contained contains
        context conversion convert converted converting copy correct corresponds could count create created currently cursor cyclic
        data deadlock deadlocked defined definition delete denied depends detail did different dimension dimensions directly disk
        divide division document documents does doesn dup duplicate duplicated e11000 either element elements empty encoding
        encountered enough entry equal err error errors evaluating exact exceeded exceeds exception exist existing exists expect
        expected expecting expects explicit expression expressions fail failed failing fails failure field fields file filter find
        finished follow format found function functions given got grouped has have hint http id identifier illegal immediately
        implicit implicitly import incompatible incorrect index index_not_found_exception input inside instead insufficient
        integrity interrupted invalid it items its json_parse_exception kind large latin1 length less like limit line list location
        lock longer lossy malformed manual many map mapper_parsing_exception mapping mariadb match matches matching maximum maybe
        meant method mismatch mismatched missing more most multiple must mysql name named names near needs neither nested no
        nonexistent nor not null nullable number numbers numeric object occurred of old once one only operand operands operation
        operator operators or other out outside overflow own packet parameter parameters parent parse parser parsing
        parsing_exception part path pattern perform perhaps permission permitted plan please point position possible postgresql
        prevented preview previous privilege problem procedure process properties property provided pushed query
        query_shard_exception reached read reason received reference referenced references referencing regular related relation
        request requested require required requires reserved resolved resource result results return returned returning returns
        right root row rows rule running s same scalar schema search see server set shape should side single size some something
        specified specify sql sqlite sqlstate stage start state statement still string strings subquery such supplied support
        supported syntax system t table tables target terminated than that the there these they this timeout times to token too
        transaction transition trigger truncated try type types unable unclosed undeclared undefined unexpected unique unknown
        unrecognized unsupported unterminated update updated updating upstream use used using utf8 utf8mb4 utf8mb4_0900_ai_ci valid
        value values variable variables vector version view violated violates violation was were which while with within would write
        wrong x_content_parse_exception you your zero
        """)
    /// Names of queries and stages, which an error lists as what was meant.
    static let queries = set("""
        addfields aggs bool boosting bucket deletemany deleteone exists filter find findone fuzzy geo_distance hits ids insertmany
        insertone intervals knn lookup match match_all match_phrase match_phrase_prefix multi_match must must_not nested points
        prefix project query_string replaceone scroll should simple_query_string sort term terms terms_set unwind updatemany
        updateone upsert wildcard
        """)
}
