import BerryDriverKit

/// The commands the console knows: what each does and what it takes.
///
/// Written from the command reference of Valkey (https://valkey.io/commands/)
/// and Redis (https://redis.io/docs/latest/commands/). A command that is
/// missing here, such as one of a module, counts as a write.
public struct KeyValueCommandInfo: Sendable {
    enum Kind: Character {
        case read = "R"
        case insert = "A"
        case update = "U"
        /// Removes a part of a value.
        case remove = "D"
        /// Deletes the keys it names, or lets one expire.
        case dropKeys = "K"
        case dropKey = "T"
        /// Deletes stored code.
        case dropCode = "L"
        case emptyDatabase = "F"
        /// Removes or replaces the keys of all databases, whichever is chosen.
        case emptyServer = "W"
        case swapDatabases = "V"
        case clearRecords = "C"
        case server = "S"
        case endSession = "E"
        /// Ends the server, or lets a replica take over.
        case stopServer = "H"
        case privilege = "P"
        case dropAccounts = "X"
        case procedure = "J"
        case transaction = "M"
        case ownSession = "O"
        /// Changes how the server answers on the connection, or ends it, so
        /// that the console could not read the next reply.
        case takesConnection = "N"
    }

    /// In capitals, with the subcommand of the ones that have some.
    public let name: String
    public let syntax: String
    let kind: Kind
    /// Whether the server may answer only once something happens elsewhere.
    public let waits: Bool

    public static let all: [KeyValueCommandInfo] = table.split(separator: "\n").map { line in
        let kind = Kind(rawValue: line.first!)!
        let waits = line.dropFirst().first == "*"
        let words = line.dropFirst(waits ? 3 : 2).split(separator: " ", omittingEmptySubsequences: true)
        // The first `|` stands between the name and the arguments.
        let count = words.prefix { $0 != "|" }.count
        return KeyValueCommandInfo(
            name: words.prefix(count).joined(separator: " "), syntax: words.dropFirst(count + 1).joined(separator: " "),
            kind: kind, waits: waits
        )
    }

    private static let byName = Dictionary(all.map { ($0.name, $0) }) { first, _ in first }

    /// Longest name first: `CLIENT LIST` before `CLIENT`.
    public static func info(for arguments: [KeyValueBytes]) -> KeyValueCommandInfo? {
        let words = arguments.prefix(2).map { $0.text?.uppercased() ?? "" }
        guard let first = words.first else { return nil }
        if words.count == 2, let known = byName[first + " " + words[1]] { return known }
        return byName[first]
    }

    /// The commands whose names start as `text` does.
    public static func completions(of text: String) -> [KeyValueCommandInfo] {
        let start = text.uppercased()
        return start.isEmpty ? [] : all.filter { $0.name.hasPrefix(start) }
    }

