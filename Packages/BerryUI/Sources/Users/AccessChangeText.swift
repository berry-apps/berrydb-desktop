import BerryCore
import BerryDriverKit
import SwiftUI

/// What the access sheet says about a change, before it and after it.
enum AccessChangeText {
    struct Line: Hashable {
        enum Weight { case plain, good, warning, stop }

        var text: String
        var weight: Weight

        init(_ text: String, _ weight: Weight = .plain) {
            self.text = text
            self.weight = weight
        }

        var symbol: String {
            switch weight {
            case .plain: "info.circle"
            case .good: "checkmark.circle"
            case .warning: "exclamationmark.triangle.fill"
            case .stop: "xmark.octagon.fill"
            }
        }

        var color: Color {
            switch weight {
            case .plain: .secondary
            case .good: .green
            case .warning: .orange
            case .stop: .red
            }
        }
    }

    static var ownLoss: String {
        L("You are signed in with this account, or have rights through it. What is taken away stops working for this connection as well, and you may not be able to give it back to yourself.")
    }

    static func preset(_ preset: AccessPreset) -> String {
        switch preset {
        case .readOnly: L("Read only")
        case .readWrite: L("Read and write")
        case .noAccess: L("Take access away")
        }
    }

    /// The access as it was read.
    static func state(_ access: PlaceAccess) -> [Line] {
        let place = UserAccessText.place(access.place)
        var lines = administrator(access)
        if access.sources.isEmpty {
            lines.append(Line(L("No access to the rows in \(place).")))
        } else {
            lines += ways(access.sources).map { Line($0) }
        }
        lines += denials(access.denials)
        return lines
    }

    /// Why the change cannot be made, or everything it does and leaves.
    static func effects(_ change: AccessChange, scope: AccessScope, concernsReader: Bool) -> [Line] {
        let proposal = change.proposal, account = change.request.account.name.text
        switch proposal.refusal {
        case .ownsDatabase:
            return [Line(L("“\(account)” owns this database, so it has every right in it. Nothing can be added or taken away."), .stop)]
        case .nameIsTaken(let name):
            return [Line(L("The database already has a user named “\(name)” that does not belong to this login. Connect that user to the login first, or drop it."), .stop)]
        case .hostIsEmpty: return [Line(UserAccessText.emptyHost, .stop)]
        case nil: break
        }
        guard proposal.missing.isEmpty else {
            let missing = proposal.missing.joined(separator: "; ")
            return [Line(L("“\(scope.reader.text)” may not make this change. It lacks: \(missing)"), .stop)]
        }
        var lines: [Line] = []
        if concernsReader, change.takesAccess {
            lines.append(Line(ownLoss, .warning))
        }
        lines += administrator(change.after)
        if change.canApply, !change.members.isEmpty {
            lines.append(Line(L("It is also a role for others, and the change reaches them: \(firstNames(Set(change.members.map(\.text)).sorted()))"), .warning))
        }
        lines += changes(change, scope: scope)
        lines += afterwards(change)
        lines += beside(change)
        lines += later(change, scope: scope)
        if [AccessScope.Product.mariadb, .mysql(matchesWildcards: true), .mysql(matchesWildcards: false)].contains(scope.product),
           change.statements.count > 1 {
            lines.append(Line(L("The server saves each statement by itself. When one fails, those before it stay.")))
        }
        if let incomplete = UserAccessText.incomplete(scope) { lines.append(Line(incomplete, .warning)) }
        return lines
    }

    private static func administrator(_ access: PlaceAccess) -> [Line] {
        guard let administrator = access.administrator else { return [] }
        return switch administrator {
        case .itself, .through: [Line(L("It is an administrator, so it can do everything, whatever is changed here."), .warning)]
        case .possible(let path): [Line(L("It can become a superuser with SET ROLE, through \(UserAccessText.path(path))."), .warning)]
        }
    }

