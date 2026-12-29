# Names file

BerryDB can save the display names and descriptions that people gave to the
tables, views and columns of a database as a file, with their answers to what
BerryDB found in it, and take them over from one. The file is made to be shared
and to be kept in version control: the same names give the same file, and a
changed name changes the lines of its entry.

The name ends in `.berrynames.json`. The content is JSON in UTF-8 without a
byte order mark, with one value on a line and a line break at the end.

## What is in it

- the engine, and the name of the database where the server has one beside the
  schemas;
- the schema, name and kind of each table or view, and the names of its columns,
  and of its indexes and constraints that somebody gave an answer about;
- the display names and descriptions, whether each was confirmed, where it came
  from and when;
- the answers to findings, such as why a table has no primary key, and the
  reasons why a finding needs nothing done. The findings are not in the file:
  BerryDB works them out from the database;
- what people said about relationships that no foreign key declares: the table
  and columns that a column refers to, and those that it does not refer to;
- the names of the people who confirmed them, unless they are left out when the
  file is saved;
- the type of a column and the columns of a primary key as they were when a name
  was confirmed, and the release of the server that wrote the query of a view.

An entry that this version of BerryDB cannot show, such as one in a field of a
later version, can hold anything, also values from rows. It is written only when
the person who saves the file asks for it.

BerryDB adds no host, port, account, connection name, path or ID. Comments of
the database, queries of views, and definitions that a finding is about are not
in the file, only a mark that tells whether they changed. It is no protection:
whoever guesses the text can check the guess.

Passwords that BerryDB recognizes in a name, a description or a key of a later
version are replaced before the file is written. A description can still hold
anything its author wrote, and the type of a column can list values. Look at
the file before it is shared.

The name of a person in a file is what the file says. It is not a signature.

## The file

| Key | Value |
| --- | --- |
| `format` | always `berrydb-names` |
| `format_version` | `1` |
| `engine` | `postgres`, `mysql`, `mariadb`, `sqlserver` or `sqlite` (also libSQL) |
| `database` | the name of the database. Left out on MySQL and MariaDB, where a schema is a database, and on SQLite |
| `names` | the entries |

Arrays and objects can stand in each other up to 32 levels, with the file itself
as the first. A program that reads each level with a call in the one before
otherwise runs out of memory for its calls. A file has at most 4,000,000 values,
counted with arrays and objects and without the names of keys. An entry with
every key has about 20. Reading many more would take minutes.

## An entry

One entry is one text of one table, view, column, index or constraint.

| Key | Value |
| --- | --- |
| `schema` | left out where there is none, as on SQLite |
| `name` | the table or view, as the server writes it. For an index or a constraint, the table it belongs to |
| `kind` | `table` or `view`, also for a column. `index` or `constraint` |
| `column` | left out for the table or view itself. For an index or a constraint, its name |
| `field` | `display_name`, `description`, `refers_to`, `refers_not_to`, or `finding_` with the word of a check, such as `finding_no_primary_key` |
| `value` | the text. A display name has one line and at most 200 characters, a description or an answer at most 10,000. For `refers_to` and `refers_not_to`, see below |
| `state` | `suggested`, `confirmed` or `dismissed` |
| `source` | `person`, or another word for a text that no person wrote. Only a text of a `person` can be confirmed or dismissed |
| `author` | who confirmed it, at most 200 characters. Can be left out |
| `changed_at` | the time of the last change, in UTC and whole seconds, such as `2026-12-28T09:30:00Z` |
| `seen` | what was known when it was confirmed, see below. Can be left out |

A foreign key is a constraint. A constraint without a name goes by its columns
in their order, such as `(shop, customer_id)`.

A `finding_` field has the answer of a person to what a check found there. When
it is `confirmed`, `value` is the answer. When it is `dismissed`, `value` is the
reason why nothing needs to be done.

`refers_to` and `refers_not_to` say what a column refers to although no foreign
key declares it. A person decides both: `refers_to` is `confirmed`, and its value
is one target. `refers_not_to` is `dismissed`, and its value is the targets that
the column does not refer to, one on a line, each once and sorted by their code
points. A `?` behind a target says that it does not count until a person decides
it again, as after its name was given to another table. The same target can stand
there without one too, when it was decided for the table that has the name now.
The entry is at the column. For several columns together it is at a constraint
without a name, such as `(shop, order_no)`, whose columns match those of the
target in their order.

A target is a table and its columns, such as `crm.customers (id)` or
`crm.orders (shop, no)`, with the schema left out where there is none. Letters,
digits, `_`, `$` and the letters, digits, marks and symbols outside ASCII stand
for themselves, and so do a blank and a hyphen between two other characters.
Every other character is written as `\u{2e}`, with its code point in hexadecimal
digits. So are punctuation outside ASCII, such as `–`, the wide sign `＝`, an `x`
behind a `0` that does not follow a letter, and a `$` that does not follow a
letter, a digit or `_`. A target in another form is kept,
and says nothing. A person who decides about another target of the same column
does not change it.

A target that `refers_to` and `refers_not_to` both name is not decided. Both
entries stay until a person decides again.

