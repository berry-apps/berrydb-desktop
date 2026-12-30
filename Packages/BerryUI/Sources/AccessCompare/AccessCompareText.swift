import BerryCore
import BerryDriverKit
import BerryGraph
import Foundation

/// The words of a comparison of accounts. What only one side has is said with
/// the name of the side, never with "added" or "removed": neither is older.
/// Nothing is called the same without a word about what was not read.
enum AccessCompareText {
    typealias Side = AccessComparison.Side
    typealias Entry = AccessComparison.Entry
    typealias Names = AccessCompareNames

    // MARK: Sides

    /// With the version where the reading has it.
    static func product(_ reading: AccessComparison.Reading) -> String {
        let name: String, version: String?
        switch reading.listing.scope.product {
        case .postgres(let number):
            name = SchemaCompareText.engine(.postgres)
            // Two numbers name a version from 10 on, and three before
            // (https://www.postgresql.org/support/versioning/).
            version = number <= 0 ? nil : number >= 100_000 ? "\(number / 10_000).\(number % 10_000)"
                : "\(number / 10_000).\(number / 100 % 100).\(number % 100)"
        case .mysql: (name, version) = (SchemaCompareText.engine(.mysql), MySQLVersion.number(reading.held.version))
        case .mariadb: (name, version) = (SchemaCompareText.engine(.mariadb), MySQLVersion.number(reading.held.version))
        case .sqlServer: (name, version) = (SchemaCompareText.engine(.sqlserver), reading.held.version.map(sqlServer))
        case .azureSQLDatabase: (name, version) = ("Azure SQL Database", nil)
        }
        return version.map { "\(name) \($0)" } ?? name
    }