    /// What the statements themselves add and take.
    private static func changes(_ change: AccessChange, scope: AccessScope) -> [Line] {
        let edits = change.proposal.edits
        guard !edits.isEmpty else {
            // Named below, with who can take it away.
            let isOthers = change.after.sources.contains { $0.entry.grant.grantor != nil && $0.entry.roles.isEmpty }
            if isOthers, change.request.preset != .readWrite { return [Line(L("There is nothing here that you can take away from it."))] }
            return [Line(change.request.preset == .noAccess
                ? L("It has no access of its own here, so there is nothing to take away.") : L("It already has this access."))]
        }
        var lines: [Line] = []
        let taken = edits.flatMap(\.takes)
        let words = Set(taken.filter { $0.kind == .granted }.flatMap(\.privileges)).sorted()
        if !words.isEmpty { lines.append(Line(L("Takes away what it holds itself: \(words.joined(separator: ", "))"))) }
        let grants = given(change)
        if !grants.isEmpty { lines.append(Line(L("Gives: \(grants.joined(separator: "; "))"))) }
        // A grant that is there is used again by its own text, and not every
        // one has the wildcards of the name escaped.
        let changed: [AccessGrant] = edits.flatMap(\.gives) + taken
        let onDatabases = changed.filter { $0.kind == .granted && $0.object.level == .database }
        let names: Set<String> = Set(onDatabases.compactMap { $0.object.database })
        for pattern in names.filter({ scope.isPattern($0) }).sorted() {
            lines.append(Line(L("This also holds in other databases whose name fits “\(pattern)”, because the server reads it as a pattern."), .warning))
        }
        for left in edits.flatMap(\.leaves) { lines.append(Line(L("Takes it out of the role \(left.role.text)"))) }
        for joined in edits.flatMap(\.joins) where !joined.role.isEveryone {
            lines.append(Line(joined.member.database == nil && joined.role.database != nil
                ? L("Makes the user “\(joined.role.name)” in the database for this login") : L("Puts it into the role \(joined.role.text)")))
        }
        for denial in taken where denial.kind == .denied {
            lines.append(Line(L("Lifts the denial of \(denial.privileges.joined(separator: ", ")) on \(UserAccessText.place(denial.object))"), .warning))
        }
        if edits.contains(where: { $0.sql.hasSuffix(" CASCADE") }) {
            lines.append(Line(L("Rights that it gave to others with GRANT OPTION are taken from them too."), .warning))
        }
        for grant in change.proposal.replaced {
            let pattern = grant.object.database ?? "", words = grant.privileges.joined(separator: ", ")
            lines.append(Line(L("This database gets a grant of its own. The server then ignores the one on “\(pattern)” here, and these stop working: \(words)"), .warning))
        }
        for grant in change.proposal.uncovered {
            let pattern = grant.object.database ?? "", words = grant.privileges.joined(separator: ", ")
            lines.append(Line(L("This database loses its own grant. The server then uses the one on “\(pattern)” here, so the account can do what that one allows: \(words)"), .warning))
        }
        for (owner, count) in change.proposal.leftOut.sorted(by: { $0.key.text < $1.key.text }) {
            lines.append(Line(L("\(count) tables or sequences of “\(owner.text)” stay as they are, because you have no right to grant on them."), .warning))
        }
        return lines
    }

    /// What the statements grant, with the objects of a kind as a number: a
    /// schema can have thousands.
    private static func given(_ change: AccessChange) -> [String] {
        struct Part: Hashable {
            var privileges: [String]
            var level: AccessObject.Level
        }
        var order: [Part] = []
        var objects: [Part: [AccessObject]] = [:]
        for grant in change.proposal.edits.flatMap(\.gives) where grant.kind == .granted {
            let part = Part(privileges: grant.privileges, level: grant.object.level)
            if objects[part] == nil { order.append(part) }
            objects[part, default: []].append(grant.object)
        }
        let place = change.request.place
        return order.map { part in
            let held = objects[part] ?? []
            // A sequence is read as a table, and no table has USAGE
            // (https://www.postgresql.org/docs/current/ddl-priv.html).
            let isSequence = part.level == .table && part.privileges.contains("USAGE")
            let target = switch (part.level, held.count) {
            // MySQL writes the name of the database as a pattern.
            case (place.level, 1): UserAccessText.place(place)
            case (_, 1): isSequence ? L("the sequence “\(UserAccessText.name(held[0]))”") : UserAccessText.place(held[0])
            case (.schema, _): L("\(held.count) schemas")
            default:
                isSequence ? L("\(held.count) sequences in \(UserAccessText.place(place))")
                    : L("\(held.count) tables or views in \(UserAccessText.place(place))")
            }
            return L("\(part.privileges.joined(separator: ", ")) on \(target)")
        }
    }