    private static let table = """
    R GET | key
    R MGET | key [key …]
    R GETRANGE | key start end
    R SUBSTR | key start end
    R STRLEN | key
    R LCS | key1 key2 [LEN] [IDX] [MINMATCHLEN n] [WITHMATCHLEN]
    U SET | key value [NX | XX] [GET] [EX seconds | PX milliseconds | EXAT time | PXAT time | KEEPTTL]
    U SETEX | key seconds value
    U PSETEX | key milliseconds value
    A SETNX | key value
    U MSET | key value [key value …]
    A MSETNX | key value [key value …]
    U GETSET | key value
    K GETDEL | key
    U GETEX | key [EX seconds | PX milliseconds | EXAT time | PXAT time | PERSIST]
    U APPEND | key value
    U SETRANGE | key offset value
    U INCR | key
    U INCRBY | key increment
    U INCRBYFLOAT | key increment
    U DECR | key
    U DECRBY | key decrement
    R GETBIT | key offset
    R BITCOUNT | key [start end [BYTE | BIT]]
    R BITPOS | key bit [start [end [BYTE | BIT]]]
    U SETBIT | key offset value
    U BITOP | operation destkey key [key …]
    U BITFIELD | key [GET encoding offset] [SET encoding offset value] [INCRBY encoding offset increment]
    R BITFIELD_RO | key [GET encoding offset …]
    R HGET | key field
    R HMGET | key field [field …]
    R HGETALL | key
    R HKEYS | key
    R HVALS | key
    R HLEN | key
    R HEXISTS | key field
    R HSTRLEN | key field
    R HRANDFIELD | key [count [WITHVALUES]]
    R HSCAN | key cursor [MATCH pattern] [COUNT count] [NOVALUES]
    U HSET | key field value [field value …]
    U HMSET | key field value [field value …]
    A HSETNX | key field value
    U HINCRBY | key field increment
    U HINCRBYFLOAT | key field increment
    D HDEL | key field [field …]
    D HGETDEL | key FIELDS count field [field …]
    U HGETEX | key [EX seconds | PX milliseconds | PERSIST] FIELDS count field [field …]
    U HSETEX | key [EX seconds | PX milliseconds | KEEPTTL] FIELDS count field value [field value …]
    D HEXPIRE | key seconds [NX | XX | GT | LT] FIELDS count field [field …]
    D HPEXPIRE | key milliseconds [NX | XX | GT | LT] FIELDS count field [field …]
    D HEXPIREAT | key time [NX | XX | GT | LT] FIELDS count field [field …]
    D HPEXPIREAT | key time [NX | XX | GT | LT] FIELDS count field [field …]
    U HPERSIST | key FIELDS count field [field …]
    R HTTL | key FIELDS count field [field …]
    R HPTTL | key FIELDS count field [field …]
    R HEXPIRETIME | key FIELDS count field [field …]
    R HPEXPIRETIME | key FIELDS count field [field …]
    R LRANGE | key start stop
    R LLEN | key
    R LINDEX | key index
    R LPOS | key element [RANK rank] [COUNT count] [MAXLEN length]
    A LPUSH | key element [element …]
    A RPUSH | key element [element …]
    A LPUSHX | key element [element …]
    A RPUSHX | key element [element …]
    A LINSERT | key BEFORE | AFTER pivot element
    U LSET | key index element
    D LPOP | key [count]
    D RPOP | key [count]
    D LMPOP | count key [key …] LEFT | RIGHT [COUNT count]
    D LREM | key count element
    D LTRIM | key start stop
    U LMOVE | source destination LEFT | RIGHT LEFT | RIGHT
    U RPOPLPUSH | source destination
    D* BLPOP | key [key …] timeout
    D* BRPOP | key [key …] timeout
    D* BLMPOP | timeout count key [key …] LEFT | RIGHT [COUNT count]
    U* BLMOVE | source destination LEFT | RIGHT LEFT | RIGHT timeout
    U* BRPOPLPUSH | source destination timeout
    R SMEMBERS | key
    R SCARD | key
    R SISMEMBER | key member
    R SMISMEMBER | key member [member …]
    R SRANDMEMBER | key [count]
    R SSCAN | key cursor [MATCH pattern] [COUNT count]
    R SDIFF | key [key …]
    R SINTER | key [key …]
    R SINTERCARD | count key [key …] [LIMIT limit]
    R SUNION | key [key …]
    A SADD | key member [member …]
    D SREM | key member [member …]
    D SPOP | key [count]
    U SMOVE | source destination member
    U SDIFFSTORE | destination key [key …]
    U SINTERSTORE | destination key [key …]
    U SUNIONSTORE | destination key [key …]
    R ZRANGE | key start stop [BYSCORE | BYLEX] [REV] [LIMIT offset count] [WITHSCORES]
    R ZRANGEBYSCORE | key min max [WITHSCORES] [LIMIT offset count]
    R ZRANGEBYLEX | key min max [LIMIT offset count]
    R ZREVRANGE | key start stop [WITHSCORES]
    R ZREVRANGEBYSCORE | key max min [WITHSCORES] [LIMIT offset count]
    R ZREVRANGEBYLEX | key max min [LIMIT offset count]
    R ZCARD | key
    R ZCOUNT | key min max
    R ZLEXCOUNT | key min max
    R ZSCORE | key member
    R ZMSCORE | key member [member …]
    R ZRANK | key member [WITHSCORE]
    R ZREVRANK | key member [WITHSCORE]
    R ZRANDMEMBER | key [count [WITHSCORES]]
    R ZSCAN | key cursor [MATCH pattern] [COUNT count]
    R ZDIFF | count key [key …] [WITHSCORES]
    R ZINTER | count key [key …] [WEIGHTS weight …] [AGGREGATE SUM | MIN | MAX] [WITHSCORES]
    R ZINTERCARD | count key [key …] [LIMIT limit]
    R ZUNION | count key [key …] [WEIGHTS weight …] [AGGREGATE SUM | MIN | MAX] [WITHSCORES]
    U ZADD | key [NX | XX] [GT | LT] [CH] [INCR] score member [score member …]
    U ZINCRBY | key increment member
    D ZREM | key member [member …]
    D ZREMRANGEBYRANK | key start stop
    D ZREMRANGEBYSCORE | key min max
    D ZREMRANGEBYLEX | key min max
    D ZPOPMIN | key [count]
    D ZPOPMAX | key [count]
    D ZMPOP | count key [key …] MIN | MAX [COUNT count]
    D* BZPOPMIN | key [key …] timeout
    D* BZPOPMAX | key [key …] timeout
    D* BZMPOP | timeout count key [key …] MIN | MAX [COUNT count]
    U ZRANGESTORE | destination source min max [BYSCORE | BYLEX] [REV] [LIMIT offset count]
    U ZDIFFSTORE | destination count key [key …]
    U ZINTERSTORE | destination count key [key …] [WEIGHTS weight …] [AGGREGATE SUM | MIN | MAX]
    U ZUNIONSTORE | destination count key [key …] [WEIGHTS weight …] [AGGREGATE SUM | MIN | MAX]
    R XRANGE | key start end [COUNT count]
    R XREVRANGE | key end start [COUNT count]
    R XLEN | key
    R* XREAD | [COUNT count] [BLOCK milliseconds] STREAMS key [key …] id [id …]
    R XPENDING | key group [[IDLE time] start end count [consumer]]
    R XINFO | STREAM | GROUPS | CONSUMERS key [group]
    A XADD | key [NOMKSTREAM] [MAXLEN | MINID [= | ~] threshold] * | id field value [field value …]
    D XDEL | key id [id …]
    D XTRIM | key MAXLEN | MINID [= | ~] threshold
    U* XREADGROUP | GROUP group consumer [COUNT count] [BLOCK milliseconds] [NOACK] STREAMS key [key …] id [id …]
    U XACK | key group id [id …]
    U XCLAIM | key group consumer time id [id …]
    U XAUTOCLAIM | key group consumer time start [COUNT count] [JUSTID]
    U XSETID | key id
    U XGROUP | CREATE | SETID | CREATECONSUMER key group …
    D XGROUP DESTROY | key group
    D XGROUP DELCONSUMER | key group consumer
    A PFADD | key [element …]
    R PFCOUNT | key [key …]
    U PFMERGE | destkey [sourcekey …]
    A GEOADD | key [NX | XX] [CH] longitude latitude member […]
    R GEODIST | key member1 member2 [M | KM | FT | MI]
    R GEOHASH | key [member …]
    R GEOPOS | key [member …]
    R GEOSEARCH | key FROMMEMBER member | FROMLONLAT longitude latitude BYRADIUS radius M | BYBOX width height M
    U GEOSEARCHSTORE | destination source FROMMEMBER member BYRADIUS radius M
    U GEORADIUS | key longitude latitude radius M [STORE key]
    U GEORADIUSBYMEMBER | key member radius M [STORE key]
    R GEORADIUS_RO | key longitude latitude radius M
    R GEORADIUSBYMEMBER_RO | key member radius M
    R KEYS | pattern
    R SCAN | cursor [MATCH pattern] [COUNT count] [TYPE type]
    R EXISTS | key [key …]
    R TYPE | key
    R TTL | key
    R PTTL | key
    R EXPIRETIME | key
    R PEXPIRETIME | key
    R RANDOMKEY
    R DUMP | key
    R TOUCH | key [key …]
    R OBJECT | ENCODING | FREQ | IDLETIME | REFCOUNT key
    K DEL | key [key …]
    K UNLINK | key [key …]
    K DELIFEQ | key value
    T EXPIRE | key seconds [NX | XX | GT | LT]
    T PEXPIRE | key milliseconds [NX | XX | GT | LT]
    T EXPIREAT | key time [NX | XX | GT | LT]
    T PEXPIREAT | key time [NX | XX | GT | LT]
    U PERSIST | key
    U RENAME | key newkey
    U RENAMENX | key newkey
    U COPY | source destination [DB database] [REPLACE]
    U MOVE | key database
    U RESTORE | key ttl value [REPLACE] [ABSTTL]
    U SORT | key [BY pattern] [LIMIT offset count] [GET pattern …] [ASC | DESC] [ALPHA] [STORE destination]
    R SORT_RO | key [BY pattern] [LIMIT offset count] [GET pattern …] [ASC | DESC] [ALPHA]
    U MIGRATE | host port key | "" database timeout [COPY] [REPLACE] [AUTH password | AUTH2 user password] [KEYS key …]
    V SWAPDB | database1 database2
    F FLUSHDB | [ASYNC | SYNC]
    W FLUSHALL | [ASYNC | SYNC]
    J EVAL | script count [key …] [argument …]
    J EVALSHA | sha1 count [key …] [argument …]
    J FCALL | function count [key …] [argument …]
    R EVAL_RO | script count [key …] [argument …]
    R EVALSHA_RO | sha1 count [key …] [argument …]
    R FCALL_RO | function count [key …] [argument …]
    R SCRIPT EXISTS | sha1 [sha1 …]
    R SCRIPT SHOW | sha1
    S SCRIPT LOAD | script
    S SCRIPT KILL
    L SCRIPT FLUSH | [ASYNC | SYNC]
    R FUNCTION LIST | [LIBRARYNAME pattern] [WITHCODE]
    R FUNCTION STATS
    R FUNCTION DUMP
    S FUNCTION LOAD | [REPLACE] code
    S FUNCTION KILL
    S FUNCTION RESTORE | payload [FLUSH | APPEND | REPLACE]
    L FUNCTION DELETE | library
    L FUNCTION FLUSH | [ASYNC | SYNC]
    M MULTI
    M EXEC
    M DISCARD
    M WATCH | key [key …]
    M UNWATCH
    O SELECT | database
    O AUTH | [user] password
    O READONLY
    O READWRITE
    O ASKING
    R PING | [message]
    R ECHO | message
    R TIME
    R DBSIZE
    R LASTSAVE
    R ROLE
    R LOLWUT | [VERSION version]
    R INFO | [section …]
    R COMMAND
    R COMMAND COUNT
    R COMMAND DOCS | [command …]
    R COMMAND INFO | [command …]
    R COMMAND LIST | [FILTERBY MODULE | ACLCAT | PATTERN name]
    R COMMAND GETKEYS | command [argument …]
    R MEMORY USAGE | key [SAMPLES count]
    R MEMORY STATS
    R MEMORY DOCTOR
    R MEMORY MALLOC-STATS
    S MEMORY PURGE
    R LATENCY LATEST
    R LATENCY DOCTOR
    R LATENCY HISTORY | event
    R LATENCY GRAPH | event
    R LATENCY HISTOGRAM | [command …]
    C LATENCY RESET | [event …]
    R SLOWLOG GET | [count]
    R SLOWLOG LEN
    C SLOWLOG RESET
    R COMMANDLOG GET | count type
    R COMMANDLOG LEN | type
    C COMMANDLOG RESET | type
    R CONFIG GET | parameter [parameter …]
    S CONFIG SET | parameter value [parameter value …]
    S CONFIG REWRITE
    C CONFIG RESETSTAT
    R CLIENT ID
    R CLIENT INFO
    R CLIENT LIST | [TYPE type] [ID id …]
    R CLIENT GETNAME
    R CLIENT GETREDIR
    R CLIENT TRACKINGINFO
    O CLIENT SETNAME | name
    O CLIENT SETINFO | LIB-NAME name | LIB-VER version
    O CLIENT NO-EVICT | ON | OFF
    O CLIENT NO-TOUCH | ON | OFF
    S CLIENT PAUSE | milliseconds [WRITE | ALL]
    S CLIENT UNPAUSE
    E CLIENT KILL | address | [ID id] [TYPE type] [USER user] [ADDR address] [SKIPME YES | NO]
    E CLIENT UNBLOCK | id [TIMEOUT | ERROR]
    N CLIENT REPLY | ON | OFF | SKIP
    N CLIENT TRACKING | ON | OFF
    N CLIENT CACHING | YES | NO
    R ACL LIST
    R ACL USERS
    R ACL GETUSER | user
    R ACL WHOAMI
    R ACL CAT | [category]
    R ACL GENPASS | [bits]
    R ACL LOG | [count]
    R ACL DRYRUN | user command [argument …]
    P ACL SETUSER | user [rule …]
    P ACL LOAD
    P ACL SAVE
    X ACL DELUSER | user [user …]
    R CLUSTER INFO
    R CLUSTER NODES
    R CLUSTER SLOTS
    R CLUSTER SHARDS
    R CLUSTER LINKS
    R CLUSTER MYID
    R CLUSTER REPLICAS | node
    R CLUSTER KEYSLOT | key
    R CLUSTER COUNTKEYSINSLOT | slot
    R CLUSTER GETKEYSINSLOT | slot count
    W CLUSTER RESET | [HARD | SOFT]
    R MODULE LIST
    S MODULE LOAD | path [argument …]
    S MODULE UNLOAD | name
    S PUBLISH | channel message
    S SPUBLISH | channel message
    R PUBSUB CHANNELS | [pattern]
    R PUBSUB NUMSUB | [channel …]
    R PUBSUB NUMPAT
    R* WAIT | replicas timeout
    R* WAITAOF | local replicas timeout
    S SAVE
    S BGSAVE | [SCHEDULE]
    S BGREWRITEAOF
    W REPLICAOF | host port | NO ONE
    W SLAVEOF | host port | NO ONE
    H FAILOVER | [TO host port [FORCE]] [ABORT] [TIMEOUT milliseconds]
    H SHUTDOWN | [NOSAVE | SAVE] [NOW] [FORCE] [ABORT]
    N SUBSCRIBE | channel [channel …]
    N PSUBSCRIBE | pattern [pattern …]
    N SSUBSCRIBE | channel [channel …]
    N UNSUBSCRIBE | [channel …]
    N PUNSUBSCRIBE | [pattern …]
    N SUNSUBSCRIBE | [channel …]
    N MONITOR
    N SCRIPT DEBUG | YES | SYNC | NO
    N SYNC
    N PSYNC | id offset
    N REPLCONF
    N HELLO | [version [AUTH user password] [SETNAME name]]
    N RESET
    N QUIT
    """
}