Characters are Unicode code points. `kind`, `field`, `state` and `source` are
words of lower-case ASCII letters, digits and `_`, at most 64 long. The names of
tables, columns, indexes and constraints have at most 1,000 characters and no
control characters.

A fact in `seen` that was not known is left out:

| Key | Value |
| --- | --- |
| `type` | the type of the column |
| `primary_key` | the names of the columns in the primary key of the table, sorted |
| `query` | a mark of the query of a view |
| `query_version` | the release of the server that wrote the query, on PostgreSQL, MySQL and MariaDB: `16`, `8.4`, `11.8` |
| `comment` | a mark of the comment in the database, also of an empty one |
| `evidence` | a mark of what a finding was about, such as the definition of an index. Left out where only a number can change |
| `used_percent` | for a number that rises to a limit, such as the last value of a key: how much of the limit was used, as a whole number from 0 to 100. A higher one is no change of the finding. One that was dismissed is open again from 75 and from 90 on, and when the type or the limit is another one |

PostgreSQL, MySQL and MariaDB write the query of a view in their own words, and
two releases can write one view differently. A release is the first number of the
version on PostgreSQL from 10 on, and the first two elsewhere. Queries are
compared only when both have the same `query_version`, or both have none, as on
SQL Server and SQLite, which keep the text as it was typed. A `query` from
PostgreSQL, MySQL or MariaDB without `query_version` counts as not known.

A mark is the FNV-1a hash of 64 bits over the UTF-8 text, as 16 lower-case
hexadecimal digits. Passwords that BerryDB recognizes are replaced in the text
first, and the query of a view is taken without the head of its CREATE statement.
Only an app with the same rules for both can make the same mark, so other
programs should copy marks and not make them. A rule that gives another mark for
the same text needs a new key. A mark in another form counts as not known.

## Order

Keys are sorted. `names` is sorted by schema, name, kind, column and field, and
what is left out comes first. Names are sorted by the code points of their
composed form (NFC), not by the rules of a language.

## Reading a file

- An entry that cannot be used is left out and named, and the others are read.
  That is one without a needed key, with a value of the wrong type, with a text
  that is empty or too long, or with a date before 1970 or in another form. It is
  also one with a `kind`, `field`, `state` or `source` that is no such word, with
  a name that has a control character or more than 1,000 characters, or with a
  number in an unknown key that is too large to hold, such as `1e400`. `seen` and
  unknown keys together can have 100,000 bytes.
- `null` for a known key counts as left out.
- Two entries for the same field of the same place are both left out. So are two
  whose names differ in case alone, where the database takes them for one.
- A date in the future counts as the time of reading.
- `confirmed` or `dismissed` with another source than `person` counts as
  `suggested`, also with a source that is not known. So does `dismissed` for a
  field that is neither a `finding_` nor `refers_not_to`, and `confirmed` for
  `refers_not_to`. A version that does not know `refers_not_to` reads and saves
  it as `suggested`, and then a person has to decide it again.
- An entry in a state that is not known is added where there is none. It never
  replaces another one from a file, and is not replaced by one.
- Control characters and characters that change the direction of text are
  removed from values and authors.
- A file that is cut off, has no list `names` or has more than 32 levels is
  refused as damaged. One of more than 64 MB or 4,000,000 values is refused as
  too large. BerryDB does not save a larger one either.
- A file for an `engine` that is not known is refused by that name.
- Where the schema of the file has another name here, `query` and `evidence`
  count as not known, and so does a `type` that names the schema of the file. In
  a file for another engine nothing in `seen` is known.

Nothing is saved before it is confirmed in the app. A confirmed or dismissed
text is not replaced by a suggested one. Where two people wrote different texts,
or one confirmed and one dismissed, both are shown. The targets that two people
dismissed in `refers_not_to` are joined into one list, unless it would be longer
than a value can be. That is so too when such a list of a person is `suggested`
on one side: its targets get a `?`, except those that the other person
dismissed.

## Versions

A later version can add keys to an entry, facts to `seen`, and words for `kind`,
`field`, `state` and `source`. They do not raise `format_version`. An earlier
version keeps them and writes them again when it saves a file, but an entry that
it cannot show only when the person asks for it. A number of up to 38 digits
among them keeps its value and can get another spelling, a longer one is
rounded. Keys and facts of a later version are left out when the names of people
are, since they could name somebody.

An entry with a `kind` that a version does not know is kept as well. That version
cannot look for its place, so it does not list the entry as one without a table.

An unknown key belongs to the value of its entry, like the name of somebody who
checked the text. It goes when the value changes. When two entries with the same
value become one, it gets the keys of both, and where both have a key, that of
the entry that stays. Unknown facts in `seen` belong to one confirmation and are
not joined.

A field of a later version is, like the known ones, one text that is not empty,
of at most 10,000 characters. An earlier version leaves out anything else.

A later version can also add keys beside `names`. An earlier version does not
take them over, says which ones it left out, and saves a file without them. A key
that sorts before `format` has one short value and no list, since the beginning
of a file that is cut off still has to say what it is.

`format_version` rises when an earlier version of BerryDB would misread the
file, and for a new `engine`. BerryDB refuses a file with a higher version than it
knows and says so. The limits in this document do not rise without it.