    /// What the account can do in the end, which is not what was asked for
    /// when a role, everybody's rights, ownership or a denial says otherwise.
    private static func afterwards(_ change: AccessChange) -> [Line] {
        let (kept, doubtful) = change.staying
        let isGone = kept.isEmpty && doubtful.isEmpty && change.proposal.uncovered.isEmpty
        var lines: [Line] = []
        switch change.request.preset {
        case .readWrite: break
        case .readOnly:
            if isGone { lines.append(Line(L("Afterwards it can read and not change rows."), .good)) }
            if !kept.isEmpty { lines.append(Line(L("It can still change rows, because this stays:"), .warning)) }
        case .noAccess:
            if isGone { lines.append(Line(L("Afterwards nothing gives it access to these rows."), .good)) }
            if !kept.isEmpty { lines.append(Line(L("It keeps access, because this stays:"), .warning)) }
        }
        lines += ways(kept).map { Line($0, .warning) }
        if !doubtful.isEmpty {
            lines.append(Line(L("This may stay. The server takes back only what you granted, or what the owner did if you act for it:"), .warning))
            lines += ways(doubtful).map { Line($0, .warning) }
        }
        lines += whoCanTake(kept, doubtful)
        if !change.lacking.isEmpty {
            lines.append(Line(L("With this change it still cannot: \(UserAccessText.list(change.lacking))"), .warning))
        }
        if change.request.preset != .noAccess {
            lines += denials(change.after.denials.filter { denial in
                denial.grant.privileges.contains { !AccessVerb.verbs(of: $0).isDisjoint(with: change.wanted) }
            })
        }
        return lines
    }

    /// What the account keeps that is no access to rows by itself and can
    /// lead to it.
    private static func beside(_ change: AccessChange) -> [Line] {
        guard change.request.preset != .readWrite else { return [] }
        var lines: [Line] = []
        let routines = change.own.filter { $0.object.level == .routine && $0.privileges.contains("EXECUTE") }.compactMap(\.object.name)
        if !routines.isEmpty {
            lines.append(Line(L("It may still run these routines. One that runs with the rights of its owner can reach the rows: \(firstNames(Set(routines).sorted()))"), .warning))
        }
        guard change.request.preset == .readOnly else { return lines }
        let passable = Set(change.own.filter { $0.isGrantable && $0.object.level <= .column }.flatMap(\.privileges)).sorted()
        if !passable.isEmpty {
            lines.append(Line(L("It may still give others what it keeps here: \(passable.joined(separator: ", "))"), .warning))
        }
        if change.own.contains(where: { $0.object.level == .database && $0.privileges.contains("CREATE") }) {
            lines.append(Line(L("It may still make schemas in this database, with tables of its own."), .warning))
        }
        return lines
    }

    /// The accounts that can take back what the reader cannot, or perhaps
    /// cannot. Without a grantor it is the owner's grant.
    private static func whoCanTake(_ kept: [PlaceAccess.Source], _ doubtful: [PlaceAccess.Source] = []) -> [Line] {
        let grantors = Set((kept + doubtful).compactMap(\.entry.grant.grantor)).sorted { $0.text < $1.text }
        var lines: [Line] = []
        if !grantors.isEmpty {
            lines.append(Line(L("What \(names(grantors)) granted can be taken back by that account. The owner of the object can do it too, with a REVOKE of the grant option from that account with CASCADE.")))
        }
        if doubtful.contains(where: { $0.entry.grant.grantor == nil }) {
            lines.append(Line(L("What is listed without a name was granted by the owner of the object, who can take it back.")))
        }
        return lines
    }

