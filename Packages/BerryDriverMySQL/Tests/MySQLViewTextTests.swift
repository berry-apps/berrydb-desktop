import BerryDriverKit
import Testing

@testable import BerryDriverMySQL

@Suite("Tables in the text of a MySQL view")
struct MySQLViewTextTests {
    private func sources(_ text: String) -> Set<String>? {
        MySQLViewText.sources(of: text).map { Set($0.map { "\($0.database ?? "").\($0.name)" }) }
    }

    @Test(arguments: [
        ("select `s`.`t`.`id` AS `id` from `s`.`t`", ["s.t"]),
        ("select `o`.`id` AS `id` from ((`s`.`orders` `o` join `s`.`lines` `l` on((`o`.`id` = `l`.`order_id`))) left join `x`.`p` on((`x`.`p`.`id` = `l`.`p`)))",
         ["s.orders", "s.lines", "x.p"]),
        ("select 1 AS `1`", []),
        ("select `d`.`n` AS `n` from (select count(0) AS `n` from `s`.`t` where (`s`.`t`.`a` in (1,2,3))) `d`", ["s.t"]),
        ("select `s`.`t`.`id` AS `id` from `s`.`t` where exists(select 1 from `s`.`u` where (`s`.`u`.`t` = `s`.`t`.`id`)) union select `s`.`v`.`id` AS `id` from `s`.`v`",
         ["s.t", "s.u", "s.v"]),
        ("with recursive `c` (`a`,`b`) as (select `s`.`t`.`a` AS `a`,1 AS `1` from `s`.`t`), `e` as (select 1 AS `1`) select `c`.`a` AS `a` from (`c` join `e`)",
         ["s.t"]),
        ("select extract(year from `s`.`t`.`d`) AS `y`,trim(leading 'from `a`.`b`' from `s`.`t`.`x`) AS `x` from `s`.`t` group by `s`.`t`.`a`,`s`.`t`.`b` with rollup",
         ["s.t"]),
        (#"select 'it\'s, ``' AS `q`,`a``b`.`c.d`.`x` AS `x` from `a``b`.`c.d` order by `a``b`.`c.d`.`x`,2 limit 1,2"#, ["a`b.c.d"]),
        ("select `j`.`x` AS `x` from (`s`.`t` join json_table(`s`.`t`.`doc`,'$[*]' columns (`x` int path '$.x', `y` int path '$.y')) `j`)", ["s.t"]),
        ("select `s`.`t`.`id` AS `id` from `s`.`t` use index (`a`,`b`)", ["s.t"]),
        ("select `s`.`t`.`a` is distinct from `s`.`t`.`b` AS `d` from `s`.`t`", ["s.t"]),
        ("select `a`.`id` AS `id` from `s`.`a`, `s`.`b`", ["s.a", "s.b"]),
        ("select `s`.`t`.`a` AS `a`,row_number() OVER (PARTITION BY `s`.`t`.`b` ORDER BY `s`.`t`.`c`,`s`.`t`.`d` ) AS `n` from `s`.`t`", ["s.t"]),
        // The next two are what MariaDB 11.8.10 and 13.1.2 return.
        ("with t as (select `recent`.`id` AS `id` from `s`.`recent`), u(`n`) as (select count(0) AS `n` from `s`.`odd``na.me`)select `t`.`id` AS `id` from ((`t` join `u`) left join (select `s`.`orders`.`id` AS `id` from `s`.`orders` union select `recent`.`id` AS `id` from `s`.`recent`) `d` on(`d`.`id` = `t`.`id`)) where exists(select 1 from `s2`.`orders` `x` where `x`.`id` = `t`.`id` limit 1) order by `t`.`id`,`u`.`n` limit 3",
         ["s.recent", "s.odd`na.me", "s.orders", "s2.orders"]),
        ("select `z`.`n` AS `n` from (with q as (select `s`.`orders`.`id` AS `n` from `s`.`orders`)select `q`.`n` AS `n` from `q` `q2` join `q`) `z`",
         ["s.orders"]),
        // The name of a common table in another case than its use.
        ("with recursive Up(`n`) as (select 1 AS `n` union all select `up`.`n` + 1 AS `n+1` from `up`)select `up`.`n` AS `n` from (`up` join `s2`.`orders`)",
         ["s2.orders"]),
    ] as [(String, [String])])
    func everyTableIsFound(text: String, expected: [String]) {
        #expect(sources(text) == Set(expected))
    }

    /// A list that might lack a table is not given at all.
    @Test(arguments: [
        "", "select `t`.`id` AS `id` from `t`", "select 1 from some_function(1)", #"select 1 from "s"."t""#,
        "select 1 from `s`.`t` where `a` = 'x", "select 1 from (`s`.`t`", "select 1 from", "select 1 from `s`.`t`)",
        // MariaDB, with common tables called "a b" and "c`d".
        "with a b as (select 1 AS `one`), orders as (select 2 AS `two`)select `a b`.`one` AS `one` from `a b` join `orders`",
        "with recursive c`d(`n`) as (select 1 AS `n` union all select `c``d`.`n` + 1 AS `n+1` from `c``d` where `c``d`.`n` < 3)select `c``d`.`n` AS `n` from (`c``d` join `s2`.`orders`)",
    ])
    func whatIsNotRecognisedIsNotKnown(text: String) {
        #expect(sources(text) == nil)
    }
}