    /// The year is in the name of the product, and the number in its messages
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-database-transact-sql-compatibility-level).
    private static func sqlServer(_ version: String) -> String {
        let years = ["11": "2012", "12": "2014", "13": "2016", "14": "2017", "15": "2019", "16": "2022", "17": "2025"]
        let number = version.prefix { $0.isNumber }
        return years[String(number)].map { "\($0) (\(number))" } ?? version
    }

    static func database(_ reading: AccessComparison.Reading) -> String {
        reading.openDatabase.map { L("Database: \($0)") } ?? L("This connection names no database.")
    }

    static func differentProducts(_ one: AccessScope.Product, _ other: AccessScope.Product, _ names: Names) -> String {
        func name(_ product: AccessScope.Product) -> String {
            product == .mariadb ? SchemaCompareText.engine(.mariadb) : SchemaCompareText.engine(.mysql)
        }
        return L("“\(names.source)” is \(name(one)) and “\(names.target)” is \(name(other)). Their accounts are not compared, because the two servers do not have the same privileges.")
    }

    // MARK: The whole

    static func summary(_ result: AccessCompareResult) -> String {
        if result.rows.isEmpty { return L("Neither side has an account that this reading can see.") }
        if result.isSame { return same(result) }
        let own = result.differenceCount, ofSystem = result.systemDifferenceCount
        guard own + ofSystem > 0 || result.differsForEveryone else {
            return noneDiffers(result)
        }
        var sentences = [L("Accounts and roles that differ: \(own) of \(result.ownCount).")]
        if result.uncertainCount > 0 { sentences.append(L("Not certain: \(result.uncertainCount)") + ".") }
        if result.differsForEveryone { sentences.append(L("What every account is given is not the same.")) }
        if ofSystem > 0 { sentences.append(L("Made by the server and not the same: \(ofSystem).")) }
        return sentences.joined(separator: " ")
    }

    /// Why it is no proof, and where to look. Only what the list has is named.
    private static func noneDiffers(_ result: AccessCompareResult) -> String {
        var sentences: [String]
        if !result.notReadAgain.isEmpty {
            sentences = [L("No account was found to differ, but \(quoted(result.notReadAgain)) could not be read again.")]
        } else if !result.timing.isEmpty {
            sentences = [L("No account was found to differ, but the two sides were not read at the same time.")]
        } else {
            sentences = [L("No account was found to differ.")]
        }
        let comparison = result.comparison
        let changes = comparison.serverFacts.map(\.change) + comparison.trustedDatabases.map(\.change)
        let openCount = changes.count(where: isOpen), rowCount = result.rows.count { if case .notCompared = $0.outcome { true } else { false } }
        let differs = comparison.haveSameRelease == false || openCount < changes.count
        switch (differs, (!comparison.isReadInFull || openCount > 0) && !result.unchecked.isEmpty) {
        case (true, true): sentences.append(L("That is not certain: see what differs between the servers and what was not checked."))
        case (true, false): sentences.append(L("That is not certain: see what differs between the servers."))
        case (false, true): sentences.append(L("That is not certain: see what was not checked."))
        case (false, false): break
        }
        if comparison.haveSameRelease == nil {
            if let releases = comparison.releases {
                let unknown = releases.source == nil ? result.names.source : result.names.target
                sentences.append(L("The version of “\(unknown)” was not given, so equal accounts can still reach different things."))
            } else {
                sentences.append(L("The versions of the servers were not given, so equal accounts can still reach different things."))
            }
        }
        if rowCount > 0 { sentences += [L("Not certain: \(rowCount)") + ".", L("The list of accounts says why.")] }
        return sentences.joined(separator: " ")
    }

    private static func isOpen(_ change: AccessComparison.Change) -> Bool {
        if case .notCompared = change { true } else { false }
    }

    /// Names what was compared and what was not. Two schemas with as many
    /// tables and the same first one can still differ, and other databases can
    /// hold more.
    private static func same(_ result: AccessCompareResult) -> String {
        var sentences = [L("No difference was found in what was compared.")]
        switch result.comparison.source.listing.scope.product {
        case .mysql, .mariadb:
            sentences.append(L("What was compared: the rights on both servers. Tables, columns and routines were compared only by their number in each schema and by the first name."))
        case .postgres, .sqlServer, .azureSQLDatabase:
            sentences.append(L("What was compared: the rights on both servers and in the open database of each. Other databases were not compared. Tables, columns and routines were compared only by their number in each schema and by the first name."))
        }
        if !result.unchecked.isEmpty {
            sentences.append(L("Not checked: \(result.unchecked.map(\.title).joined(separator: "; "))") + ".")
        }
        return sentences.joined(separator: " ")
    }

    /// What to say aloud once the two sides are worked out.
    static func ending(_ shown: AccessCompareModel.Shown) -> String {
        switch shown {
        case .comparison(let result): summary(result)
        case .oneSide: oneSide
        case .notComparable(let reason): notCompared + ". " + reason
        case .nothing: neither
        }
    }

    static var oneSide: String { L("Only one side was read, so nothing is compared. This is the review of that side.") }
    static var notCompared: String { L("These accounts are not compared") }
    static var neither: String { L("Neither side was read") }

    static func symbol(_ result: AccessCompareResult) -> String {
        if result.isSame { return "checkmark.circle" }
        return result.differenceCount > 0 || result.differsForEveryone ? "pencil.circle" : "exclamationmark.triangle"
    }

    /// Why the two readings may not be of one time.
    static func timing(_ one: AccessCompareModel.ReadSide, _ other: AccessCompareModel.ReadSide) -> [String] {
        // The head of the side says why it could not be read again.
        var lines = older(one, other).map { side in
            L("What is compared of “\(side.name)” was read at \(ReadTime.withDay(side.readAt)), and it can have changed since.")
        }
        if one.turn != other.turn, abs(one.readAt.timeIntervalSince(other.readAt)) > 600 {
            lines.append(L("The two sides were not read at the same time (\(ReadTime.withDay(one.readAt)) and \(ReadTime.withDay(other.readAt))). What changed in between can look like a difference, or be missing."))
        }
        return lines
    }

    /// The sides whose last reading failed and that still show an earlier one.
    static func older(_ one: AccessCompareModel.ReadSide, _ other: AccessCompareModel.ReadSide) -> [AccessCompareModel.ReadSide] {
        [one, other].filter { $0.read != nil && $0.failure != nil }
    }

    /// To be said aloud, without the head beside it.
    static func notReadAgain(_ side: AccessCompareModel.ReadSide) -> String {
        L("“\(side.name)” could not be read again. What is compared is what was read at \(ReadTime.withDay(side.readAt)), and it can have changed since.")
    }

    /// How the comparison is made, for a person who relies on it.
    static func method(_ result: AccessCompareResult) -> [String] {
        let comparison = result.comparison
        var lines: [String]
        switch comparison.source.listing.scope.product {
        case .mysql, .mariadb: lines = [L("Matched by name and host. The same name does not have to be the same person.")]
        case .postgres, .sqlServer, .azureSQLDatabase: lines = [L("Matched by name. The same name does not have to be the same person.")]
        }
        // Where both are the same the first sentence says it.
        if !result.isSame {
            lines.append(L("Tables, columns and routines are compared by how many there are in each schema and by the first name."))
        }
        if let one = comparison.source.openDatabase, let other = comparison.target.openDatabase, one != other {
            lines.append(L("The databases “\(one)” and “\(other)” are compared as one."))
        }
        return lines
    }

    static func title(_ group: AccessCompareRow.Group, _ names: Names) -> String {
        switch group {
        case .different: SchemaCompareText.title(.different, names.source, names.target)
        case .onlyInSource: SchemaCompareText.title(.onlyInSource, names.source, names.target)
        case .onlyInTarget: SchemaCompareText.title(.onlyInTarget, names.source, names.target)
        case .notCompared: SchemaCompareText.title(.notCompared, names.source, names.target)
        case .ofSystem: L("Not the same, and made by the server")
        case .equal: L("The same in what was compared")
        }
    }

    // MARK: The servers

    static func server(_ comparison: AccessComparison, _ names: Names) -> [String] {
        [versions(comparison, names)].compactMap(\.self) + comparison.serverFacts.map { fact($0, names) }
            + comparison.trustedDatabases.map { trusted($0, comparison, names) }
    }

    private static func versions(_ comparison: AccessComparison, _ names: Names) -> String? {
        if comparison.haveSameRelease == true { return nil }
        guard let releases = comparison.releases else {
            return L("The versions of the servers were not given. The same privilege can reach further in one version than in another.")
        }
        guard var one = releases.source, var other = releases.target else {
            let unknown = releases.source == nil ? names.source : names.target
            return L("The version of “\(unknown)” is not known. The same privilege can reach further in one version than in another.")
        }
        if case .sqlServer = comparison.source.listing.scope.product { (one, other) = (sqlServer(one), sqlServer(other)) }
        return L("The servers have different versions (\(one) and \(other)). The same privilege can reach further in one of them.")
    }

    private static func fact(_ difference: AccessComparison.Difference<AccessComparison.ServerFact>, _ names: Names) -> String {
        /// Where it is so. Of two answers that differ, one is yes.
        func name(_ isSo: (AccessComparison.ServerFact) -> Bool) -> String { difference.source.map(isSo) == true ? names.source : names.target }
        switch difference.source ?? difference.target {
        case .everyoneIsActive?:
            let place = name { $0 == .everyoneIsActive(true) }
            return L("Roles that every account is given are active at once only on “\(place)”. Accounts that are the same below can still reach different things.")
        case .matchesWildcards?:
            let place = name { $0 == .matchesWildcards(true) }
            return L("In the name of a database, a percent sign and an underscore stand for other letters only on “\(place)”. The same privilege can reach other databases there.")
        case .canStartPrograms?:
            if case .notCompared(let cause) = difference.change {
                let unknown = difference.source == nil ? names.source : names.target
                return L("Whether the settings of “\(unknown)” let the server start programs is not known.") + " " + reason(cause)
            }
            let place = name { $0 == .canStartPrograms(true) }
            return L("Only the settings of “\(place)” let the server start programs, with xp_cmdshell or OLE automation.")
        case nil: return ""
        }
    }

    private static func trusted(
        _ difference: AccessComparison.Difference<TrustedDatabase>, _ comparison: AccessComparison, _ names: Names
    ) -> String {
        let database = difference.source?.name ?? difference.target?.name ?? ""
        if let one = difference.source, let other = difference.target {
            if case .notCompared(let cause) = difference.change {
                let unknown = one.isOwnerAdministrator == nil ? names.source : names.target
                return L("Both servers trust the code in the database “\(database)”. Whether its owner is an administrator is not known on “\(unknown)”.") + " " + reason(cause)
            }
            let place = one.isOwnerAdministrator == true ? names.source : names.target
            return L("Both servers trust the code in the database “\(database)”. Its owner is an administrator only on “\(place)”, so only there that code can lead to every right.")
                + (one.name == other.name ? "" : " " + L("On “\(names.target)” it is called “\(other.name)”."))
        }
        let (side, lacking): (Side, Side) = difference.source == nil ? (.target, .source) : (.source, .target)
        var sentences: [String] = []
        if case .notCompared(let cause) = difference.change {
            sentences = [
                L("“\(names[side])” trusts the code in the database “\(database)”. Whether “\(names[lacking])” does is not known."), reason(cause),
            ]
        } else {
            sentences = [L("Only “\(names[side])” trusts the code in the database “\(database)”.")]
            if comparison.hasDatabase(database, on: lacking) == false { sentences.append(noDatabase(names[lacking])) }
        }
        switch (difference.source ?? difference.target)?.isOwnerAdministrator {
        case true?: sentences.append(L("Its owner is an administrator, so that code can lead to every right."))
        case false?: sentences.append(L("Its owner is no administrator, so that alone leads to no more rights."))
        case nil: sentences.append(L("Whether its owner is an administrator is not known."))
        }
        return sentences.joined(separator: " ")
    }

    private static func noDatabase(_ name: String) -> String { L("There is no such database on “\(name)”.") }

    // MARK: What was not checked

    /// Each once. What both sides lack for the same reason is one line.
    static func unchecked(_ comparison: AccessComparison, _ names: Names) -> [AccessReviewSummary.Unchecked] {
        var found: [(title: String, text: String, sides: [Side])] = []
        for side in Side.allCases {
            let (own, other) = side == .source ? (comparison.source, comparison.target) : (comparison.target, comparison.source)
            for line in gaps(of: own, beside: other) {
                if let index = found.firstIndex(where: { $0.title == line.title && $0.text == line.text }) {
                    found[index].sides.append(side)
                } else {
                    found.append((line.title, line.text, [side]))
                }
            }
        }
        var lines = found.map { line -> (title: String, text: String) in
            (line.title + " – " + (line.sides.count > 1 ? L("both servers") : names[line.sides[0]]), line.text)
        }
        lines += AccessComparison.Question.allCases.compactMap { question -> (title: String, text: String)? in
            guard let count = comparison.unanswered[question] else { return nil }
            return (title(question) + " – " + L("both servers"), L("Not known on either server, so it is not compared. Accounts that may sign in with a password on both: \(count)."))
        }
        return lines.enumerated().map { place, line in AccessReviewSummary.Unchecked(id: place, title: line.title, text: line.text) }
    }

    private static func gaps(
        of reading: AccessComparison.Reading, beside other: AccessComparison.Reading
    ) -> [(title: String, text: String)] {
        let product = reading.listing.scope.product
        var weighed: [(text: String, titles: [String])] = []
        var databases: [String] = [], more: AccessGap.Cause?
        var last: [(title: String, text: String)] = []
        for gap in reading.held.gaps {
            let title = self.title(gap.subject, product)
            // What neither kind of server has hides nothing.
            if gap.cause == .reason(.engineHasNone) {
                if !other.held.gaps.contains(gap) { last.append((title, AccessReviewText.text(.engineHasNone))) }
                continue
            }
            switch gap.subject {
            case .database(let name): databases.append(name)
            case .otherDatabases: more = gap.cause
            case .signInRules: if let text = AccessReviewText.signInRules(product) { last.append((title, text)) }
            case .otherKinds: last.append((title, AccessReviewText.neverRead(product)))
            case .accounts, .signIn, .grants, .tables, .programs, .files, .parameters, .trustedDatabases, .laterGrants:
                let text = AccessReviewText.notChecked(gap.cause)
                guard let index = weighed.firstIndex(where: { $0.text == text }) else {
                    weighed.append((text, [title]))
                    continue
                }
                if !weighed[index].titles.contains(title) { weighed[index].titles.append(title) }
            }
        }
        var lines = weighed.map { (title: $0.titles.joined(separator: ", "), text: $0.text) }
        if !databases.isEmpty {
            lines.append((AccessReviewText.title(.otherDatabases), AccessReviewText.otherDatabases(databases, hidden: more, canChoose: true)))
        } else if let more {
            lines.append((AccessReviewText.title(.otherDatabases), AccessReviewText.notChecked(more)))
        }
        return lines + last
    }

    /// PostgreSQL lists every role, and its words for this gap are about what
    /// they lead to. The others keep accounts back.
    private static func title(_ subject: AccessGap.Subject, _ product: AccessScope.Product) -> String {
        guard subject == .accounts else { return AccessReviewText.title(subject) }
        return if case .postgres = product { AccessReviewText.title(subject) } else { L("Some accounts") }
    }

    private static func title(_ question: AccessComparison.Question) -> String {
        switch question {
        case .isEmpty: L("Whether a password is empty")
        case .expiry: L("When a password expires")
        case .defaultLifetime: L("How long a password is valid by default")
        case .followsPolicy: L("Whether passwords have to follow the policy")
        }
    }

    // MARK: One account

    static func isDifference(_ outcome: AccessComparison.Outcome) -> Bool {
        switch outcome {
        case .onlyInSource, .onlyInTarget, .different: true
        case .notCompared, .equal: false
        }
    }

    /// Whether the side lists it, or has a login that opens it.
    static func has(_ entry: Entry, on side: Side) -> Bool {
        side == .source ? entry.source != nil || entry.sourceLogin != nil : entry.target != nil || entry.targetLogin != nil
    }

    static func account(_ entry: Entry) -> String {
        guard entry.name.isEveryone else { return entry.name.text }
        return entry.name.name.isEmpty ? L("Every account") : L("Every account (\(entry.name.name))")
    }

    static func note(_ entry: Entry, _ users: [Entry], _ names: Names, _ logins: AccessLoginNames) -> String {
        var parts = onEachSide(entry)
        if entry.source == nil, entry.target == nil, !entry.name.isEveryone, entry.sourceLogin == nil, entry.targetLogin == nil {
            parts.append(L("In no list of accounts that was read"))
        }
        if let database = entry.name.database { parts.append(L("In the database “\(database)”")) }
        if entry.source != nil, let other = entry.target?.name.text, other != entry.name.text { parts.append("\(names.target): \(other)") }
        let others = logins.others(of: entry)
        if let others {
            parts.append(L("Opened on “\(names.source)” by \(others.source), on “\(names.target)” by \(others.target)"))
        }
        let entries: [Entry] = [entry] + users
        let changes = entries.flatMap(self.changes)
        let openCount = changes.count(where: isOpen)
        // Two parts of one privilege are one line, and so one difference.
        let doubled: Int = entries.reduce(0) { $0 + partners(in: $1.grants).count }
        let sureCount: Int = changes.count - openCount - doubled + (others == nil ? 0 : 1)
        if sureCount > 0 { parts.append(L("Differences: \(sureCount)")) }
        if openCount > 0 { parts.append(L("Not certain: \(openCount)")) }
        return parts.joined(separator: " · ")
    }

    /// What is true of the account on each side that has it. The lines below
    /// the row say what is not.
    private static func onEachSide(_ entry: Entry) -> [String] {
        let sides = Side.allCases.filter { has(entry, on: $0) }.map { side in
            (side == .source ? entry.source : entry.target).map(traits) ?? []
        }
        return sides.first?.filter { part in sides.allSatisfy { $0.contains(part) } } ?? []
    }

    /// In the words that `fact` has for a difference.
    private static func traits(_ info: AccountInfo) -> [String] {
        let signIn: String? = switch info.kind {
        case .role, .databaseUser: nil
        case .password, .windowsUser, .windowsGroup, .entraUser, .entraGroup, .external: UserAccessText.signIn(info)
        }
        return [UserAccessText.kind(info), info.isAdministrator ? L("Administrator") : nil, signIn].compactMap(\.self)
    }

    private static func changes(_ entry: Entry) -> [AccessComparison.Change] {
        entry.facts.map(\.change) + entry.roles.map(\.change) + entry.grants.map(\.change) + entry.later.map(\.change)
    }

    /// One thing that differs, and what each side says of it.
    struct Line: Sendable, Equatable {
        let title: String
        var details: [String] = []
    }

    /// Of a user that stands with its login.
    static func heading(_ user: Entry) -> String {
        L("User “\(user.name.name)” in the database “\(user.name.database ?? "")”")
    }

    /// The account, and each user that stands with it.
    struct Part: Sendable, Equatable {
        /// Nil for the account itself.
        let heading: String?
        var lines: [Line]
    }

    static func parts(_ row: AccessCompareRow, in result: AccessCompareResult) -> [Part] {
        var parts = row.entries.enumerated().map { place, entry in
            Part(heading: place == 0 ? nil : heading(entry), lines: lines(entry, in: result))
        }
        // Once, since it is as true of the login as of its users.
        let isAlone = row.entries.map { $0.outcome == .onlyInSource || $0.outcome == .onlyInTarget }
        if let last = isAlone.lastIndex(of: true) {
            parts[last].lines.append(Line(title: L("Privileges are not listed here, since the other server has nothing to compare them with.")))
        }
        return parts
    }

    static func lines(_ entry: Entry, in result: AccessCompareResult) -> [Line] {
        let (comparison, names) = (result.comparison, result.names)
        let isWithoutParts = changes(entry).isEmpty && entry.gaps.isEmpty
        var lines: [Line] = []
        switch entry.outcome {
        case .onlyInSource: lines.append(alone(entry, .source, in: result))
        case .onlyInTarget: lines.append(alone(entry, .target, in: result))
        case .notCompared(let cause) where isWithoutParts:
            let side: Side = has(entry, on: .source) ? .source : .target, lacking = side == .source ? names.target : names.source
            lines.append(Line(
                title: L("Not seen on “\(lacking)”, which can still have it."),
                details: [reason(cause), roles(entry, side, comparison)].compactMap(\.self)
            ))
        case .notCompared where changes(entry).isEmpty:
            var titles: [String] = []
            for gap in entry.gaps {
                let title = self.title(gap.gap.subject, comparison.source.listing.scope.product)
                if !titles.contains(title) { titles.append(title) }
            }
            lines.append(Line(title: L("No difference was found, and not everything could be compared."), details: [
                L("Not checked: \(titles.joined(separator: ", "))"),
            ]))
        case .equal: lines.append(Line(title: L("No difference was found in what was compared.")))
        case .notCompared, .different: break
        }
        if let others = result.logins.others(of: entry) {
            lines.append(Line(title: L("Opened by another login"), details: sides(others.source, others.target, names)))
        }
        lines += entry.facts.map { fact($0, entry, names, on: comparison.source.listing.scope.product) }
        lines += entry.roles.map { role($0, names) }
        lines += grants(entry.grants, comparison, names)
        lines += entry.later.map { later($0, names) }
        if entry.reachesTheSame {
            lines.append(Line(title: L("It comes to the same privileges through other roles, as far as numbers and first names of tables tell.")))
        }
        return lines
    }

    private static func alone(_ entry: Entry, _ side: Side, in result: AccessCompareResult) -> Line {
        let info = side == .source ? entry.source : entry.target
        return Line(
            title: only(result.names[side]),
            details: [info.map { traits($0).joined(separator: " · ") }, roles(entry, side, result.comparison)].compactMap(\.self)
        )
    }

    /// What to put it in on the other server. The comparison has no roles for
    /// an account that only one side has.
    private static func roles(_ entry: Entry, _ side: Side, _ comparison: AccessComparison) -> String? {
        let reading = side == .source ? comparison.source : comparison.target
        let names = reading.memberships.compactMap { membership -> String? in
            // A login is a member of its user, which stands below it.
            let isUser = membership.role.database != nil && membership.member.database == nil
            return membership.member == entry.name && !isUser && !membership.role.isEveryone ? membership.role.text : nil
        }
        guard !names.isEmpty else { return nil }
        return L("In the roles: \(names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.joined(separator: ", "))")
    }

    // MARK: Two values

    private static func only(_ name: String) -> String { SchemaCompareText.title(.onlyInSource, name, name) }

    private static func sides(_ one: String, _ other: String, _ names: Names) -> [String] {
        ["\(names.source): \(one)", "\(names.target): \(other)"]
    }

    /// - Parameters:
    ///   - one: what the source says, nil when it does not have it. Empty where
    ///     nothing but its being there is to be said.
    private static func details(_ change: AccessComparison.Change, _ one: String?, _ other: String?, _ names: Names) -> [String] {
        func value(_ text: String?, _ missing: String) -> String { text.map { $0.isEmpty ? L("there") : $0 } ?? missing }
        func only(_ name: String, _ text: String?) -> [String] {
            return [text?.isEmpty == false ? self.only(name) + ": " + (text ?? "") : self.only(name)]
        }
        switch change {
        case .onlyInSource: return only(names.source, one)
        case .onlyInTarget: return only(names.target, other)
        case .different, .counts: return sides(value(one, L("not there")), value(other, L("not there")), names)
        case .notCompared(let cause):
            return sides(value(one, L("not seen")), value(other, L("not seen")), names) + [L("It is not certain that this differs.") + " " + reason(cause)]
        }
    }

    /// Why something is not certain. The comparison gives two causes a meaning
    /// of its own.
    static func reason(_ cause: AccessGap.Cause) -> String {
        switch cause {
        case .reason(.cannotCompare): L("The numbers are equal and the first names are not, so they can be other ones.")
        case .reason(.engineHasNone): L("That server has no xp_cmdshell, so nobody was asked there who has rights on all of “master”.")
        case .reason, .beyond, .notChosen, .notRead, .keptIn: AccessReviewText.reason(cause)
        }
    }

    private static func fact(
        _ difference: AccessComparison.Difference<AccessComparison.Fact>, _ entry: Entry, _ names: Names, on product: AccessScope.Product
    ) -> Line {
        let title = switch difference.source ?? difference.target {
        case .kind?, nil: L("Kind")
        case .isAdministrator?: L("Administrator")
        case .canSignIn?: L("Can sign in")
        case .isForEveryone?: L("Role that every account is given")
        case .hasEmptyPassword?: L("Empty password")
        case .expiry?: L("Password expires")
        case .followsPolicy?: L("Password has to follow the policy")
        }
        func value(_ fact: AccessComparison.Fact?, _ info: AccountInfo?) -> String {
            switch fact {
            case .kind?: info.map(UserAccessText.kind) ?? ""
            case .canSignIn? where info?.hasHiddenLogin == true: L("not checked")
            case .isAdministrator(let isSo)?, .canSignIn(let isSo)?, .isForEveryone(let isSo)?, .hasEmptyPassword(let isSo)?,
                 .followsPolicy(let isSo)?:
                isSo ? L("yes") : L("no")
            case .expiry(let expiry)?: self.expiry(expiry, on: product)
            // A user that a login opens is in no list of accounts.
            case nil: if case .kind? = difference.source ?? difference.target { L("in no list of accounts") } else { L("not known") }
            }
        }
        return Line(
            title: title,
            details: details(difference.change, value(difference.source, entry.source), value(difference.target, entry.target), names)
        )
    }

    private static func expiry(_ expiry: SignInFacts.Expiry, on product: AccessScope.Product) -> String {
        // PostgreSQL does not say whether there is a password at all.
        if case .postgres = product, expiry == .never { return L("no end date is set") }
        return switch expiry {
        case .never, .byServerDefault(days: 0?): L("never")
        case .on(let date): ReadTime.withDay(date)
        case .after(let count): L("\(count) days after each change")
        case .byServerDefault(let count?): L("\(count) days after each change, by default of the server")
        case .byServerDefault(nil): L("by default of the server, which does not say when")
        case .expired: L("expired")
        }
    }

    private static func role(_ difference: AccessComparison.Difference<RoleMembership>, _ names: Names) -> Line {
        let membership = difference.source ?? difference.target
        let name = membership?.role.name ?? ""
        // SQL Server counts a login among the members of its user.
        let title = if let database = membership?.role.database, membership?.member.database == nil {
            L("User “\(name)” in the database “\(database)”")
        } else {
            L("In the role “\(membership?.role.text ?? "")”")
        }
        return Line(title: title, details: details(difference.change, difference.source.map(words), difference.target.map(words), names))
    }

    private static func words(_ membership: RoleMembership) -> String {
        var parts: [String] = []
        if membership.isActive {
            parts.append(L("active at once"))
        } else if membership.allowsSetRole != false {
            parts.append(L("only after SET ROLE"))
        } else {
            parts.append(L("gives nothing by itself"))
        }
        if membership.isActive, membership.allowsSetRole == false { parts.append(L("without SET ROLE")) }
        if membership.isDefault { parts.append(L("default role")) }
        if membership.isGrantable { parts.append(L("may pass it on")) }
        return parts.joined(separator: " · ")
    }

    private static func grants(
        _ differences: [AccessComparison.Difference<HeldGrant>], _ comparison: AccessComparison, _ names: Names
    ) -> [Line] {
        let partners = self.partners(in: differences), second = Set(partners.values)
        var lines: [Line] = []
        for index in differences.indices where !second.contains(index) {
            let difference = differences[index], title = self.title(difference)
            if let partner = partners[index] {
                let one = difference.source ?? differences[partner].source, other = difference.target ?? differences[partner].target
                lines.append(Line(title: title, details: sides(
                    one.map { words($0, saysPassing: true) } ?? "", other.map { words($0, saysPassing: true) } ?? "", names
                )))
                continue
            }
            var details = self.details(difference.change, difference.source.map { words($0) }, difference.target.map { words($0) }, names)
            if let database = (difference.source ?? difference.target)?.grant.object.database {
                let lacking: Side? = switch difference.change {
                case .onlyInSource: .target
                case .onlyInTarget: .source
                case .different, .counts, .notCompared: nil
                }
                if let lacking, comparison.hasDatabase(database, on: lacking) == false { details.append(noDatabase(names[lacking])) }
            }
            lines.append(Line(title: title, details: details))
        }
        return lines
    }

    /// Held with the right to pass it on here and without it there is one
    /// privilege in two parts: the place of the first with that of the second.
    private static func partners(in differences: [AccessComparison.Difference<HeldGrant>]) -> [Int: Int] {
        guard differences.contains(where: { ($0.source ?? $0.target)?.grant.isGrantable == true }) else { return [:] }
        var waiting: [String: Int] = [:], found: [Int: Int] = [:]
        for (index, difference) in differences.enumerated() {
            let title = self.title(difference)
            if let first = waiting[title], isPair(differences[first], difference) {
                found[first] = index
                waiting[title] = nil
            } else {
                waiting[title] = index
            }
        }
        return found
    }

    private static func isPair(_ one: AccessComparison.Difference<HeldGrant>, _ other: AccessComparison.Difference<HeldGrant>) -> Bool {
        guard [one.change, other.change] == [.onlyInSource, .onlyInTarget] || [one.change, other.change] == [.onlyInTarget, .onlyInSource],
              let first = (one.source ?? one.target)?.grant, let second = (other.source ?? other.target)?.grant else { return false }
        return first.kind == .granted && second.kind == .granted && first.isGrantable != second.isGrantable
    }

    private static func title(_ difference: AccessComparison.Difference<HeldGrant>) -> String {
        guard let grant = (difference.source ?? difference.target)?.grant else { return "" }
        let place = UserAccessText.place(grant.object), privileges = grant.privileges.joined(separator: ", ")
        return switch grant.kind {
        case .owned: L("Owns \(place)")
        case .granted: L("\(privileges) on \(place)")
        case .denied: L("Denied: \(privileges) on \(place)")
        }
    }

    /// How many objects it is about, and an example to look at.
    private static func words(_ held: HeldGrant, saysPassing: Bool = false) -> String {
        var parts: [String] = []
        if let count = held.count {
            // Of columns the example is their table.
            let isInside = held.grant.object.level == .column
            parts.append(held.example.map { isInside ? L("\(count), for example in \($0)") : L("\(count), for example \($0)") } ?? count.formatted())
        }
        if held.grant.kind == .granted {
            if held.grant.isGrantable { parts.append(L("may pass it on")) } else if saysPassing { parts.append(L("may not pass it on")) }
        }
        return parts.joined(separator: " · ")
    }

    private static func later(_ difference: AccessComparison.Difference<LaterGrant>, _ names: Names) -> Line {
        guard let grant = difference.source ?? difference.target else { return Line(title: "") }
        let place = grant.schema.map { UserAccessText.place(AccessObject(.schema, schema: $0)) } ?? L("every schema")
        let privileges = grant.privileges.joined(separator: ", ")
        let title = grant.isForSequences
            ? L("\(privileges) on sequences that “\(grant.maker.text)” makes later in \(place)")
            : L("\(privileges) on tables that “\(grant.maker.text)” makes later in \(place)")
        return Line(title: title, details: details(difference.change, difference.source.map { _ in "" }, difference.target.map { _ in "" }, names))
    }

    // MARK: Before a reading

    /// What a press on the button sends, before anybody presses it.
    static var about: [ProductionCheckText.Line] {
        AccessReviewText.about(
            kept: L("What it reads stays in memory until this tab closes. Nothing of it is saved, and nothing is changed on either server.")
        )
    }

    /// Before a production connection is read, with its name.
    static func aboutProduction(_ names: [String]) -> String {
        ([L("Labelled Production: \(quoted(names)).")] + about.map(\.text)).joined(separator: "\n\n")
    }

    static func quoted(_ names: [String]) -> String { names.map { "“\($0)”" }.joined(separator: ", ") }
}