    /// What the server has after a change and was not forecast.
    static func difference(_ difference: AccessDifference) -> [Line] {
        var lines: [Line] = []
        if !difference.kept.isEmpty {
            lines.append(Line(L("The statements ran, but the account still has more access than was chosen:"), .warning))
            lines += ways(difference.kept).map { Line($0, .warning) }
            lines += whoCanTake(difference.kept)
        }
        if !difference.lacking.isEmpty {
            lines.append(Line(L("The statements ran, but the account still cannot: \(UserAccessText.list(difference.lacking))"), .warning))
        }
        return lines
    }

    private static func names(_ makers: [AccountName]) -> String { makers.map { "“\($0.text)”" }.joined(separator: ", ") }

    private static func denials(_ denials: [AccessEntry]) -> [Line] {
        denials.map { denial in
            let words = denial.grant.privileges.joined(separator: ", ")
            return Line(L("Denied: \(words) on \(UserAccessText.place(denial.grant.object))") + " – " + UserAccessText.source(denial), .warning)
        }
    }

    private static func later(_ change: AccessChange, scope: AccessScope) -> [Line] {
        let proposal = change.proposal, gives = change.request.preset != .noAccess
        guard case .postgres = scope.product else {
            return gives ? [Line(L("This also holds for tables that are made later."))] : []
        }
        var lines: [Line] = []
        if gives, !change.request.includesLater { lines.append(Line(L("Tables that are made later are not included."))) }
        if !proposal.coveredMakers.isEmpty {
            lines.append(Line(L("Included are the tables that \(names(proposal.coveredMakers)) will make here.")))
            if change.request.place.level == .database { lines.append(Line(L("Schemas that are made later are not included."))) }
        }
        if gives, change.request.includesLater, !proposal.uncoveredMakers.isEmpty {
            lines.append(Line(L("Not included are the tables that \(names(proposal.uncoveredMakers)) will make, because you may not set the default privileges of that role."), .warning))
        }
        guard change.request.preset != .readWrite else { return lines }
        for grant in proposal.takenLater {
            lines.append(Line(L("New tables of “\(grant.maker.text)” no longer come with \(grant.privileges.joined(separator: ", "))")))
        }
        for grant in proposal.keptLater {
            let words = grant.privileges.filter { word in
                !gives ? true : grant.isForSequences ? word != "SELECT" : !AccessVerb.verbs(of: word).isSubset(of: change.wanted)
            }
            guard !words.isEmpty else { continue }
            let holder = grant.holder == change.request.account.name ? "" : " (\(grant.holder.text))"
            lines.append(Line(L("New tables of “\(grant.maker.text)” still come with \(words.joined(separator: ", "))") + holder, .warning))
        }
        return lines
    }

    /// One line per way, not per table: a role can hold the same right on
    /// thousands of them.
    private static func ways(_ sources: [PlaceAccess.Source]) -> [String] {
        struct Way: Hashable {
            var privileges: String
            var level: AccessObject.Level
            var source: String
        }
        var order: [Way] = []
        var objects: [Way: [AccessObject]] = [:]
        for source in sources {
            let entry = source.entry
            let way = Way(privileges: UserAccessText.privileges(entry), level: entry.grant.object.level, source: UserAccessText.source(entry))
            if objects[way] == nil { order.append(way) }
            objects[way, default: []].append(entry.grant.object)
        }
        return order.map { way in
            let held = objects[way] ?? []
            let place = held.count == 1 ? UserAccessText.place(held[0]) : L("\(held.count) tables or columns")
            return L("\(way.privileges) on \(place)") + " – " + way.source
        }
    }
}
