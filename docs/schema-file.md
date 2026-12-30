# Schema file

BerryDB can save the schema of a database as a file and compare a database
with it later. The file is made to be kept in version control: the same schema
gives the same lines, apart from the line with the time.

The name ends in `.berryschema.json`. The content is JSON in UTF-8, with one
value on a line and a line break at the end.

## What is in it

- the tables and views of the chosen schemas, or of the whole database;
- their columns with types and defaults, constraints, indexes, foreign keys,
  comments of tables, views and columns, and the text of views;
- the engine and its version, the default collation, and the time.

View queries, defaults, checks and comments can contain values: data, business
rules, or the name of a host, a user or a file, as in a connection string. The
arguments of a virtual table on SQLite are among them. Look at the file before
it is shared.

BerryDB itself adds no rows and no names of hosts, users or connections. On SQL
Server it adds the name of the database. Passwords that it recognizes in a
definition or a comment are replaced before the file is written. What a server
said when it refused to show a table is left out. A name that is part of the
schema itself, such as that of a schema named after a person, stays.

The name of a column can say that its default is a password, a key or a token,
as with `smtp_password`. BerryDB names such columns before the file is written
and asks whether to mask their defaults or to keep them. A name that only
speaks of one, such as `token_type`, is not asked about. Nor are empty texts,
NULL, yes or no, and defaults that make a new value, such as a UUID or the
present time.

In a masked file `(kept back)` stands for each of these defaults, and `note`
says so. Only the defaults are masked: a check, a comment, an expression, the
condition of an index or a view query that has the same value stays as it is.

Two defaults in which a password was replaced are compared by the rest. Beside
a default that is known in full, such a one is taken as neither equal nor
different. Beside a column without a default it is a difference. A script for
the differences leaves it out and names the column. The same holds for a masked
default: the result of a comparison names its column as not compared.

## Order

- Keys are sorted.
- `objects` is sorted by schema, name and kind.
- `schemas`, `indexes`, `system_names`, and in `rules` the lists `columns`,
  `constraints`, `indexes`, `foreign_keys` and every `unknown` are sorted.
- `columns` has the order of the table. The columns of a key or an index have
  the order of that key or index.

A key without a value is left out.

## The file

| Key | Value |
| --- | --- |
| `format` | always `berrydb-schema` |
| `format_version` | `1`, or `2` in a file with masked defaults, whose reader has to know what `(kept back)` stands for |
| `note` | only in a file with masked defaults: a sentence that says so. Nothing reads it |
| `written_at` | the time the schema was read, in UTC and whole seconds |
| `engine` | `postgres`, `mysql`, `mariadb`, `sqlserver` or `sqlite` (also libSQL) |
| `engine_version` | as the server gives it |
| `database` | on SQL Server only, where the text of a view can name it |
| `collation` | the default collation of the database |
| `sees_everything` | whether the account was sure to see every table and view |
| `schemas` | the schemas that the file covers |
| `whole_database` | `true` when no schema was chosen. Then a schema that is not in the file did not exist |
| `objects` | the tables and views |

## A table or view

| Key | Value |
| --- | --- |
| `schema`, `name` | on SQLite there can be no schema |
| `kind` | `table` or `view` |
| `not_read` | instead of `columns`: `refused` when the account had no right to it, `failed` after another error, `no_answer` when the server did not describe it |
| `columns` | `name`, `type`, `nullable`, `default`, `primary_key` |
| `indexes` | `name`, `unique` and `columns`, as the list of indexes gives them |
| `rules` | everything else, see below |
| `generated_types` | the types of generated columns that `columns` does not have, by name |
| `system_names` | the names of constraints and indexes that the server chose, where it says so |
| `not_recorded` | the facts that the schema history of BerryDB does not have of a past state. A comparison leaves them out. A file saved from a server has none |

A column can also have `listed_type` and `listed_default`: how the schema
history of BerryDB writes them where that differs, such as a type without its
length. They are used in a comparison with a past state.

## Rules

| Key | Value |
| --- | --- |
| `columns` | `name`, `collation`, `comment`, `expression`, `generation` (`stored` or `virtual`), `identity`, `on_update`, `invisible` |
| `constraints` | `name`, `kind` (`primary_key`, `unique`, `check` or `exclusion`), `columns`, `definition`, `enforced`, `validated` |
| `indexes` | `name`, `method`, `unique`, `parts` (`text`, `expression`, `options`), `included`, `filter`, `properties`, `valid` |
| `foreign_keys` | `name`, `columns`, `referenced_database`, `referenced_table`, `referenced_columns`, `on_delete`, `on_update`, `enforced`, `validated` |
| `view_text` | the query of a view |
| `view_release` | the release of the server that wrote the query, on PostgreSQL, MySQL and MariaDB, such as `16` or `8.4`. It is not compared itself. PostgreSQL writes the relation in front of each column up to 15 and leaves it out from 16 on where one relation is read, and two queries that differ only in that are taken as equal |
| `table_kind` | on SQL Server what sort of table it is: `ordinary`, `history` (it keeps the earlier rows of another table), `external` or `memory_optimized`. It is not compared |
| `options` | what the table or view as a whole is declared with |
| `collation` | the collation of the table, where it has one |
| `comment` | the comment of the table or view, empty where it has none |
| `unknown` | the facts that the server did not give |
| `beyond_looks` | `true` where MariaDB was not asked for the facts in `unknown`, since that takes a statement for each table and a reading runs at most 50 of them. It is not compared |

`referenced_database` is the schema of the other table. `unknown` can stand in
the rules and in one column, constraint or index. Such a fact is left out of a
comparison.

A file of an earlier version of BerryDB has no `comment` of a table or view,
also where there was one: that version did not read it. Comments of tables and
views are not compared with such a file.

## Versions

`format_version` rises when an earlier version of BerryDB would misread the
file. BerryDB refuses a file with a higher version than it knows and says so.
A key that it does not know in a file of its own version is ignored. A file
that is cut off, has a value of the wrong type, or lists a table twice is
refused as damaged, and one of more than 64 MB as too large. BerryDB does not
save a larger one either.

Files and the copies that BerryDB keeps under a name are compared years later.
A version that reads a new kind of fact has to take it as not recorded in the
ones written before it. Otherwise every table would differ from them.
